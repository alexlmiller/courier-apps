import Foundation
import GRDB

/// First sync, delta sync and reconcile (design.md "Sync, the outbox and sending").
extension AccountContext {
    static let pageSize = 200
    static let changeTypes = ["Mailbox", "Identity", "Email", "EmailSubmission", "TrackingEvent", "Snooze"]

    // MARK: First sync

    func firstSync() async throws {
        let session = try await client.fetchSession()
        let accountId = try await client.accountId()
        let acct: JSONValue = .string(accountId)
        let hasSubmission = session.mailAccountHas(Capability.submission)

        // 1. Record the state of every type before fetching anything, so /changes covers the run.
        //    A resumed run keeps the states it recorded the first time.
        if try mail.read({ try $0.meta(MetaKey.firstSyncState("Email")) }) == nil {
            var b = RequestBuilder()
            let mb = b.add("Mailbox/get", ["accountId": acct, "ids": nil])
            let em = b.add("Email/get", ["accountId": acct, "ids": [], "properties": ["id"]])
            let ident = hasSubmission ? b.add("Identity/get", ["accountId": acct, "ids": nil]) : nil
            let sub = hasSubmission ? b.add("EmailSubmission/get", ["accountId": acct, "ids": []]) : nil
            let r = try await client.call(b)
            let mailboxes = try r.result(mb, as: GetDTO<MailboxDTO>.self)
            let emailState = try r.result(em)["state"]?.string ?? ""
            let identities = try ident.map { try r.result($0, as: GetDTO<IdentityDTO>.self) }
            let subState = try sub.map { try r.result($0)["state"]?.string ?? "" }
            try mail.write { db in
                for m in mailboxes.list { try db.upsertMailbox(m) }
                for i in identities?.list ?? [] { try db.upsertIdentity(i) }
                try db.setMeta(MetaKey.state("Mailbox"), mailboxes.state)
                try db.setMeta(MetaKey.state("Identity"), identities?.state)
                try db.setMeta(MetaKey.firstSyncState("EmailSubmission"), subState)
                try db.setMeta(MetaKey.firstSyncState("Email"), emailState)
            }
            emit(.mailboxesChanged)
            emit(.identitiesChanged)

            // 2. The inbox first, so it is usable after one more round trip.
            if let inbox = try mail.read({ try $0.mailboxId(role: "inbox") }) {
                var b = RequestBuilder()
                let q = b.add("Email/query", [
                    "accountId": acct, "filter": ["inMailbox": .string(inbox)],
                    "sort": [["property": "receivedAt", "isAscending": false]],
                    "limit": .number(Double(max(1, min(100, session.maxObjectsInGet)))),
                ])
                let g = b.add("Email/get", [
                    "accountId": acct, "#ids": q.ref("/ids"), "properties": .strings(try await metadataProperties()),
                ])
                let r = try await client.call(b)
                try store(try r.result(g, as: GetDTO<EmailDTO>.self).list)
            }
        }

        // 3. Everything else, newest first, in keyed pages ([KeyedPager]). Progress is saved with
        //    each page, so a crash resumes here.
        var pager = try mail.read { try $0.meta(MetaKey.firstSyncCursor) }.flatMap(KeyedPager.decode) ?? KeyedPager()
        // A page's ids go straight into an `Email/get`, so no page is larger than one get may be.
        let limit = max(1, min(Self.pageSize, try await client.sessionIfNeeded().maxObjectsInGet))
        while !pager.done {
            let page = try await nextPage(&pager, limit: limit, properties: try await metadataProperties())
            try store(page, pager: pager)
        }

        // 4. The submissions the server keeps, listed whole: they tell this account's sent mail from incoming mail
        //    wherever it is filed. The listing records its own starting state for /changes; one that kept moving
        //    leaves none, so the next sync lists again.
        if hasSubmission { try await reconcileSubmissions() }

        // 5. Hand over to /changes from the states recorded in step 1.
        try mail.write { db in
            try db.setMeta(MetaKey.state("Email"), try db.meta(MetaKey.firstSyncState("Email")))
            if !hasSubmission { try db.setMeta(MetaKey.state("EmailSubmission"), try db.meta(MetaKey.firstSyncState("EmailSubmission"))) }
            try db.setMeta(MetaKey.firstSyncState("Email"), nil)
            try db.setMeta(MetaKey.firstSyncState("EmailSubmission"), nil)
            try db.setMeta(MetaKey.firstSyncCursor, nil)
            // Lane rules read known addresses, which the inbox pages came before (Sent was not stored yet).
            try db.rebuildLanes()
        }
        emit(.lanesChanged)
    }

    /// Stores a page of metadata and advances the first-sync cursor in the same transaction. Outside first sync (no
    /// `pager`), the inbox threads of someone written to for the first time are placed again, as in delta sync; first
    /// sync places every thread again at its end.
    func store(_ list: [EmailDTO], pager: KeyedPager? = nil) throws {
        let threads = try mail.write { db in
            var threads = Set<String>()
            var learned = Set<String>()
            // Oldest first, so new messages' search keys rise (`SearchIndex.key`) and FTS5 writes the page at once.
            for e in list.sorted(by: { ($0.receivedAt ?? .distantFuture) < ($1.receivedAt ?? .distantFuture) }) {
                if pager == nil { learned.formUnion(try db.learnRecipients(e)) }
                threads.insert(try db.upsertEmail(e))
            }
            threads.formUnion(try db.inboxThreads(from: learned))
            try db.reapplyOutbox(to: Set(list.map(\.id)))
            try db.rebuildThreads(threads)
            if let pager { try db.setMeta(MetaKey.firstSyncCursor, pager.encoded) }
            return threads
        }
        if !threads.isEmpty { emit(.threadsChanged(threads)) }
    }

    /// Fetches the next page of a newest-first listing of every Email. Pages are keyed by date, not
    /// offset. When more than a page of mail shares one second, that second is listed on its own with
    /// `anchor` paging, so ties are exhausted rather than stepped over.
    func nextPage(_ p: inout KeyedPager, limit: Int, properties: [String]) async throws -> [EmailDTO] {
        let acct: JSONValue = .string(try await client.accountId())
        var args: [String: JSONValue] = [
            "accountId": acct, "sort": [["property": "receivedAt", "isAscending": false]], "limit": .number(Double(limit)),
        ]
        if let t = p.tie {
            args["filter"] = ["after": .string(KeyedPager.date(t)), "before": .string(KeyedPager.date(t + 1))]
            if let a = p.anchor { args["anchor"] = .string(a); args["anchorOffset"] = 1 }
        } else {
            // No filter at all on the first page: Stalwart refuses an empty `filter: {}` (spike C6).
            if let c = p.cursor { args["filter"] = ["before": .string(KeyedPager.date(c + 1))] }
        }
        var b = RequestBuilder()
        let q = b.add("Email/query", args)
        let g = b.add("Email/get", ["accountId": acct, "#ids": q.ref("/ids"), "properties": .strings(properties)])
        let r = try await client.call(b)
        let query: JSONValue
        do {
            query = try r.result(q)
        } catch JMAPError.method(type: "anchorNotFound", _) {
            // The anchor was deleted. Start the second again; stored pages are upserts, so repeats are harmless.
            p.anchor = nil
            return []
        }
        let ids = query["ids"]?.array?.compactMap { $0.string } ?? []
        // A server that lists fewer than asked says how many it lists at most (RFC 8620 section 5.5, `limit`): only a
        // page shorter than that is the last.
        let served = max(1, min(limit, query["limit"]?.int ?? limit))
        let list = try r.result(g, as: GetDTO<EmailDTO>.self).list
        if let t = p.tie {
            if ids.count < served { p.tie = nil; p.anchor = nil; p.cursor = t - 1 } else { p.anchor = ids.last }
            return list
        }
        if ids.count < served { p.done = true; p.emptyPages = 0; return list }
        // A full page whose messages were all deleted between the query and the get says nothing about what
        // is older: ask for the same page again, never treat it as the end (the deleted ids drop out of the
        // query). A server that keeps listing ids it cannot return fails the run instead, to be retried.
        guard let oldest = list.compactMap(\.receivedAt).min().map({ Int($0.timeIntervalSince1970.rounded(.down)) }) else {
            p.emptyPages += 1
            if p.emptyPages > 3 { throw JMAPError.badResponse("Email/query listed messages Email/get does not return") }
            return list
        }
        p.emptyPages = 0
        if let c = p.cursor, oldest >= c { p.tie = c; p.anchor = nil } else { p.cursor = oldest }
        return list
    }

    /// The Email properties to ask this server for (`EmailDTO.metadataProperties(for:)`).
    func metadataProperties() async throws -> [String] {
        EmailDTO.metadataProperties(for: try await client.sessionIfNeeded())
    }

    // MARK: Delta sync

    func deltaSync() async throws {
        var pending = Self.changeTypes
        // The cached session: a changed sessionState in any response refetches it (JMAPClient.call).
        let session = try await client.sessionIfNeeded()
        if !session.mailAccountHas(Capability.submission) { pending.removeAll { $0 == "Identity" || $0 == "EmailSubmission" } }
        if !session.mailAccountHas(Capability.tracking) { pending.removeAll { $0 == "TrackingEvent" } }
        if !session.mailAccountHas(Capability.snooze) { pending.removeAll { $0 == "Snooze" } }
        let acct: JSONValue = .string(try await client.accountId())
        let triage = session.mailAccountHas(Capability.triage)
        // Created and updated ids each go into one `/get`.
        let maxChanges = max(1, min(256, session.maxObjectsInGet))
        // Each type is three calls (`/changes` and its two `/get`s), packed within the server's `maxCallsInRequest`.
        let perRequest = session.maxCallsInRequest / 3

        while !pending.isEmpty {
            let states = try mail.read { db in
                try pending.map { ($0, try db.meta(MetaKey.state($0))) }
            }
            // A type without a recorded state (first run against a server that lacked it) is listed fully.
            for (type, state) in states where state == nil || state?.isEmpty == true {
                try await reconcile(type)
            }
            let ready = states.compactMap { type, state in state.flatMap { $0.isEmpty ? nil : (type, $0) } }
            if ready.isEmpty { break }
            var next: [String] = []
            if perRequest == 0 {
                // A server that takes fewer than three calls a request: each call goes alone, the ids passed on.
                for (type, state) in ready {
                    if try await deltaAlone(type, since: state, maxChanges: maxChanges, session: session) { next.append(type) }
                }
                pending = next
                continue
            }
            for group in ready.chunked(perRequest) {
                var b = RequestBuilder()
                var calls: [(type: String, changes: CallRef, created: CallRef, updated: CallRef)] = []
                for (type, state) in group {
                    let ch = b.add("\(type)/changes", ["accountId": acct, "sinceState": .string(state),
                                                           "maxChanges": .number(Double(maxChanges))])
                    var full: [String: JSONValue] = ["accountId": acct, "#ids": ch.ref("/created")]
                    var mutable: [String: JSONValue] = ["accountId": acct, "#ids": ch.ref("/updated")]
                    if type == "Email" {
                        full["properties"] = .strings(EmailDTO.metadataProperties(for: session))
                        mutable["properties"] = .strings(EmailDTO.mutableProperties(for: session))
                    }
                    calls.append((type, ch, b.add("\(type)/get", full), b.add("\(type)/get", mutable)))
                }
                let r = try await client.call(b)
                for c in calls {
                    let changes: ChangesDTO
                    do {
                        changes = try r.result(c.changes, as: ChangesDTO.self)
                    } catch JMAPError.method(type: "cannotCalculateChanges", _) {
                        try await reconcile(c.type)
                        continue
                    }
                    try apply(type: c.type, changes: changes, created: try r.result(c.created), updated: try r.result(c.updated),
                              triage: triage)
                    if changes.hasMoreChanges { next.append(c.type) }
                }
            }
            pending = next
        }
    }

    /// At most one metadata-only page per sync. A failed page stays queued without
    /// blocking regular mail. Apply only the order field, leaving local outbox work alone.
    func refreshLegacyOrders() async throws {
        let session = try await client.sessionIfNeeded()
        guard !session.isShared, session.mailAccountHas(Capability.triage),
              session.selectedAccount?.accountCapabilities[Capability.triage]?["orders"]?.bool == true,
              let text = try mail.read({ try $0.meta(MetaKey.orderRefresh) }) else { return }
        let pending = try JSONDecoder.jmap.decode([String].self, from: Data(text.utf8))
        let page = Array(pending.prefix(min(100, max(1, session.maxObjectsInGet))))
        let remaining = Array(pending.dropFirst(page.count))
        var b = RequestBuilder()
        let get = b.add("Email/get", [
            "accountId": .string(try await client.accountId()), "ids": .strings(page), "properties": ["id", "triage"],
        ])
        let list = try await client.call(b).result(get, as: GetDTO<EmailDTO>.self).list
        try Task.checkCancellation()
        let threads = try mail.write { db in
            var changed = Set<String>()
            let find = try db.cachedStatement(sql: "SELECT thread_id FROM email WHERE id = ? AND order_id IS NULL")
            for email in list where email.triage?.order != nil {
                guard let thread = try String.fetchOne(find, arguments: [email.id]),
                      let order = try db.cacheOrder(email) else { continue }
                try db.execute(sql: "UPDATE email SET order_id = ? WHERE id = ?", arguments: [order, email.id])
                changed.insert(thread)
            }
            try db.setMeta(MetaKey.orderRefresh, remaining.isEmpty ? nil : String(decoding: JSONEncoder.jmap.encode(remaining), as: UTF8.self))
            return changed
        }
        if !threads.isEmpty { emit(.threadsChanged(threads)) }
    }

    /// One type's delta with each call in a request of its own: `/changes`, then a `/get` of its created ids and one of
    /// its updated ids. True when the server has more changes.
    private func deltaAlone(_ type: String, since state: String, maxChanges: Int, session: JMAPSession) async throws -> Bool {
        let acct: JSONValue = .string(try await client.accountId())
        var b = RequestBuilder()
        let ch = b.add("\(type)/changes", ["accountId": acct, "sinceState": .string(state), "maxChanges": .number(Double(maxChanges))])
        let changes: ChangesDTO
        do {
            changes = try await client.call(b).result(ch, as: ChangesDTO.self)
        } catch JMAPError.method(type: "cannotCalculateChanges", _) {
            try await reconcile(type)
            return false
        }
        func get(_ ids: [String], _ properties: [String]?) async throws -> JSONValue {
            var g = RequestBuilder()
            var args: [String: JSONValue] = ["accountId": acct, "ids": .strings(ids)]
            if let properties { args["properties"] = .strings(properties) }
            let ref = g.add("\(type)/get", args)
            return try await client.call(g).result(ref)
        }
        let email = type == "Email"
        let created = try await get(changes.created, email ? EmailDTO.metadataProperties(for: session) : nil)
        let updated = try await get(changes.updated, email ? EmailDTO.mutableProperties(for: session) : nil)
        try apply(type: type, changes: changes, created: created, updated: updated, triage: session.mailAccountHas(Capability.triage))
        return changes.hasMoreChanges
    }

    /// `triage`: updated Emails were fetched with the server's triage.
    private func apply(type: String, changes: ChangesDTO, created: JSONValue, updated: JSONValue, triage: Bool) throws {
        // Decoded before the write transaction, so the writer is held only for SQL.
        let mailboxes = type == "Mailbox" ? try created.decode(GetDTO<MailboxDTO>.self).list + updated.decode(GetDTO<MailboxDTO>.self).list : []
        let identities = type == "Identity" ? try created.decode(GetDTO<IdentityDTO>.self).list + updated.decode(GetDTO<IdentityDTO>.self).list : []
        let submissions = type == "EmailSubmission" ? try created.decode(GetDTO<SubmissionDTO>.self).list + updated.decode(GetDTO<SubmissionDTO>.self).list : []
        let events = type == "TrackingEvent" ? try created.decode(GetDTO<TrackingEventDTO>.self).list + updated.decode(GetDTO<TrackingEventDTO>.self).list : []
        let snoozes = type == "Snooze" ? try created.decode(GetDTO<SnoozeDTO>.self).list + updated.decode(GetDTO<SnoozeDTO>.self).list : []
        let newEmails = type == "Email" ? try created.decode(GetDTO<EmailDTO>.self).list : []
        let changedEmails = type == "Email" ? try updated.decode(GetDTO<EmailDTO>.self).list : []
        var lanesMoved = false
        let threads: Set<String> = try mail.write { db in
            var threads = Set<String>()
            switch type {
            case "Mailbox":
                // Counts change with every message; lanes are placed again only when names or roles do.
                let before = try db.mailboxNaming()
                for m in mailboxes { try db.upsertMailbox(m) }
                for id in changes.destroyed { try db.execute(sql: "DELETE FROM mailbox WHERE id = ?", arguments: [id]) }
                if try db.mailboxNaming() != before { try db.rebuildLanes(); lanesMoved = true }
            case "Identity":
                // Rules read only the identities' addresses: a new name or signature places nothing again.
                let before = try db.identityAddresses()
                for i in identities { try db.upsertIdentity(i) }
                for id in changes.destroyed { try db.execute(sql: "DELETE FROM identity WHERE id = ?", arguments: [id]) }
                if try db.identityAddresses() != before { try db.rebuildLanes(); lanesMoved = true }
            case "EmailSubmission":
                for s in submissions { try db.upsertSubmission(s) }
                for id in changes.destroyed { try db.execute(sql: "DELETE FROM submission WHERE id = ?", arguments: [id]) }
            case "TrackingEvent":
                for e in events { try db.upsertTrackingEvent(e) }
                for id in changes.destroyed { try db.execute(sql: "DELETE FROM tracking_event WHERE id = ?", arguments: [id]) }
            case "Snooze":
                for s in snoozes {
                    try db.upsertSnooze(s)
                    threads.insert(s.threadId)
                }
                for id in changes.destroyed {
                    if let t = try db.deleteSnooze(id: id) { threads.insert(t) }
                }
            case "Email":
                // Server values are written first, then pending local commands on top (design.md
                // "Optimistic actions"), so mail never visibly comes back.
                var learned = Set<String>()
                for e in newEmails {
                    learned.formUnion(try db.learnRecipients(e))
                    threads.insert(try db.upsertEmail(e))
                }
                for e in changedEmails {
                    if let t = try db.updateMutable(e, triage: triage, learned: &learned) { threads.insert(t) }
                }
                for id in changes.destroyed { if let t = try db.deleteEmail(id) { threads.insert(t) } }
                // Someone written to for the first time: their inbox threads may be important now (`from:known`).
                threads.formUnion(try db.inboxThreads(from: learned))
                try db.reapplyOutbox(to: Set(changes.created + changes.updated))
                try db.rebuildThreads(threads)
                if isShared { try db.invalidateCollaboration(threads) }
            default:
                break
            }
            try db.setMeta(MetaKey.state(type), changes.newState)
            return threads
        }
        if !threads.isEmpty { emit(.threadsChanged(threads)) }
        if type == "Mailbox" { emit(.mailboxesChanged) }
        if type == "Identity" { emit(.identitiesChanged) }
        if lanesMoved { emit(.lanesChanged) }
        if type == "EmailSubmission" { emit(.sendsChanged) }
        if type == "TrackingEvent" || (type == "EmailSubmission" && !submissions.isEmpty) { emit(.opensChanged) }
    }

    // MARK: Reconcile

    /// Lists a type from scratch when `/changes` cannot answer (a new server epoch or a compacted log).
    func reconcile(_ type: String) async throws {
        if type == "Email" { return try await reconcileEmail() }
        if type == "EmailSubmission" { return try await reconcileSubmissions() }
        if type == "TrackingEvent" { return try await reconcileTrackingEvents() }
        let acct: JSONValue = .string(try await client.accountId())
        var b = RequestBuilder()
        let g = b.add("\(type)/get", ["accountId": acct, "ids": nil])
        let result = try await client.call(b).result(g)
        let state = result["state"]?.string
        let changedThreads: Set<String> = try mail.write { db in
            var threads = Set<String>()
            switch type {
            case "Mailbox":
                let list = try result.decode(GetDTO<MailboxDTO>.self).list
                try db.execute(sql: "DELETE FROM mailbox")
                for m in list { try db.upsertMailbox(m) }
                try db.rebuildLanes()
            case "Identity":
                let list = try result.decode(GetDTO<IdentityDTO>.self).list
                let before = try db.identityAddresses()
                try db.execute(sql: "DELETE FROM identity")
                for i in list { try db.upsertIdentity(i) }
                if try db.identityAddresses() != before { try db.rebuildLanes() }
            case "Snooze":
                let list = try result.decode(GetDTO<SnoozeDTO>.self).list
                let existing = try String.fetchAll(db, sql: "SELECT thread_id FROM snooze")
                threads.formUnion(existing)
                try db.execute(sql: "DELETE FROM snooze")
                for s in list {
                    try db.upsertSnooze(s)
                    threads.insert(s.threadId)
                }
            default: break
            }
            try db.setMeta(MetaKey.state(type), state)
            return threads
        }
        if type == "Snooze" {
            if !changedThreads.isEmpty { emit(.threadsChanged(changedThreads)) }
        } else {
            emit(type == "Mailbox" ? .mailboxesChanged : type == "Identity" ? .identitiesChanged : .sendsChanged)
            if type == "Mailbox" || type == "Identity" { emit(.lanesChanged) }
        }
    }

    /// Lists every submission again: ids from `EmailSubmission/query` a page at a time, fetched in chunks of the
    /// server's `maxObjectsInGet`. The state recorded is the one before the first page, so anything that changes
    /// while the pages are read comes again through `/changes`. A listing that moves under the pages (its
    /// `queryState` changes) starts over, up to three times; one that still moves replaces nothing, and the next sync
    /// lists again.
    func reconcileSubmissions() async throws {
        let acct: JSONValue = .string(try await client.accountId())
        let limit = max(1, try await client.sessionIfNeeded().maxObjectsInGet)
        var b = RequestBuilder()
        let st = b.add("EmailSubmission/get", ["accountId": acct, "ids": []])
        let state = try await client.call(b).result(st)["state"]?.string
        var ids: [String] = []
        var complete = false
        for _ in 1...3 {
            ids = []
            var queryState: String?
            var moved = false
            while true {
                var q = RequestBuilder()
                let ref = q.add("EmailSubmission/query", ["accountId": acct, "position": .number(Double(ids.count)),
                                                          "limit": .number(Double(limit))])
                let page = try await client.call(q).result(ref)
                let pageIds = page["ids"]?.array?.compactMap(\.string) ?? []
                let qs = page["queryState"]?.string
                if queryState == nil { queryState = qs } else if qs != queryState { moved = true; break }
                ids += pageIds
                // The server's own `limit` when it lists fewer than asked (RFC 8620 section 5.5).
                if pageIds.isEmpty || pageIds.count < max(1, min(limit, page["limit"]?.int ?? limit)) { break }
            }
            if !moved { complete = true; break }
        }
        guard complete else { return }
        var list: [SubmissionDTO] = []
        for chunk in Array(Set(ids)).sorted().chunked(limit) {
            var g = RequestBuilder()
            let ref = g.add("EmailSubmission/get", ["accountId": acct, "ids": .strings(chunk)])
            list += try await client.call(g).result(ref, as: GetDTO<SubmissionDTO>.self).list
        }
        try mail.write { db in
            try db.execute(sql: "DELETE FROM submission")
            for s in list { try db.upsertSubmission(s) }
            try db.setMeta(MetaKey.state("EmailSubmission"), state)
        }
        emit(.sendsChanged)
        emit(.opensChanged)
    }

    /// Lists every tracking event again, newest first, a page of `TrackingEvent/query` (at most 1,000 ids) at a time.
    /// The state is read before the first page, so an event recorded meanwhile comes again through `/changes`.
    func reconcileTrackingEvents() async throws {
        let acct: JSONValue = .string(try await client.accountId())
        let getLimit = max(1, try await client.sessionIfNeeded().maxObjectsInGet)
        var b = RequestBuilder()
        let st = b.add("TrackingEvent/get", ["accountId": acct, "ids": []])
        let state = try await client.call(b).result(st)["state"]?.string
        var ids: [String] = []
        while true {
            var q = RequestBuilder()
            let ref = q.add("TrackingEvent/query", ["accountId": acct, "sort": [["property": "at", "isAscending": false]],
                                                    "position": .number(Double(ids.count)), "limit": 1000])
            let page = try await client.call(q).result(ref)["ids"]?.array?.compactMap(\.string) ?? []
            ids += page
            if page.count < 1000 { break }
        }
        var list: [TrackingEventDTO] = []
        for chunk in Array(Set(ids)).sorted().chunked(getLimit) {
            var g = RequestBuilder()
            let ref = g.add("TrackingEvent/get", ["accountId": acct, "ids": .strings(chunk)])
            list += try await client.call(g).result(ref, as: GetDTO<TrackingEventDTO>.self).list
        }
        try mail.write { db in
            try db.execute(sql: "DELETE FROM tracking_event")
            for e in list { try db.upsertTrackingEvent(e) }
            try db.setMeta(MetaKey.state("TrackingEvent"), state)
        }
        emit(.opensChanged)
    }

    /// Lists every Email id with its mailboxes and keywords in keyed pages and fixes each page as it
    /// arrives: what is new is fetched, and only rows that differ are written, so memory and each
    /// transaction stay bounded by a page. Listed ids are recorded in `reconcile_seen`. A local message
    /// missing from the listing is deleted only after the listing completes and `Email/get` on its id
    /// returns `notFound`.
    func reconcileEmail() async throws {
        let acct: JSONValue = .string(try await client.accountId())
        let session = try await client.sessionIfNeeded()
        let triage = session.mailAccountHas(Capability.triage)
        let limit = max(1, min(500, session.maxObjectsInGet))
        var b = RequestBuilder()
        let st = b.add("Email/get", ["accountId": acct, "ids": [], "properties": ["id"]])
        let startState = try await client.call(b).result(st)["state"]?.string ?? ""
        try mail.write { db in
            try db.execute(sql: "DELETE FROM reconcile_seen")
            // An expired cursor can mean a new server epoch. Keep cached details while
            // reconciling, but accept the first fresh revision of each order even if lower.
            if triage { try db.execute(sql: "UPDATE purchase_order SET version = -1") }
        }

        var pager = KeyedPager()
        while !pager.done {
            let page = try await nextPage(&pager, limit: limit, properties: EmailDTO.mutableProperties(for: session) + ["receivedAt"])
            let (missingHere, changed): ([String], Set<String>) = try mail.write { db in
                var missing: [String] = []
                var threads = Set<String>()
                var learned = Set<String>()
                for e in page {
                    try db.execute(sql: "INSERT OR IGNORE INTO reconcile_seen (id) VALUES (?)", arguments: [e.id])
                    guard try Bool.fetchOne(db, sql: "SELECT 1 FROM email WHERE id = ?", arguments: [e.id]) == true else {
                        missing.append(e.id)
                        continue
                    }
                    let keywords = e.keywords.map { Set($0.filter(\.value).keys) }
                    let mailboxes = e.mailboxIds.map { Set($0.filter(\.value).keys) }
                    let differs = try (keywords.map { $0 != (try db.keywords(e.id)) } ?? false)
                        || (mailboxes.map { $0 != (try db.mailboxes(e.id)) } ?? false)
                        || (triage && db.triageDiffers(e.id, e.triage))
                    if differs, let t = try db.updateMutable(e, triage: triage, learned: &learned) {
                        threads.insert(t)
                    }
                }
                threads.formUnion(try db.inboxThreads(from: learned))
                if !threads.isEmpty {
                    try db.reapplyOutbox(to: Set(page.map(\.id)))
                    try db.rebuildThreads(threads)
                }
                return (missing, threads)
            }
            if !changed.isEmpty { emit(.threadsChanged(changed)) }
            // New on the server: full metadata.
            for chunk in missingHere.chunked(limit) {
                var b = RequestBuilder()
                let g = b.add("Email/get", ["accountId": acct, "ids": .strings(chunk), "properties": .strings(try await metadataProperties())])
                try store(try await client.call(b).result(g, as: GetDTO<EmailDTO>.self).list)
            }
        }

        // Absent from the listing: confirm with Email/get before deleting.
        let goneThere = try mail.read {
            try String.fetchAll($0, sql: "SELECT id FROM email WHERE id NOT IN (SELECT id FROM reconcile_seen)")
        }
        var confirmedGone: [String] = []
        for chunk in goneThere.chunked(limit) {
            var b = RequestBuilder()
            let g = b.add("Email/get", ["accountId": acct, "ids": .strings(chunk), "properties": ["id"]])
            confirmedGone += try await client.call(b).result(g, as: GetDTO<EmailDTO>.self).notFound ?? []
        }
        for chunk in confirmedGone.chunked(500) {
            let threads: Set<String> = try mail.write { db in
                var threads = Set<String>()
                for id in chunk { if let t = try db.deleteEmail(id) { threads.insert(t) } }
                try db.rebuildThreads(threads)
                return threads
            }
            if !threads.isEmpty { emit(.threadsChanged(threads)) }
        }
        try mail.write { db in
            try db.execute(sql: "DELETE FROM reconcile_seen")
            if isShared { try db.execute(sql: "UPDATE collaboration SET dirty = 1") }
            try db.setMeta(MetaKey.state("Email"), startState)
        }
    }

    // MARK: Bodies

    /// Fetches and stores a message's body if it is not stored yet: its HTML when it has an HTML part, which
    /// the reader shows behind its policy, else its plain text. A body a build before the reader reduced to
    /// text is fetched again.
    public func fetchBody(_ emailId: String) async throws {
        _ = try await fetchBodies([emailId])
    }

    /// Fetches and stores bodies for all ids in `emailIds` that are not yet stored at the current format,
    /// in a single `Email/get` round trip and one SQLite write transaction. Returns the number stored.
    @discardableResult
    public func fetchBodies(_ emailIds: [String]) async throws -> Int {
        guard !emailIds.isEmpty else { return 0 }
        let missing = try mail.read { db -> [String] in
            var need: [String] = []
            var seen = Set<String>()
            for id in emailIds where seen.insert(id).inserted {
                if try db.body(id)?.isCurrent != true { need.append(id) }
            }
            return need
        }
        guard !missing.isEmpty else { return 0 }
        let acct: JSONValue = .string(try await client.accountId())
        var b = RequestBuilder()
        let g = b.add("Email/get", [
            "accountId": acct, "ids": .strings(missing),
            "properties": ["id", "textBody", "htmlBody", "attachments", "bodyValues"],
            "bodyProperties": ["partId", "blobId", "size", "name", "type", "disposition", "cid"],
            "fetchTextBodyValues": true, "fetchHTMLBodyValues": true, "maxBodyValueBytes": 2_000_000,
        ])
        let list = try await client.call(b).result(g, as: GetDTO<EmailBodyDTO>.self).list
        guard !list.isEmpty else { return 0 }
        let now = Date().timeIntervalSince1970
        let decoded = list.map { ($0, Self.displayBody($0)) }
        return try mail.write { db in
            var stored = 0
            for (body, (text, format, truncated)) in decoded {
                guard try Bool.fetchOne(db, sql: "SELECT 1 FROM email WHERE id = ?", arguments: [body.id]) == true else { continue }
                try db.execute(
                    sql: "INSERT OR REPLACE INTO body (email_id, format, data, fetched_at, parts, truncated) VALUES (?, ?, ?, ?, ?, ?)",
                    arguments: [body.id, format, BodyCodec.encode(text), now, StoredBody.currentParts, truncated])
                try db.storeAttachments(body.id, body.attachments ?? [], html: format == "html" ? text : nil)
                try db.indexForSearch(emailId: body.id)
                stored += 1
            }
            return stored
        }
    }

    /// Prefetches bodies for up to `limit` newest Inbox messages that do not yet have a current local body,
    /// in chunks of `batchSize`, so opening recent threads (and offline reading / FTS5 body search) is instant.
    /// Stops early on cancellation, suspend, close, or server backoff without disturbing foreground sync.
    @discardableResult
    public func backfillRecentInboxBodies(limit: Int = 50, batchSize: Int = 10) async -> Int {
        guard limit > 0, batchSize > 0, !closed, !suspended, !holdsAutomaticUploads else { return 0 }
        let missing: [String] = (try? mail.read { db in
            guard let inbox = try db.mailboxId(role: "inbox") else { return [] }
            return try String.fetchAll(db, sql: """
                SELECT e.id FROM email e
                JOIN email_mailbox em ON em.email_id = e.id AND em.mailbox_id = ?
                LEFT JOIN body b ON b.email_id = e.id AND b.parts >= ?
                WHERE b.email_id IS NULL
                ORDER BY e.received_at DESC, e.id DESC
                LIMIT ?
                """, arguments: [inbox, StoredBody.currentParts, limit])
        }) ?? []
        guard !missing.isEmpty else { return 0 }
        var total = 0
        for chunk in missing.chunked(batchSize) {
            guard !closed, !suspended, !Task.isCancelled, !holdsAutomaticUploads else { break }
            do {
                total += try await fetchBodies(chunk)
            } catch let JMAPError.busy(retryAfter) {
                waitForServer(retryAfter)
                break
            } catch {
                break
            }
        }
        return total
    }
}

extension AccountContext {
    /// Every part RFC 8621 lists for display, in order (a message can split its text around an attachment): the
    /// `htmlBody` list when it has HTML, with its plain text parts escaped, else the `textBody` list. `truncated`: a
    /// part was longer than `maxBodyValueBytes`, so what is stored is not the whole message.
    static func displayBody(_ body: EmailBodyDTO) -> (text: String, format: String, truncated: Bool) {
        let values = body.bodyValues ?? [:]
        func type(_ p: BodyPartDTO) -> String { p.type?.lowercased() ?? "" }
        let html = body.htmlBody ?? []
        let hasHTML = html.contains { type($0) == "text/html" && $0.partId.flatMap { values[$0] } != nil }
        var pieces: [String] = []
        var truncated = false
        for p in hasHTML ? html : body.textBody ?? [] where type(p).hasPrefix("text/") {
            guard let id = p.partId, let v = values[id] else { continue }
            if v.isTruncated == true { truncated = true }
            if !hasHTML || type(p) == "text/html" {
                pieces.append(v.value)
            } else {
                pieces.append("<div style=\"white-space: pre-wrap\">" + MailDocument.escape(v.value) + "</div>")
            }
        }
        return (pieces.joined(separator: "\n"), hasHTML ? "html" : "text", truncated)
    }
}

/// Position in a newest-first listing of every Email. `cursor` is a whole second: everything received
/// after it has been listed. `tie` is a second being listed on its own, from after `anchor`.
struct KeyedPager: Codable, Sendable {
    var cursor: Int?
    var tie: Int?
    var anchor: String?
    var done = false
    /// Full pages in a row that returned no messages.
    var emptyPages = 0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cursor = try c.decodeIfPresent(Int.self, forKey: .cursor)
        tie = try c.decodeIfPresent(Int.self, forKey: .tie)
        anchor = try c.decodeIfPresent(String.self, forKey: .anchor)
        done = try c.decodeIfPresent(Bool.self, forKey: .done) ?? false
        emptyPages = try c.decodeIfPresent(Int.self, forKey: .emptyPages) ?? 0
    }

    static func date(_ second: Int) -> String { JMAPDate.format(Date(timeIntervalSince1970: TimeInterval(second))) }
    static func decode(_ s: String) -> KeyedPager? { try? JSONDecoder().decode(KeyedPager.self, from: Data(s.utf8)) }
    var encoded: String { String(decoding: (try? JSONEncoder().encode(self)) ?? Data(), as: UTF8.self) }
}

extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}

/// A crude HTML-to-text pass for phase 1. It never fetches anything and runs no markup. One pass over
/// the bytes: every search starts where the last one ended, so hostile input (thousands of unclosed
/// `<style>` tags) costs linear time.
public enum PlainText {
    public static func fromHTML(_ html: String) -> String {
        let b = Array(html.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var i = 0
        let n = b.count
        @inline(__always) func lower(_ c: UInt8) -> UInt8 { c >= 65 && c <= 90 ? c + 32 : c }
        func starts(_ word: [UInt8], at j: Int) -> Bool {
            guard j + word.count <= n else { return false }
            for k in 0..<word.count where lower(b[j + k]) != word[k] { return false }
            return true
        }
        let skipped: [[UInt8]] = ["script", "style", "head"].map { Array($0.utf8) }
        let breaks: Set<String> = ["br", "p", "div", "tr", "li", "h1", "h2", "h3", "h4", "h5", "h6"]
        while i < n {
            guard b[i] == UInt8(ascii: "<") else { out.append(b[i]); i += 1; continue }
            // The tag's name.
            var j = i + 1
            let closing = j < n && b[j] == UInt8(ascii: "/")
            if closing { j += 1 }
            var name: [UInt8] = []
            while j < n, name.count < 16, (b[j] >= 65 && b[j] <= 90) || (b[j] >= 97 && b[j] <= 122) || (b[j] >= 48 && b[j] <= 57) {
                name.append(lower(b[j])); j += 1
            }
            // The end of the tag; with none, the rest is markup.
            guard let gt = b[j...].firstIndex(of: UInt8(ascii: ">")) else { break }
            i = gt + 1
            if !closing, let word = skipped.first(where: { $0 == name }) {
                // Skip to the matching close tag; with none, the rest is skipped.
                var k = i
                var found = false
                while let lt = b[k...].firstIndex(of: UInt8(ascii: "<")) {
                    if lt + 1 < n, b[lt + 1] == UInt8(ascii: "/"), starts(word, at: lt + 2) {
                        k = b[lt...].firstIndex(of: UInt8(ascii: ">")).map { $0 + 1 } ?? n
                        found = true
                        break
                    }
                    k = lt + 1
                }
                i = found ? k : n
                continue
            }
            let tag = String(decoding: name, as: UTF8.self)
            if breaks.contains(tag) && (tag == "br" || closing) { out.append(UInt8(ascii: "\n")) }
        }
        var s = String(decoding: out, as: UTF8.self)
        // `&amp;` last, so "&amp;lt;" reads "&lt;" and not "<".
        let entities = [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")]
        for (k, v) in entities { s = s.replacingOccurrences(of: k, with: v) }
        s = s.replacingOccurrences(of: "\n[ \t]+", with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
