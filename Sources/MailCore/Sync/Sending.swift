import Foundation
import GRDB

public enum SendError: Error, Sendable, Equatable {
    case permissionDenied
    case noIdentity
    /// The From address picked for the draft is no longer one of the account's identities. Another is never
    /// swapped in: the user picks one.
    case fromRemoved
    case noMailbox(String)
    case noDraft
    case draftNotSaved(String)
    case noRecipients
    /// A send of this draft is already running.
    case alreadySending
    /// The user took a waiting send back while it was starting to go out: nothing was sent.
    case withdrawn
    /// The server does not support scheduled delivery for the requested time (`HOLDUNTIL`).
    case scheduleUnsupported(String)
}

private extension JMAPSession {
    var supportsDraftEdits: Bool {
        isShared && mailAccountHas(Capability.activity) &&
            selectedAccount?.accountCapabilities[Capability.activity]?["draftEdits"]?.bool == true
    }
}

/// Drafts and sending (design.md "Drafts" and "Sending").
extension AccountContext {
    // MARK: Drafts

    /// Saves a draft on this device. Called on every pause in typing; a crash or kill loses nothing.
    /// False when a late save would bring back a draft that was sent or discarded.
    /// Refused once the account is closing (`stopWork`): a composer closing as its account is removed saves nothing.
    @discardableResult
    public func saveDraftLocally(_ draft: Draft) throws -> Bool {
        guard !isShared || mailboxAccess().canDraft else { throw SendError.permissionDenied }
        guard !closed else { throw CancellationError() }
        guard try work.saveText(draft) else { return false }
        emit(.draftsChanged)
        return true
    }

    /// Discards a draft. It is marked discarded at once, so it is never uploaded again, and leaves this
    /// device once the server holds no copy of it. Offline, that cleanup waits for the next sync.
    public func discardDraft(_ id: String) async throws {
        guard try discardDraftLocally(id) else { return }
        try await syncDraft(id)
    }

    /// Marks a draft discarded on this device, with no request, and drops its send intents. True when server copies
    /// are left to remove (`syncDraft`, or the next sync). An Email a send may have delivered is not one of them: on a
    /// standard server it is the Sent copy. Throws `alreadySending` while a send of it is out with the server.
    @discardableResult
    public func discardDraftLocally(_ id: String) throws -> Bool {
        guard !isShared || mailboxAccess().canDraft else { throw SendError.permissionDenied }
        let d = try work.discard(id)
        emit(.sendsChanged)
        emit(.draftsChanged)
        guard let d else { return false }
        if d.staleEmailIds.isEmpty, d.pendingMessageId == nil, draftSyncs[id] == nil {
            // Never reached the server: nothing to clean up there.
            try work.finish(id, reason: "discarded")
            emit(.draftsChanged)
            return false
        }
        return true
    }

    /// Brings the server in line with the newest local version: saves it to the Drafts mailbox if it
    /// is not there yet, removes older versions, and for a discarded draft removes every copy.
    ///
    /// JMAP Emails are immutable, so each save creates a new Email. The older version is destroyed in a
    /// later request, only after the new id is confirmed and recorded: JMAP applies each object of a
    /// `/set` separately (RFC 8620 section 5.3), so doing both at once could lose the draft.
    @discardableResult
    public func syncDraft(_ id: String) async throws -> Draft? {
        guard mailboxAccess().canDraft else { throw SendError.permissionDenied }
        if isSample { return try work.draft(id) }
        // One request per draft at a time: two concurrent creates would both land.
        while let running = draftSyncs[id] { _ = try? await running.value }
        // An account being removed uploads nothing more, and a caller canceled while it waited (out of background time,
        // say) starts no new upload.
        guard !closed else { throw CancellationError() }
        try Task.checkCancellation()
        let task = Task<Draft?, Error> {
            // Cleared by the task itself, so a waiter never sees a finished task still registered.
            defer { self.draftSyncs[id] = nil }
            return try await self.performSyncDraft(id)
        }
        draftSyncs[id] = task
        return try await task.value
    }

    private func performSyncDraft(_ id: String) async throws -> Draft? {
        guard let start = try work.draft(id) else { return nil }
        let acct: JSONValue = .string(try await client.accountId())
        guard let draftsId = try mail.read({ try $0.mailboxId(role: "drafts") }) else { throw SendError.noMailbox("drafts") }

        // A create whose answer was lost may have landed. Look for it before anything else; if it is
        // there, it becomes a stale version. A wrong guess costs a duplicate, never a loss. Either way it stays on
        // record (`lostCreates`): another device may have sent the copy that landed, and a send looks for it first.
        if let pending = start.pendingMessageId {
            // A search that could not read a complete listing proves nothing: the pending Message-ID stays, and the
            // draft is tried again at the next sync. A discarded draft so never finishes with a copy left on the server.
            guard let lookup = try await findDraft(messageId: pending, draftsId: draftsId, accountId: acct) else {
                throw SendError.draftNotSaved("The server's Drafts kept changing while this device looked for an earlier copy of it")
            }
            let found = lookup.id
            try work.mutate(id) { d in
                if let found { d.staleEmailIds.append(found) }
                if d.pendingMessageId == pending {
                    d.lostCreates = (d.lostCreates ?? [:]).merging([pending: d.pendingSince ?? d.updatedAt]) { old, _ in old }
                }
                d.pendingMessageId = nil
                d.pendingSince = nil
            }
        }

        if let refresh = start.fileRefresh, !start.isDiscarded {
            try await refreshDraftFiles(id, refresh, account: acct)
        }
        guard var d = try work.draft(id) else { return nil }
        if d.isDiscarded || d.isSynced {
            let hadStale = !d.staleEmailIds.isEmpty
            try await destroyStale(id)
            if let after = try work.draft(id), after.isDiscarded, after.staleEmailIds.isEmpty, after.pendingMessageId == nil {
                try work.finish(id, reason: "discarded")
                emit(.draftsChanged)
                if hadStale { requestSyncIfAwake() }
                return nil
            }
            return try work.draft(id)
        }
        // The identity comes from the draft as it stands now: a From picked during the lookup above wins. The first
        // identity stands in only for a draft with none: one picked and since removed is not swapped for another.
        let wanted = d.identityId
        let identity = try mail.read { db in
            let all = try db.identities()
            return wanted == nil ? all.first : all.first { $0.id == wanted }
        }
        guard let identity else { throw wanted == nil ? SendError.noIdentity : SendError.fromRemoved }

        let version = d.revision
        let domain = identity.email.split(separator: "@").last.map(String.init) ?? "courier.invalid"
        let revisionId = d.id.replacingOccurrences(of: "-", with: "").prefix(12)
        let messageId = isShared ? "courier.\(d.versionFamily).\(revisionId).\(version)@\(domain)" : "\(d.id).\(version)@\(domain)"
        try work.mutate(id) { stored in
            stored.pendingMessageId = messageId
            stored.pendingSince = Date()
            stored.identityId = identity.id
        }
        d.identityId = identity.id

        var create: [String: JSONValue] = [
            "mailboxIds": [draftsId: true],
            "keywords": ["$draft": true, "$seen": true],
            "from": try .from([EmailAddress(name: identity.name, email: identity.email)]),
            "to": try .from(d.to),
            "subject": .string(d.subject),
            "messageId": [.string(messageId)],
        ]
        // Formatted text (or plain text when open tracking is active on a tracking-capable server, so the server has
        // an HTML part for its pixel) goes as text + HTML; untracked plain text goes as text/plain alone.
        let session = try await client.sessionIfNeeded()
        let tracks = session.mailAccountHas(Capability.tracking) && d.track == true
        let parts = MessageParts.make(body: d.body, format: d.format, links: d.links, includeHTML: tracks)
        create["textBody"] = [["partId": "body", "type": "text/plain"]]
        if let html = parts.html {
            create["bodyValues"] = ["body": ["value": .string(parts.text)], "html": ["value": .string(html)]]
            create["htmlBody"] = [["partId": "html", "type": "text/html"]]
        } else {
            create["bodyValues"] = ["body": ["value": .string(parts.text)]]
        }
        if !d.cc.isEmpty { create["cc"] = try .from(d.cc) }
        // The server sends to Bcc too (its envelope is To, Cc and Bcc) and leaves the header out of what it delivers.
        if let bcc = d.bcc, !bcc.isEmpty { create["bcc"] = try .from(bcc) }
        if let files = d.attachments, !files.isEmpty {
            create["attachments"] = .array(files.map { f in
                .object(["blobId": .string(d.fileBlobs?[f.blobId] ?? f.blobId), "type": .string(f.type),
                         "name": .string(f.name), "disposition": .string("attachment")])
            })
        }
        if let r = d.inReplyTo { create["inReplyTo"] = [.string(r)] }
        if !d.references.isEmpty { create["references"] = .strings(d.references) }

        var b = RequestBuilder()
        // Activity links the two separate operations. Sending or discarding a draft never relies on the link.
        let replaces: String?
        if session.supportsDraftEdits, let old = d.serverEmailId, try !work.deliveredMaybe(id).contains(old) {
            replaces = old
            create["draftReplaces"] = .string(old)
            b.using.insert(Capability.activity)
        } else {
            replaces = nil
        }
        let s = b.add("Email/set", ["accountId": acct, "create": ["draft": .object(create)]])
        let result = try await client.call(b).result(s, as: SetDTO.self)
        if let err = result.notCreated?["draft"] {
            // Only the bookkeeping changes. Text typed while the request was out stays.
            try work.mutate(id) { $0.pendingMessageId = nil; $0.pendingSince = nil }
            throw SendError.draftNotSaved(err.description ?? err.type)
        }
        guard let newId = result.created?["draft"]?["id"]?.string else {
            throw JMAPError.badResponse("Email/set created")
        }
        // Record the confirmed version before touching the old one, on top of the newest local text.
        // A draft discarded while the request was out gets the new copy queued for removal instead.
        // An older version a send may have delivered is let go, never destroyed.
        let delivered = try work.deliveredMaybe(id)
        let saved = try work.mutate(id) { stored in
            stored.pendingMessageId = nil
            stored.pendingSince = nil
            if stored.isDiscarded {
                stored.staleEmailIds.append(newId)
            } else {
                if let old = stored.serverEmailId, !delivered.contains(old) { stored.staleEmailIds.append(old) }
                stored.serverEmailId = newId
                stored.syncedRevision = version
                stored.refreshFiles(from: newId, files: d.attachments)
            }
            if let old = replaces, stored.staleEmailIds.contains(old) {
                if stored.draftReplacedBy == nil { stored.draftReplacedBy = [:] }
                stored.draftReplacedBy?[old] = newId
            }
        }
        emit(.draftsChanged)
        // Suspended (a suspend's flush uploading it), the resume syncs.
        requestSyncIfAwake()
        if let refresh = saved?.fileRefresh, saved?.isDiscarded == false {
            try await refreshDraftFiles(id, refresh, account: acct)
        }
        try await destroyStale(id)
        if let after = try work.draft(id), after.isDiscarded, after.staleEmailIds.isEmpty {
            try work.finish(id, reason: "discarded")
            emit(.draftsChanged)
            return nil
        }
        return try work.draft(id)
    }

    private func refreshDraftFiles(_ id: String, _ refresh: Draft.FileRefresh, account: JSONValue) async throws {
        var request = RequestBuilder()
        let get = request.add("Email/get", ["accountId": account, "ids": [.string(refresh.emailId)],
                                             "properties": ["id", "attachments"]])
        let result = try await client.call(request).result(get, as: GetDTO<EmailBodyDTO>.self)
        guard let parts = result.list.first(where: { $0.id == refresh.emailId })?.attachments,
              parts.count == refresh.files.count else {
            throw SendError.draftNotSaved("Couldn't verify the saved attachments. The prior copy was kept.")
        }
        var blobs: [String: String] = [:]
        for (file, part) in zip(refresh.files, parts) {
            guard let blob = part.blobId, !blob.isEmpty, part.name == nil || part.name == file.name,
                  part.size == nil || file.size == 0 || part.size == file.size else {
                throw SendError.draftNotSaved("Check the saved attachments in Drafts.")
            }
            blobs[file.blobId] = blob
        }
        try work.mutate(id) { stored in
            guard stored.fileRefresh == refresh else { return }
            stored.fileBlobs = blobs
            stored.fileRefresh = nil
        }
        emit(.draftsChanged)
    }

    /// Destroys older versions, but only those still drafts in Drafts: one another client sent (or filed) since is not
    /// this draft's to destroy, and is let go. The destroy is conditioned on the state the check read, and a mismatch
    /// checks again.
    private func destroyStale(_ id: String) async throws {
        guard let d = try work.draft(id), !d.staleEmailIds.isEmpty else { return }
        let acct: JSONValue = .string(try await client.accountId())
        guard let draftsId = try mail.read({ try $0.mailboxId(role: "drafts") }) else { throw SendError.noMailbox("drafts") }
        // Each chunk is read with one `Email/get` and destroyed with one `Email/set` (RFC 8620 section 5.1 and 5.3).
        let session = try await client.sessionIfNeeded()
        let page = max(1, min(session.maxObjectsInGet, session.maxObjectsInSet))
        var chunks: [[String]] = []
        var rest = d.staleEmailIds[...]
        while !rest.isEmpty {
            chunks.append(Array(rest.prefix(page)))
            rest = rest.dropFirst(page)
        }
        for ids in chunks {
            for attempt in 1...3 {
                var b = RequestBuilder()
                let g = b.add("Email/get", ["accountId": acct, "ids": .strings(ids), "properties": ["id", "mailboxIds", "keywords"]])
                let sent = try await addSubmissionCheck(&b, emailIds: ids, accountId: acct)
                let response = try await client.call(b)
                let got = try response.result(g, as: GetDTO<EmailDTO>.self)
                // A submission names it: another client sent it, though its filing failed and it still looks like a
                // draft. Unknown (the check was refused or cut short): none is destroyed.
                guard let submitted = sent(response)?.emails else { break }
                let drafts = got.list.filter {
                    $0.mailboxIds?[draftsId] == true && $0.keywords?["$draft"] == true && !submitted.contains($0.id)
                }.map(\.id)
                // Gone, or no longer a draft: either way nothing to destroy here.
                var gone = Set(got.notFound ?? []).union(got.list.map(\.id)).subtracting(drafts)
                // Those that left Drafts some other way than this destroy: another client may have sent them.
                var elsewhere = gone
                var mismatch = false
                if !drafts.isEmpty {
                    var set = RequestBuilder()
                    var args: [String: JSONValue] = ["accountId": acct, "ifInState": .string(got.state), "destroy": .strings(drafts)]
                    if session.supportsDraftEdits, let links = d.replacements(for: drafts) {
                        args["draftReplacedBy"] = .object(links.mapValues(JSONValue.string))
                        set.using.insert(Capability.activity)
                    }
                    let s = set.add("Email/set", args)
                    do {
                        let result = try await client.call(set).result(s, as: SetDTO.self)
                        gone.formUnion(result.destroyed ?? [])
                        let vanished = (result.notDestroyed ?? [:]).filter { $0.value.type == "notFound" }.keys
                        gone.formUnion(vanished)
                        elsewhere.formUnion(vanished)
                    } catch JMAPError.method(type: "stateMismatch", _) {
                        // Changed since the check: check again, or leave it for the next save or sync.
                        mismatch = true
                    }
                }
                let settled = gone, left = elsewhere
                try work.mutate(id) { d in
                    d.staleEmailIds.removeAll { settled.contains($0) }
                    d.draftReplacedBy = d.replacements(for: d.staleEmailIds)
                    // Kept for the next send, which holds for review rather than send a message that may have gone.
                    if !left.isEmpty, !d.isDiscarded { d.versionsGone = Array(Set(d.versionsGone ?? []).union(left)).sorted() }
                }
                if !mismatch || attempt == 3 { break }
            }
        }
    }

    /// Adds to `b` a look for submissions of the Emails (`EmailSubmission/query` with `emailIds`, RFC 8621 section 7.3).
    /// On a standard server a submission can succeed while its `onSuccessUpdateEmail` filing fails, which leaves the
    /// sent Email a `$draft` in Drafts: only a submission tells it from a draft. One canceled, or with `outbound` failed
    /// or canceled, sent nothing. The returned reader gives the Emails a submission names and the submission state the
    /// look read, or nil when the server refused the look, may have listed only some, or listed one it then could not
    /// return: an incomplete answer proves nothing, and the caller assumes the worst. A server may drop a submission
    /// once it is sent (RFC 8621 section 7), so none found is not proof either. An account without submission has no
    /// submissions to look for. The state is read before the query (`EmailSubmission/get` with no ids): a submission
    /// another client makes between the query and the get then fails a create conditioned on it, rather than passing
    /// with a state that already includes it.
    private func addSubmissionCheck(_ b: inout RequestBuilder, emailIds: [String], accountId acct: JSONValue) async throws
        -> @Sendable (JMAPResponse) -> (emails: Set<String>, state: String?)? {
        let session = try await client.sessionIfNeeded()
        guard session.mailAccountHas(Capability.submission) else { return { _ in ([], nil) } }
        let outbound = session.mailAccountHas(Capability.outbound)
        let limit = max(1, session.maxObjectsInGet)
        let before = b.add("EmailSubmission/get", ["accountId": acct, "ids": [], "properties": ["id"]])
        let q = b.add("EmailSubmission/query", ["accountId": acct, "filter": ["emailIds": .strings(emailIds)],
                                                "limit": .number(Double(limit))])
        var properties: [JSONValue] = ["id", "emailId", "undoStatus"]
        if outbound { properties += ["sendState"] }
        let g = b.add("EmailSubmission/get", ["accountId": acct, "#ids": q.ref("/ids"), "properties": .array(properties)])
        return { response in
            // A page as long as the limit the server says it lists may have more behind it (RFC 8620 section 5.5).
            guard let state = (try? response.result(before))?["state"]?.string,
                  let page = try? response.result(q), let ids = page["ids"]?.array?.compactMap(\.string),
                  ids.count < min(limit, page["limit"]?.int ?? limit),
                  let got = try? response.result(g, as: GetDTO<SubmissionDTO>.self) else { return nil }
            // Every id listed must come back: one the get reports `notFound` may be the very submission looked for.
            guard Set(ids).isSubset(of: got.list.map(\.id)) else { return nil }
            let emails = Set(got.list.filter { s in
                s.undoStatus != "canceled" && !(outbound && ["failed", "canceled"].contains(s.sendState ?? ""))
            }.compactMap(\.emailId))
            return (emails, state)
        }
    }

    /// Looks through the whole Drafts mailbox, newest first a page at a time, since the lost create is usually the
    /// newest. `id` is nil only once every page has been read: an empty page, since a server may list fewer than asked
    /// for (RFC 8620 section 5.5). Nil when the listing kept moving, so the search is incomplete (`findByMessageId`).
    private func findDraft(messageId: String, draftsId: String, accountId: JSONValue) async throws -> DraftLookup? {
        try await findByMessageId(filter: ["inMailbox": .string(draftsId)], accountId: accountId, first: true) {
            $0.contains(messageId)
        }.map { DraftLookup(id: $0.first) }
    }

    /// A completed search of Drafts: the Email found, if any.
    struct DraftLookup { var id: String? }

    /// The Emails anywhere in the account whose Message-ID is one of `lost`'s, from an hour before the earliest create
    /// went out (for clock skew). A copy another device sent may be filed anywhere, and the server may replace it with
    /// its own Sent copy. Nil when the search could not read a complete listing (`findByMessageId`).
    private func findCreated(_ lost: [String: Date]) async throws -> [String]? {
        guard let earliest = lost.values.min() else { return [] }
        let acct: JSONValue = .string(try await client.accountId())
        let after = JMAPDate.format(earliest.addingTimeInterval(-3600))
        return try await findByMessageId(filter: ["after": .string(after)], accountId: acct, first: false) { ids in
            ids.contains { lost[$0] != nil }
        }
    }

    /// The Emails matching `filter` whose Message-IDs pass `matches`, newest first a page at a time until an empty page
    /// (RFC 8620 section 5.5). Pages are read by position, so a listing that changed between pages (its `queryState`
    /// moved: a message deleted before the one sought shifts it behind the next position) starts over, up to three
    /// times. Nil when it kept moving: the result is not complete, and proves nothing. `first`: stop at the first found.
    private func findByMessageId(filter: JSONValue, accountId: JSONValue, first: Bool,
                                 _ matches: ([String]) -> Bool) async throws -> [String]? {
        let page = max(1, min(500, try await client.sessionIfNeeded().maxObjectsInGet))
        for _ in 1...3 {
            var position = 0
            var found: [String] = []
            var queryState: String?
            while true {
                var b = RequestBuilder()
                let q = b.add("Email/query", ["accountId": accountId, "filter": filter,
                                              "sort": [["property": "receivedAt", "isAscending": false]],
                                              "position": .number(Double(position)), "limit": .number(Double(page))])
                let g = b.add("Email/get", ["accountId": accountId, "#ids": q.ref("/ids"), "properties": ["id", "messageId"]])
                let response = try await client.call(b)
                let listing = try response.result(q, as: QueryDTO.self)
                let list = try response.result(g, as: GetDTO<EmailDTO>.self).list
                if position == 0 { queryState = listing.queryState } else if listing.queryState != queryState { break }
                found += list.filter { matches($0.messageId ?? []) }.map(\.id)
                // One found is found, whatever the listing did since.
                if first, !found.isEmpty { return found }
                if listing.ids.isEmpty { return found }
                position += listing.ids.count
            }
        }
        return nil
    }

    /// Whether the server Email `id` is still this draft's to send.
    enum DraftCheck {
        /// Still a draft in Drafts that no submission names. `submissionState`: the state the look read, which the
        /// submission is conditioned on (nil when the account has no submissions to look at).
        case clear(submissionState: String?)
        /// Removed from the server.
        case removed(String)
        /// No longer a draft, named by a submission (sent by another client), or the look could not tell.
        case taken(String)
    }

    /// Checks the server Email `id` against Drafts and submissions (`addSubmissionCheck`). `versions`: other copies of
    /// the same draft (the one a save replaced, a lost create, older versions); a submission naming any of them means
    /// another client sent this draft, so it is taken too.
    private func checkDraft(_ id: String, versions: [String] = []) async throws -> DraftCheck {
        guard let draftsId = try mail.read({ try $0.mailboxId(role: "drafts") }) else { return .clear(submissionState: nil) }
        let acct: JSONValue = .string(try await client.accountId())
        var b = RequestBuilder()
        let g = b.add("Email/get", ["accountId": acct, "ids": [.string(id)], "properties": ["id", "mailboxIds", "keywords"]])
        let others = versions.filter { $0 != id }
        let sent = try await addSubmissionCheck(&b, emailIds: [id] + others, accountId: acct)
        let response = try await client.call(b)
        let got = try response.result(g, as: GetDTO<EmailDTO>.self)
        guard let e = got.list.first(where: { $0.id == id }) else {
            return .removed("Its copy on the server was removed, maybe sent from another device. Review it before sending.")
        }
        guard e.mailboxIds?[draftsId] == true, e.keywords?["$draft"] == true else {
            return .taken("Its copy on the server is no longer a draft, maybe sent from another device. Review it before sending.")
        }
        guard let submitted = sent(response) else {
            return .taken("The server didn't say whether another device sent it. Review it before sending.")
        }
        if submitted.emails.contains(id) { return .taken("Another device sent its copy on the server. Review it before sending.") }
        if !submitted.emails.isDisjoint(with: others) {
            return .taken("Another device sent an earlier copy of it. Review it before sending.")
        }
        return .clear(submissionState: submitted.state)
    }

    /// Pushes drafts that changed while offline, and finishes stale-version cleanup. A draft the server refuses
    /// stays here as it is, to be tried again at the next sync, and the others still go: only a reason that holds for
    /// the whole account (out of reach, signed out) stops the sync.
    func reconcileDrafts() async throws {
        guard mailboxAccess().canDraft else { return }
        let openIntents = Set(try work.intents().map(\.draftId))
        for d in try work.drafts() where !openIntents.contains(d.id) {
            guard !d.isSynced || !d.staleEmailIds.isEmpty || d.isDiscarded || d.pendingMessageId != nil else { continue }
            do {
                try await syncDraft(d.id)
            } catch let error as JMAPError where error.keepsWaiting {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
    }

    // MARK: Sending

    /// Sends a draft once. The send intent is recorded before the request. A lost or timed-out
    /// response becomes `unknown` and is never retried (design.md "Sending"). When the server can't be reached before
    /// anything has gone out, the send waits (`queued`) and goes out at the next sync.
    /// Pass `holdFor` (seconds) to request RFC 4865 `HOLDFOR` undo-send, or `sendAt` for RFC 4865 `HOLDUNTIL`
    /// scheduled send, when the server advertises `maxDelayedSend`. When `remindIfNoReply` is set, a follow-up
    /// reminder is armed automatically once the submission succeeds.
    @discardableResult
    public func send(draftId: String, holdFor: Int? = nil, sendAt: Date? = nil, remindIfNoReply: Date? = nil) async throws -> SendIntent {
        try await tracked { try await self.send(draftId: draftId, replacing: nil, holdFor: holdFor, sendAt: sendAt, remindIfNoReply: remindIfNoReply) }
    }

    /// Cancel and reverse the filing in the same submission request. A server can accept
    /// cancellation but reject the implicit Email/set, so check both results separately.
    private func cancel(_ submissionId: String) async throws -> JSONValue? {
        guard !closed else { return nil }
        let acct = JSONValue.string(try await client.accountId())
        var args: [String: JSONValue] = [
            "accountId": acct,
            "update": [submissionId: ["undoStatus": .string("canceled")]],
        ]
        if let drafts = try mail.read({ try $0.mailboxId(role: "drafts") }) {
            var patch: [String: JSONValue] = ["keywords/$draft": true, "mailboxIds/\(drafts)": true]
            if let sent = try mail.read({ try $0.mailboxId(role: "sent") }) {
                patch["mailboxIds/\(sent)"] = .null
            }
            args["onSuccessUpdateEmail"] = [submissionId: .object(patch)]
        }
        var b = RequestBuilder()
        let set = b.add("EmailSubmission/set", args)
        let response = try await client.call(b)
        let res = try response.result(set)
        guard res["updated"]?[submissionId] != nil else {
            let type = res["notUpdated"]?[submissionId]?["type"]?.string
            if type == "cannotUnsend" || type == "notFound" { return nil }
            throw JMAPError.badResponse("Couldn't confirm cancellation. Check Sent before trying again.")
        }
        return response.all(set).first { $0.name == "Email/set" }?.args["updated"] ?? .null
    }

    /// A confirmed cancellation can reopen even a local draft retired by a standard JMAP send.
    public func cancelAndReopen(submissionId: String, emailId: String, draft: Draft) async throws -> Draft? {
        guard let filed = try await cancel(submissionId) else { return nil }
        let intent = try work.intents().first { $0.submissionId == submissionId }
        let restored = try work.reopenCanceled(draft, emailId: emailId, submissionId: submissionId, filed: filed[emailId] != nil)
        if let intent { try resolveSendDone(intent.id, restore: true) }
        emit(.sendsChanged)
        emit(.draftsChanged)
        requestSync()
        return restored
    }

    public func cancelSend(submissionId: String) async throws -> Bool {
        guard try await cancel(submissionId) != nil else { return false }
        try mail.write { db in
            try db.execute(sql: "UPDATE submission SET undo_status = 'canceled', send_state = 'canceled' WHERE id = ?",
                           arguments: [submissionId])
        }
        if let intent = try work.intents().first(where: { $0.submissionId == submissionId }) {
            try resolveSendDone(intent.id, restore: true)
            try work.deleteIntent(intent.id)
        }
        emit(.sendsChanged)
        emit(.draftsChanged)
        requestSync()
        return true
    }

    /// Pending scheduled/delayed submissions (`HOLDUNTIL` / `HOLDFOR`), earliest first, enriched with local draft
    /// metadata when the submitted email has not yet synced into `mail.sqlite`.
    public nonisolated func scheduledSubmissions() throws -> [ScheduledSubmission] {
        var list = try mail.read { try $0.scheduledSubmissions() }
        guard !list.isEmpty else { return list }
        let intents = (try? work.intents()) ?? []
        let draftsById = Dictionary(((try? work.drafts()) ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for idx in list.indices {
            guard list[idx].subject.isEmpty || list[idx].recipients.isEmpty else { continue }
            let draft = intents.first(where: { $0.submissionId == list[idx].submissionId || (!list[idx].emailId.isEmpty && $0.emailId == list[idx].emailId) })
                .flatMap { draftsById[$0.draftId] }
                ?? draftsById.values.first(where: { !list[idx].emailId.isEmpty && $0.serverEmailId == list[idx].emailId })
            guard let draft else { continue }
            if list[idx].subject.isEmpty { list[idx].subject = draft.subject }
            if list[idx].recipients.isEmpty { list[idx].recipients = draft.to + draft.cc + (draft.bcc ?? []) }
        }
        return list
    }

    /// Cancels a scheduled submission via `EmailSubmission/set` (`undoStatus: "canceled"`), returning false if the
    /// submission has already been released or no longer exists.
    public func cancelScheduledSend(submissionId: String) async throws -> Bool {
        try await cancelSend(submissionId: submissionId)
    }

    /// Runs a send the user asked for as a task the account knows of, so `stopWork` and `close` can cancel it and wait
    /// for it: a send still in its checks when the account's removal starts never goes out.
    private func tracked(_ body: @escaping @Sendable () async throws -> SendIntent) async throws -> SendIntent {
        guard !closed else { throw CancellationError() }
        let key = UUID()
        // Cleared by the task itself, so `drainSends` returns with none left registered.
        let task = Task {
            defer { self.directSends[key] = nil }
            return try await body()
        }
        directSends[key] = task
        return try await task.value
    }

    /// Cancels the sends the user asked for and waits for them (`stopWork`, `close`). One whose request was already out
    /// keeps the outcome it gets, unknown included.
    func drainSends() async {
        for t in directSends.values { t.cancel() }
        for t in directSends.values { _ = try? await t.value }
    }

    /// Sends what waited for the server, each once, oldest first. One the server refuses, or that can no longer go
    /// (no recipients, no identity), becomes "Not sent". Still out of reach: they keep waiting, and the sync shows
    /// the account offline.
    func sendQueued() async throws {
        for i in try work.intents() where i.state == .queued {
            do {
                // Back to waiting means the server went out of reach again: the rest would wait too, and the sync
                // shows the account offline and tries again.
                if try await send(draftId: i.draftId, replacing: i.id, sendAt: i.sendAt, remindIfNoReply: i.remindIfNoReply).state == .queued {
                    throw JMAPError.noConnection("The server could not be reached")
                }
            } catch SendError.alreadySending, SendError.withdrawn {
                continue
            } catch let error as JMAPError where error.keepsWaiting {
                throw error
            } catch is CancellationError {
                // The sync was stopped, not the send refused: it keeps waiting.
                throw CancellationError()
            } catch {
                try resolveSendDone(i.id, restore: true)
                let denied = (error as? SendError) == .permissionDenied || (mailboxAccess().allowed != nil && (error as? SendError) == .fromRemoved)
                try work.update(i.id, state: denied ? .held : .failed, error: Self.reason(error))
                emit(.sendsChanged)
            }
        }
    }

    /// Takes a waiting send back so its draft can be edited. False when it has already started going out.
    public func withdraw(intentId: String) throws -> Bool {
        let taken = try work.withdraw(intentId)
        if taken { try resolveSendDone(intentId, restore: true); emit(.sendsChanged); emit(.draftsChanged) }
        return taken
    }

    static func reason(_ error: Error) -> String {
        switch error {
        case SendError.permissionDenied: "This account no longer allows this action"
        case SendError.noRecipients: "No recipients"
        case SendError.noIdentity: "No sending address"
        case SendError.fromRemoved: "Its From address is no longer on this account"
        case SendError.noDraft: "The draft is gone"
        case SendError.noMailbox(let role): "The account has no \(role) mailbox"
        case SendError.draftNotSaved(let why): why
        case SendError.scheduleUnsupported(let why): why
        default: String(describing: error)
        }
    }

    /// Method errors after which the server's state is undefined or partly changed (RFC 8620 section 3.6.2): a
    /// submission may have been made, so the send is unknown, never failed.
    static func mayHaveApplied(_ methodError: String) -> Bool {
        ["serverFail", "serverPartialFail", "serverUnavailable"].contains(methodError)
    }

    private func send(draftId: String, replacing: String?, holdFor: Int? = nil, sendAt: Date? = nil, remindIfNoReply: Date? = nil) async throws -> SendIntent {
        guard !closed else { throw CancellationError() }
        guard mailboxAccess().canSend else { throw SendError.permissionDenied }
        // One send per draft at a time: a second call while the first awaits the server would submit twice.
        guard !sendsInFlight.contains(draftId) else { throw SendError.alreadySending }
        sendsInFlight.insert(draftId)
        defer { sendsInFlight.remove(draftId) }
        let intents = try work.intents()
        if intents.contains(where: { $0.draftId == draftId && $0.state != .failed && $0.id != replacing }) {
            throw SendError.alreadySending
        }
        guard let local = try work.draft(draftId) else { throw SendError.noDraft }
        guard local.hasRecipients else { throw SendError.noRecipients }
        guard !local.isDiscarded else { throw SendError.noDraft }
        let replaced = replacing.flatMap { r in intents.first { $0.id == r } }
        // A waiting send going out at a sync keeps its place in the queue and its id: an attempt that never left this
        // device does not move it behind sends queued after it.
        let waiting = replaced?.state == .queued ? replaced : nil
        let effectiveSendAt = sendAt ?? waiting?.sendAt
        let effectiveRemind = remindIfNoReply ?? waiting?.remindIfNoReply
        // Send Again on an unknown or held send is the user's decision over what another device may have done: the
        // draft's server copy is not checked. Every other send checks it first, since another client may have sent it.
        // A Send Now that found the server out of reach waits with that decision (`overrideRevision`), for the content
        // the user saw.
        let decided = replaced?.state == .queued && local.overrideRevision == local.revision
        let checks = !decided && (replaced.map { $0.state == .queued || $0.state == .failed } ?? true)

        /// Holds the send for review, with the reason: nothing goes out. A waiting send keeps its id and the revision it
        /// was queued with, so Send Now names it as an alias if it reached the server from another copy of this device.
        func hold(_ why: String, emailId: String) throws -> SendIntent {
            guard !closed else { throw CancellationError() }
            let held = SendIntent(id: waiting?.id ?? UUID().uuidString.lowercased(), draftId: draftId, emailId: emailId,
                                  state: .held, submissionId: nil, error: why, createdAt: waiting?.createdAt ?? Date(),
                                  sentRevision: waiting?.sentRevision ?? local.revision,
                                  sendAt: effectiveSendAt, remindIfNoReply: effectiveRemind)
            guard try work.insert(held, replacing: replacing) else { throw SendError.withdrawn }
            emit(.sendsChanged)
            return held
        }
        /// Why `check` stops the send, if it does. A copy removed meanwhile stops only a waiting send: a send the user
        /// just asked for is refused by the server instead, and Send Again saves the draft anew.
        func stops(_ check: DraftCheck) -> String? {
            switch check {
            case .clear: nil
            case .removed(let why): waiting == nil ? nil : why
            case .taken(let why): why
            }
        }

        let synced: Draft?
        var submissionState: String?
        var lookedFor: [String: Date] = [:]
        // Every other copy of this draft the server may hold: a submission naming one of them means another client
        // sent it. Older versions are read now, since a save lets go of one a submission names.
        let delivered = try work.deliveredMaybe(draftId)
        var versions = local.staleEmailIds.filter { !delivered.contains($0) }
        do {
            // The copy a save would replace: another device may have sent it (or removed it, as a server that replaces
            // the sent copy with its own does) since, and sending this draft would deliver it twice. A copy the save
            // keeps is checked below.
            if checks, !local.isSynced, let prior = local.serverEmailId {
                switch try await checkDraft(prior) {
                case .clear: versions.append(prior)
                case .removed(let why), .taken(let why): return try hold(why, emailId: prior)
                }
            }
            synced = try await syncDraft(draftId)
            // An older copy that left Drafts other than by this device's cleanup (a save in the background, say).
            if checks, let gone = synced?.versionsGone?.first {
                return try hold("An earlier copy of it left Drafts, maybe sent from another device. Review it before sending.", emailId: gone)
            }
            // A create whose answer was lost may have landed, and another device may have sent that copy: it is looked
            // for through the whole account, since a sent copy leaves Drafts.
            // The record stays until this send is on record: a send cut off before then looks again.
            if checks, let lost = synced?.lostCreates, !lost.isEmpty {
                guard let found = try await findCreated(lost) else {
                    return try hold("The server's mail kept changing while this device looked for an earlier copy of it. Review it before sending.", emailId: "")
                }
                for f in found where f != synced?.serverEmailId {
                    switch try await checkDraft(f) {
                    case .clear: versions.append(f)
                    case .removed(let why), .taken(let why): return try hold(why, emailId: f)
                    }
                }
                lookedFor = lost
            }
            if checks, let d = synced, d.isSynced, let emailId = d.serverEmailId {
                let check = try await checkDraft(emailId, versions: versions)
                if let why = stops(check) { return try hold(why, emailId: emailId) }
                if case .clear(let state) = check { submissionState = state }
            }
            // A token refresh that is due happens now, before the submission: failing here, nothing has gone out.
            _ = try await client.credentials.bearer()
        } catch let error as JMAPError where error.isUnreachable {
            // The account is being removed: what cut the request off was its teardown, and nothing is recorded.
            guard !closed else { throw CancellationError() }
            // The draft could not be saved to the server, so no submission was made: nothing has gone out. It waits
            // here, and a waiting send that is still out of reach keeps waiting as it was.
            if let replacing, try work.intents().contains(where: { $0.id == replacing && $0.state == .queued }) {
                throw error
            }
            // The revision it waits with: a restored copy of this device can tell its key carried the same content.
            let queued = SendIntent(id: UUID().uuidString.lowercased(), draftId: draftId, emailId: "", state: .queued,
                                    submissionId: nil, error: nil, createdAt: Date(),
                                    sentRevision: (try? work.draft(draftId))?.revision ?? local.revision,
                                    sendAt: effectiveSendAt, remindIfNoReply: effectiveRemind)
            guard try work.insert(queued, replacing: replacing) else { throw SendError.withdrawn }
            if !checks { try work.mutate(draftId) { $0.overrideRevision = local.revision } }
            emit(.sendsChanged)
            return queued
        }
        guard let d = synced else { throw SendError.noDraft }
        guard d.isSynced, let emailId = d.serverEmailId else { throw SendError.draftNotSaved("changed while saving") }
        let (draftsId, sentId) = try mail.read { db in (try db.mailboxId(role: "drafts"), try db.mailboxId(role: "sent")) }
        guard let draftsId else { throw SendError.noMailbox("drafts") }
        guard let identityId = d.identityId else { throw SendError.noIdentity }

        let acct: JSONValue = .string(try await client.accountId())
        let session = try await client.sessionIfNeeded()
        let outbound = session.mailAccountHas(Capability.outbound)
        if isShared || mailboxAccess().allowed != nil {
            try await refreshAccountAccess()
            guard mailboxAccess().canSend else { throw SendError.permissionDenied }
            guard try mail.read({ try $0.identities().contains { $0.id == identityId } }) else { throw SendError.fromRemoved }
        }
        let scheduledAt: Date?
        if let target = effectiveSendAt, target > Date() {
            guard session.maxDelayedSend > 0 else {
                throw SendError.scheduleUnsupported("This server doesn't support scheduled sending.")
            }
            guard target.timeIntervalSinceNow <= TimeInterval(session.maxDelayedSend) else {
                throw SendError.scheduleUnsupported("The scheduled time is further out than this server allows.")
            }
            scheduledAt = target
        } else {
            scheduledAt = nil
        }
        // A server that takes one call a request gets the read-only `Email/get` in a request of its own: one that fails
        // then sent nothing, and the send waits rather than becoming unknown.
        let checkAlone = session.maxCallsInRequest < 2
        var intent = SendIntent(id: waiting?.id ?? UUID().uuidString.lowercased(), draftId: draftId, emailId: emailId,
                                state: .sending, submissionId: nil, error: nil, createdAt: waiting?.createdAt ?? Date(),
                                sentRevision: d.revision, sendAt: scheduledAt, remindIfNoReply: effectiveRemind)
        // The account's removal started during the checks: nothing is recorded or sent.
        guard !closed else { throw CancellationError() }
        // A waiting send the user took back while its draft was being saved does not go out.
        guard try work.insert(intent, replacing: replacing) else { throw SendError.withdrawn }
        emit(.sendsChanged)
        // Read after the intent is recorded: replacing a lost send is what adds its key.
        let stored = try work.draft(draftId)
        let lostKeys = stored?.lostSendKeys
        // Checked, or the user's decision: once the server has answered the submission, what left Drafts and the lost
        // creates looked for are no reason to hold the next send. A send that waits keeps them, and is checked again.
        let looked = lookedFor
        func checksDone() throws {
            try work.mutate(draftId) { d in
                d.versionsGone = nil
                d.overrideRevision = nil
                d.lostCreates = d.lostCreates?.filter { looked[$0.key] == nil }
                if d.lostCreates?.isEmpty == true { d.lostCreates = nil }
            }
        }
        /// Nothing has gone out: the send waits for the server. Send Again's decision waits with it, for the revision
        /// the user saw (`overrideRevision`).
        func requeue() throws {
            intent.state = .queued
            try work.update(intent.id, state: .queued)
            if !checks { try work.mutate(draftId) { $0.overrideRevision = local.revision } }
            emit(.sendsChanged)
        }

        // With no Sent mailbox the Email stays in Drafts: an Email must be in a mailbox (RFC 8621 section 4.1.1).
        var onSuccess: [String: JSONValue] = ["keywords/$draft": nil]
        if let sentId {
            onSuccess["mailboxIds/\(draftsId)"] = .null
            onSuccess["mailboxIds/\(sentId)"] = true
        }
        var create: [String: JSONValue] = ["identityId": .string(identityId), "emailId": .string(emailId)]
        if let scheduledAt,
           let fromEmail = (try? mail.read { try $0.identities().first { $0.id == identityId }?.email }) {
            let rcpts = (d.to + d.cc + (d.bcc ?? [])).map(\.email).filter { !$0.isEmpty }
            if !rcpts.isEmpty {
                create["envelope"] = .object([
                    "mailFrom": .object([
                        "email": .string(fromEmail),
                        "parameters": .object(["HOLDUNTIL": .string(JMAPDate.format(scheduledAt))]),
                    ]),
                    "rcptTo": .array(rcpts.map { .object(["email": .string($0)]) }),
                ])
            }
        } else if let holdFor, holdFor > 0, session.maxDelayedSend >= holdFor,
                  let fromEmail = (try? mail.read { try $0.identities().first { $0.id == identityId }?.email }) {
            let rcpts = (d.to + d.cc + (d.bcc ?? [])).map(\.email).filter { !$0.isEmpty }
            if !rcpts.isEmpty {
                create["envelope"] = .object([
                    "mailFrom": .object([
                        "email": .string(fromEmail),
                        "parameters": .object(["HOLDFOR": .string(String(holdFor))]),
                    ]),
                    "rcptTo": .array(rcpts.map { .object(["email": .string($0)]) }),
                ])
            }
        }
        if session.mailAccountHas(Capability.tracking), d.track == true { create["track"] = true }
        if outbound {
            // The intent id is the idempotency key, and earlier sends of this same content that may have landed are its
            // aliases (cf-mail-server `docs/extensions/outbound.md`): a repeat is answered with the submission already
            // made. A lost send of other content is never named: the server would answer this message with that one.
            create["idempotencyKey"] = .string(intent.id)
            if isShared, session.selectedAccount?.accountCapabilities[Capability.outbound]?["sharedDraftKey"]?.bool == true {
                create["sharedDraftKey"] = .string(d.versionFamily)
            }
            // Read after the intent is recorded: replacing a lost send is what adds its key.
            let content = d.contentFingerprint
            let aliases = (lostKeys ?? []).filter { $0 != intent.id && stored?.lostSendContent?[$0] == content }.prefix(4)
            if !aliases.isEmpty { create["idempotencyAliases"] = .strings(Array(aliases)) }
        }

        var response: JMAPResponse
        // The answer to the `Email/get` beside the submission, or in a request of its own (`checkAlone`).
        var checked: JMAPResponse?
        var result: SetDTO
        var check: CallRef
        var s: CallRef
        var attempt = 0
        while true {
            attempt += 1
            var b = RequestBuilder()
            var c = RequestBuilder()
            // Whether the Email is still there, asked in the same request: one removed elsewhere is refused.
            let get: [String: JSONValue] = ["accountId": acct, "ids": [.string(emailId)], "properties": ["id"]]
            if checkAlone { check = c.add("Email/get", get) } else { check = b.add("Email/get", get) }
            var args: [String: JSONValue] = [
                "accountId": acct,
                "create": ["send": .object(create)],
                "onSuccessUpdateEmail": ["#send": .object(onSuccess)],
            ]
            // Conditioned on the submissions the check read: one another client made since refuses it whole.
            if let submissionState { args["ifInState"] = .string(submissionState) }
            s = b.add("EmailSubmission/set", args)
            if closed {
                // The account's removal started while the send was being prepared: it never goes out.
                try requeue()
                throw CancellationError()
            }
            if checkAlone {
                // Read-only: whatever stops it, the submission request has not started.
                do {
                    checked = try await client.call(c)
                } catch {
                    guard !closed else { try requeue(); throw CancellationError() }
                    if case JMAPError.unauthorized = error { setStatus(.signedOut) }
                    try requeue()
                    if waiting != nil { throw error }
                    return intent
                }
            }
            do {
                response = try await client.call(b)
                result = try response.result(s, as: SetDTO.self)
                break
            } catch JMAPError.method(type: "stateMismatch", _) where submissionState != nil {
                // Nothing was made. A submission changed since the check: look again, and hold the send if the draft
                // is no longer clear or keeps moving.
                let again = try? await checkDraft(emailId, versions: versions)
                if attempt < 3, case .clear(let state)? = again {
                    submissionState = state
                    continue
                }
                let why = again.flatMap(stops) ?? "The server's sends kept changing while it was checked. Review it before sending."
                intent.state = .held
                intent.error = why
                try work.update(intent.id, state: .held, error: why)
                emit(.sendsChanged)
                return intent
            } catch let JMAPError.method(type, description) where !Self.mayHaveApplied(type) {
                // The server refused the call before doing anything.
                try checksDone()
                intent.state = .failed
                intent.error = description ?? type
                try resolveSendDone(intent.id, restore: true)
                try work.update(intent.id, state: .failed, error: intent.error)
                emit(.sendsChanged)
                return intent
            } catch let error as JMAPError where error.isNoConnection || (outbound && error.isBusy) || error == .unauthorized {
                // The request never left this device, or (with `outbound`) the server asked to wait before any method ran
                // (429, or 503 while cf-mail-server hands the account to a restored copy), or it refused the token before
                // any method ran (401, 403): nothing has gone out, and a retry carries the same idempotency key, so it
                // can't send twice. The send waits for the server, or for a new sign-in. A waiting send going out at a
                // sync passes the reason on, so the sync shows the account offline, waits as long as the server asked, or
                // shows it signed out.
                if error == .unauthorized { setStatus(.signedOut) }
                try requeue()
                if waiting != nil { throw error }
                return intent
            } catch {
                // The request may have reached the server. Never resend on a guess.
                try checksDone()
                intent.state = .unknown
                intent.error = String(describing: error)
                try work.update(intent.id, state: .unknown, error: intent.error)
                emit(.sendsChanged)
                return intent
            }
        }

        if let err = result.notCreated?["send"] {
            if err.type == "rateLimit" {
                // Not created, and the server asks to wait: the send waits, and goes out after the account's backoff.
                try requeue()
                if waiting != nil { throw JMAPError.busy(retryAfter: nil) }
                return intent
            }
            try checksDone()
            if Self.mayHaveApplied(err.type) {
                // The server's state is undefined: the submission may have been made (RFC 8620 section 3.6.2).
                intent.state = .unknown
                intent.error = err.description ?? err.type
                try work.update(intent.id, state: .unknown, error: intent.error)
                emit(.sendsChanged)
                return intent
            }
            intent.state = .failed
            intent.error = err.description ?? err.type
            if (try? (checked ?? response).result(check))?["notFound"]?.array?.contains(.string(emailId)) == true {
                // Its server copy was removed, maybe by a send from another device. This copy stays a draft with no
                // server copy, so Send Again saves it anew rather than being refused for good.
                intent.error = "Its copy on the server was removed, maybe sent from another device. Send Again sends this copy."
                try work.mutate(draftId) { d in
                    guard d.serverEmailId == emailId else { return }
                    d.serverEmailId = nil
                    d.syncedRevision = nil
                }
                emit(.draftsChanged)
            }
            try resolveSendDone(intent.id, restore: true)
            try work.update(intent.id, state: .failed, error: intent.error)
            emit(.sendsChanged)
            return intent
        }
        try checksDone()
        guard let created = result.created?["send"], let subId = created["id"]?.string else {
            intent.state = .unknown
            intent.error = "no submission in the response"
            try work.update(intent.id, state: .unknown, error: intent.error)
            emit(.sendsChanged)
            return intent
        }
        // Sent, but the Email may not have been filed: Sent refused it, say. It would stay a draft on the server, so
        // the filing goes in the outbox, applied here and retried on its own at the next sync. Not with `outbound`:
        // that server files the message itself once it is sent, and puts it back in Drafts if it fails, so a filing
        // replayed here could move an unsent message into Sent.
        let filing = response.all(s).first { $0.name == "Email/set" || $0.name == "error" }
        if !outbound, filing?.name == "error" || filing?.args["notUpdated"]?[emailId] != nil {
            let threads = try mail.write { db in try db.enqueue([emailId: onSuccess]) }
            if !threads.isEmpty { emit(.threadsChanged(threads)) }
        }
        // The submission is mirrored in the cache and recorded on the intent. A crash before that leaves the intent
        // `sending`, which recovers as unknown.
        intent.state = .submitted
        intent.submissionId = subId
        // The earlier sends' keys now name a submission: either this one repeated, or this one claimed them.
        if lostKeys?.isEmpty == false {
            try work.mutate(draftId) { $0.lostSendKeys = nil; $0.lostSendContent = nil }
        }
        let serverSendAt = created["sendAt"]?.string.flatMap(JMAPDate.parse)
            ?? scheduledAt
            ?? (holdFor.flatMap { $0 > 0 && session.maxDelayedSend >= $0 ? Date().addingTimeInterval(TimeInterval($0)) : nil })
        let createdThreadId = created["threadId"]?.string
        try mail.write { db in
            // A sync that ran while this answer was out may have stored a later state (accepted, failed): it stays.
            if try db.submission(subId) == nil {
                try db.upsertSubmission(SubmissionDTO(id: subId, emailId: emailId, threadId: createdThreadId,
                                                      identityId: identityId, undoStatus: created["undoStatus"]?.string,
                                                      sendAt: serverSendAt,
                                                      sendState: created["sendState"]?.string ?? (outbound ? "queued" : nil)))
            }
            if let remindAt = effectiveRemind, !isSample {
                let targetThread: String?
                if let createdThreadId {
                    targetThread = createdThreadId
                } else if let storedThread = try String.fetchOne(db, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [emailId]) {
                    targetThread = storedThread
                } else if let replyOf = d.replyOf {
                    targetThread = try String.fetchOne(db, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [replyOf])
                } else {
                    targetThread = nil
                }
                if let targetThread {
                    try db.addFollowUp("remind", FollowUpCommand(threadId: targetThread, until: remindAt))
                    try db.upsertLocalSnooze(threadId: targetThread, until: remindAt, remindOnly: true)
                }
            }
        }
        if outbound {
            // The server has queued it, and says later whether it was sent. The draft stays, read-only, until then.
            try work.update(intent.id, state: .submitted, submissionId: subId)
        } else {
            // Without the extension, the created submission is the last word. Text saved while the submission was
            // out was not sent: it stays, as a new draft.
            try resolveSendDone(intent.id, restore: false)
            try work.finish(draftId, reason: "sent", sentRevision: d.revision)
        }
        emit(.sendsChanged)
        emit(.draftsChanged)
        requestSync()
        return intent
    }

    /// Follows each submitted send to the server's verdict (cf-mail-server `docs/extensions/outbound.md`). Accepted:
    /// the draft and the intent leave `work.sqlite`, and the server's own Sent copy replaces the submitted Email, so
    /// nothing is kept locally. Failed or canceled: the intent shows the reason and the draft stays, back in Drafts
    /// on the server. Unknown: shown and never resent. A submitted send waits only on a server with the extension: one
    /// that no longer advertises it can't say how the send went, so the send becomes unknown for the user to decide.
    func settleSends() async throws {
        let waiting = try work.intents().filter { $0.state == .submitted }
        guard !waiting.isEmpty else { return }
        let outbound = try await client.sessionIfNeeded().mailAccountHas(Capability.outbound)
        var unlisted: [SendIntent] = []
        for i in waiting {
            guard outbound else {
                try work.update(i.id, state: .unknown, error: "The server no longer reports whether it was sent")
                continue
            }
            guard let id = i.submissionId, let s = try mail.read({ try $0.submission(id) }) else {
                unlisted.append(i)
                continue
            }
            try settle(i, s)
        }
        if !unlisted.isEmpty {
            // Not in the cache: ask for it. One the server no longer has can't be told apart from a lost send.
            let acct: JSONValue = .string(try await client.accountId())
            // At most `maxObjectsInGet` ids a request (RFC 8620 section 5.1).
            let page = max(1, try await client.sessionIfNeeded().maxObjectsInGet)
            var ids = unlisted.compactMap(\.submissionId)[...]
            var list: [SubmissionDTO] = []
            while !ids.isEmpty {
                var b = RequestBuilder()
                let g = b.add("EmailSubmission/get", ["accountId": acct, "ids": .strings(Array(ids.prefix(page)))])
                list += try await client.call(b).result(g, as: GetDTO<SubmissionDTO>.self).list
                ids = ids.dropFirst(page)
            }
            try mail.write { db in for s in list { try db.upsertSubmission(s) } }
            for i in unlisted {
                if let s = list.first(where: { $0.id == i.submissionId }) {
                    try settle(i, s)
                } else {
                    try work.update(i.id, state: .unknown, error: "The server no longer lists this send")
                }
            }
        }
        emit(.sendsChanged)
        emit(.draftsChanged)
    }

    private func settle(_ i: SendIntent, _ s: SubmissionDTO) throws {
        switch s.sendState {
        case "accepted":
            try resolveSendDone(i.id, restore: false)
            try work.finish(i.draftId, reason: "sent", sentRevision: i.sentRevision)
        case "failed":
            try resolveSendDone(i.id, restore: true)
            try work.update(i.id, state: .failed, error: s.sendError ?? "The server could not send it")
        case "canceled":
            try resolveSendDone(i.id, restore: true)
            try work.update(i.id, state: .failed, error: s.sendError ?? "Canceled")
        case "unknown":
            try work.update(i.id, state: .unknown, error: s.sendError ?? "The server can't tell whether it was sent")
        case "held":
            // The server holds it after a restore and never releases it on its own: the user decides, and both
            // choices settle this submission first (`resend`, `dismiss`).
            try work.update(i.id, state: .held, error: s.sendError ?? Self.serverHeld)
        default:
            break // queued or sending: not yet.
        }
    }

    static let serverHeld = "The server is holding this send after a restore. Send Now cancels the held send and sends it again; Keep as Draft cancels it."

    /// Settles a held send's submission on the server before the user's choice is carried out: true when nothing of it
    /// can go out any more (none on record, canceled here or elsewhere, failed). The server is asked, not the cache:
    /// another device may have released or canceled it since the last sync. One it has moved on (queued, sending,
    /// accepted) is followed like any submitted send and false is returned, as for one it no longer lists (unknown), or
    /// one whose submissions kept changing under the conditioned cancel (still held): nothing more is done.
    private func releaseHeld(_ i: SendIntent) async throws -> Bool {
        guard i.state == .held, let sub = i.submissionId else { return true }
        let acct: JSONValue = .string(try await client.accountId())
        defer { emit(.sendsChanged); emit(.draftsChanged) }
        for _ in 1...3 {
            var b = RequestBuilder()
            let g = b.add("EmailSubmission/get", ["accountId": acct, "ids": [.string(sub)]])
            let got = try await client.call(b).result(g, as: GetDTO<SubmissionDTO>.self)
            guard let s = got.list.first(where: { $0.id == sub }) else {
                try work.update(i.id, state: .unknown, error: "The server no longer lists this send")
                return false
            }
            try mail.write { db in try db.upsertSubmission(s) }
            switch s.sendState {
            case "held":
                break
            case "canceled", "failed":
                return true
            default:
                // Released elsewhere, or already decided: followed to the server's verdict.
                try work.update(i.id, state: .submitted)
                try settle(i, s)
                requestSync()
                return false
            }
            // Canceled only while it is still the hold that was read (RFC 8620 section 5.3).
            var c = RequestBuilder()
            let set = c.add("EmailSubmission/set", ["accountId": acct, "ifInState": .string(got.state),
                                                     "update": [sub: ["undoStatus": "canceled"]]])
            let result: SetDTO
            do {
                result = try await client.call(c).result(set, as: SetDTO.self)
            } catch JMAPError.method(type: "stateMismatch", _) {
                continue
            }
            if result.updated?.keys.contains(sub) == true { return true }
            switch result.notUpdated?[sub]?.type {
            case "cannotUnsend":
                try work.update(i.id, state: .submitted)
                requestSync()
            case "notFound":
                try work.update(i.id, state: .unknown, error: "The server no longer lists this send")
            case let type:
                // Refused (`rateLimit`, `forbidden`), or not answered for: the server still holds it, and another device
                // may still release it. It stays held with its submission, and nothing new goes out until a cancel is
                // confirmed or the server fails it.
                try work.update(i.id, state: .held, error: "The server didn't cancel the held send (\(type ?? "no answer")). Try again.")
            }
            return false
        }
        return false
    }

    /// The user chose to send again after a failed, unknown or held send. This is a new submission. A send the server
    /// holds is canceled there first, so it can't also go out later.
    @discardableResult
    public func resend(intentId: String) async throws -> SendIntent {
        guard mailboxAccess().canSend else { throw SendError.permissionDenied }
        guard let old = try work.intents().first(where: { $0.id == intentId }) else { throw SendError.noDraft }
        // The old intent leaves only when the new one is recorded: a resend that fails before the request (offline
        // while saving the draft, no identity) leaves the unknown send on screen, not a silent draft.
        guard old.state != .sending, old.state != .submitted, old.state != .queued else { throw SendError.alreadySending }
        return try await tracked {
            guard try await self.releaseHeld(old) else {
                return try self.work.intents().first { $0.id == intentId } ?? old
            }
            return try await self.send(draftId: old.draftId, replacing: intentId)
        }
    }

    /// The user chose Keep as Draft on a failed, unknown or held send. A failed send's draft stays as it is. The Email
    /// of an unknown or held send may be the delivered message, so its draft goes on as a new draft with no server
    /// copy (returned): editing or discarding it never touches that Email. A send the server holds is canceled there
    /// first; one it has moved on is followed instead, and nothing is kept (nil).
    @discardableResult
    public func dismiss(intentId: String) async throws -> Draft? {
        if let i = try work.intents().first(where: { $0.id == intentId }) {
            guard try await releaseHeld(i) else { return nil }
            if i.state == .failed || i.state == .held || i.state == .unknown {
                try resolveSendDone(intentId, restore: true)
            }
        }
        let kept = try work.keepAsDraft(intentId)
        emit(.sendsChanged)
        emit(.draftsChanged)
        return kept
    }

    /// Maximum `HOLDFOR` delayed-send window advertised by the server's submission capability, in seconds.
    public func maxDelayedSend() async -> Int {
        (try? await client.sessionIfNeeded().maxDelayedSend) ?? 0
    }
}


extension JMAPError {
    /// The server could not be reached, or asked to be left alone for now: a request may be tried again later.
    var isUnreachable: Bool {
        switch self {
        case .transport, .noConnection, .busy: true
        default: false
        }
    }

    var isNoConnection: Bool { if case .noConnection = self { return true }; return false }
    var isBusy: Bool { if case .busy = self { return true }; return false }

    /// A waiting send stays waiting: out of reach, or signed out.
    var keepsWaiting: Bool {
        if case .unauthorized = self { return true }
        return isUnreachable
    }
}
