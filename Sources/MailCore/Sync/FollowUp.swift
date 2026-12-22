import Foundation
import GRDB

/// After a send: stop tracking its opens (cf-mail-server `docs/extensions/tracking.md`, `track: false`), or be reminded
/// when nobody answers (`docs/extensions/snooze.md`, a reminder Snooze). Snooze (`snooze`) and its undo (`unsnooze`)
/// use the same Snooze objects. Each is an outbox command, sent before the Email patches.
struct FollowUpCommand: Codable, Hashable {
    /// `untrack`: the submission to stop.
    var submissionId: String?
    /// `remind`, `snooze`, `unsnooze`: the thread and when it comes back.
    var threadId: String?
    var until: Date?
    /// `snooze`: the messages taken out of the Inbox here, put back if the server refuses.
    var emailIds: [String]?
}

/// The outbox kinds `flushFollowUps` sends.
private let followUpKinds = "('untrack', 'remind', 'snooze', 'unsnooze')"

extension AccountContext {
    /// Stops recording opens of a tracked send. Shown as stopped at once; the server is told at the next flush.
    public func stopTracking(submissionId: String) async throws {
        try mail.write { db in
            try db.execute(sql: "UPDATE tracked_send SET stopped = 1 WHERE submission_id = ?", arguments: [submissionId])
            if !isSample { try db.addFollowUp("untrack", FollowUpCommand(submissionId: submissionId)) }
        }
        emit(.opensChanged)
        requestSync()
    }

    /// Puts the thread's newest message back in the Inbox at `until` unless a reply comes first. The server makes it a
    /// reminder when nothing of the thread is in the Inbox, and moves nothing then.
    public func remindIfNoReply(threadId: String, until: Date) async throws {
        guard !isSample else { throw SendError.permissionDenied }
        try mail.write { db in
            try db.addFollowUp("remind", FollowUpCommand(threadId: threadId, until: until))
            try db.upsertLocalSnooze(threadId: threadId, until: until, remindOnly: true)
        }
        emit(.threadsChanged([threadId]))
        requestSync()
    }

    /// Snoozed threads and follow-up reminders from the local cache, earliest `until` first.
    public nonisolated func snoozedThreads(includeReminders: Bool = true) throws -> [SnoozedThread] {
        try mail.read { try $0.snoozedThreads(includeReminders: includeReminders) }
    }

    /// Number of snoozed threads (and optionally follow-up reminders) in the local cache.
    public nonisolated func snoozeCount(includeReminders: Bool = true) throws -> Int {
        try mail.read { try $0.snoozeCount(includeReminders: includeReminders) }
    }

    /// Ends the snooze or reminder on the given threads, returning snoozed threads to the Inbox at once.
    public func unsnooze(threadIds: [String]) async throws {
        guard !isSample, !threadIds.isEmpty else { return }
        let unique = Array(Set(threadIds))
        let changed = try mail.write { db -> Set<String> in
            let inbox = try db.mailboxId(role: "inbox")
            let snoozedBox = try db.mailboxId(role: "snoozed")
            var affected = Set<String>()
            for t in unique {
                let existing = try db.snooze(forThread: t)
                try db.deleteSnooze(threadId: t)
                try db.addFollowUp("unsnooze", FollowUpCommand(threadId: t))
                affected.insert(t)
                guard existing?.remindOnly != true, let inbox else { continue }
                let toReturn: [String]
                if let snoozedBox {
                    let inSnoozed = try db.emailIds(inThread: t, mailbox: snoozedBox)
                    toReturn = inSnoozed.isEmpty
                        ? try String.fetchAll(db, sql: "SELECT id FROM email WHERE thread_id = ? AND draft = 0 ORDER BY received_at DESC LIMIT 1", arguments: [t])
                        : inSnoozed
                } else {
                    toReturn = try String.fetchAll(db, sql: "SELECT id FROM email WHERE thread_id = ? AND draft = 0 ORDER BY received_at DESC LIMIT 1", arguments: [t])
                }
                for id in toReturn {
                    var patch: [String: JSONValue] = ["mailboxIds/\(inbox)": .bool(true)]
                    if let snoozedBox { patch["mailboxIds/\(snoozedBox)"] = .null }
                    if let th = try db.applyPatch(id, patch) { affected.insert(th) }
                }
            }
            try db.rebuildThreads(affected)
            return affected
        }
        if !changed.isEmpty { emit(.threadsChanged(changed)) }
        requestSync()
    }

    /// Snooze (`H`): the threads leave the Inbox now and the server returns them at `until`, or when a reply arrives.
    /// Take one snapshot so a reply arriving while the picker is open isn't silently snoozed.
    public nonisolated func snoozeTargets(_ threadIds: [String]) -> [String: Set<String>] {
        (try? mail.read { db -> [String: Set<String>] in
            guard let inbox = try db.mailboxId(role: "inbox") else { return [:] }
            return try db.snoozeTargets(threadIds, inbox: inbox)
        }) ?? [:]
    }

    public nonisolated func snoozable(threadIds: [String]) -> [String] {
        let targets = snoozeTargets(threadIds)
        return threadIds.filter { targets[$0] != nil }
    }

    /// The Inbox change is shown at once. The server makes the same move when the command reaches it.
    @discardableResult
    public func snooze(threadIds: [String], until: Date, matching expected: [String: Set<String>]? = nil) throws -> UndoRecord? {
        guard !isSample else { return nil }
        var applied: Patches = [:]
        var rows: [Int64] = []
        var snoozed: [String] = []
        let threads = try mail.write { db -> Set<String> in
            guard let inbox = try db.mailboxId(role: "inbox") else { throw TriageError.noMailbox("inbox") }
            let targets = try db.snoozeTargets(threadIds, inbox: inbox)
            if let expected, targets != expected { return [] }
            var threads = Set<String>()
            for t in threadIds {
                guard let messages = targets[t] else { continue }
                let ids = Array(messages)
                snoozed.append(t)
                for id in ids {
                    let patch: [String: JSONValue] = ["mailboxIds/\(inbox)": .null]
                    applied[id] = patch
                    if let th = try db.applyPatch(id, patch) { threads.insert(th) }
                }
                try db.addFollowUp("snooze", FollowUpCommand(threadId: t, until: until, emailIds: ids))
                try db.upsertLocalSnooze(threadId: t, until: until, remindOnly: false)
                rows.append(db.lastInsertedRowID)
            }
            try db.rebuildThreads(threads)
            return threads
        }
        guard !rows.isEmpty else { return nil }
        if !threads.isEmpty { emit(.threadsChanged(threads)) }
        requestSync()
        return UndoRecord(label: "Snoozed", threadIds: snoozed, leavesList: true, patches: applied, snoozeRows: rows)
    }

    /// Takes a snooze back: an unsent one leaves the outbox, a sent one is ended on the server, and the messages are
    /// back in the Inbox at once.
    func undoSnooze(_ record: UndoRecord) throws {
        let flushing = outboxFlushingThrough.max()
        let threads = try mail.write { db -> Set<String> in
            for (row, thread) in zip(record.snoozeRows, record.threadIds) {
                try db.deleteSnooze(threadId: thread)
                let unsent = flushing.map { row > $0 } ?? true
                if unsent, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM outbox WHERE id = ?", arguments: [row]) == 1 {
                    try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [row])
                } else {
                    try db.addFollowUp("unsnooze", FollowUpCommand(threadId: thread))
                }
            }
            var threads = Set<String>()
            for (id, patch) in record.patches {
                let back = patch.mapValues { _ in JSONValue.bool(true) }
                if let th = try db.applyPatch(id, back) { threads.insert(th) }
            }
            try db.rebuildThreads(threads)
            return threads
        }
        if !threads.isEmpty { emit(.threadsChanged(threads)) }
        requestSync()
    }

    /// Notes whether the server takes reminders, so the button shows from the store.
    func recordFollowUpCapabilities() async throws {
        let has = try await client.sessionIfNeeded().mailAccountHas(Capability.snooze)
        let changed = try mail.write { db -> Bool in
            guard (try db.meta(MetaKey.remindsIfNoReply) != nil) != has else { return false }
            try db.setMeta(MetaKey.remindsIfNoReply, has ? "1" : nil)
            return true
        }
        if changed { emit(.opensChanged) }
    }

    /// Sends pending follow-ups in order. Each answered batch leaves the outbox before the next request.
    /// A command the server can't take (no capability, a method error) is dropped. If a reminder already exists for a thread
    /// (`alreadyExists`), updates its `until` time in place.
    func flushFollowUps() async throws {
        let rows = try mail.read { db in
            try Row.fetchAll(db, sql: "SELECT id, kind, payload FROM outbox WHERE kind IN \(followUpKinds) ORDER BY id").compactMap { r in
                let text: String = r["payload"]
                return (try? JSONDecoder.jmap.decode(FollowUpCommand.self, from: Data(text.utf8))).map { (id: r["id"] as Int64, kind: r["kind"] as String, command: $0) }
            }
        }
        guard let lastRow = rows.last?.id else { return }
        // These rows may be on their way out from now on: Undo sends an unsnooze rather than dropping them.
        outboxFlushingThrough.append(lastRow)
        defer { if let i = outboxFlushingThrough.firstIndex(of: lastRow) { outboxFlushingThrough.remove(at: i) } }
        let session = try await client.sessionIfNeeded()
        let acct: JSONValue = .string(try await client.accountId())
        // One snooze per thread, so the same bound holds for updates and Undo's destroys.
        for batch in rows.chunked(max(1, session.maxObjectsInSet)) {
            try await flushFollowUpBatch(batch, session: session, acct: acct)
        }
    }

    private func flushFollowUpBatch(_ rows: [(id: Int64, kind: String, command: FollowUpCommand)],
                                    session: JMAPSession, acct: JSONValue) async throws {
        var b = RequestBuilder()
        var untrack: [String: JSONValue] = [:]
        if session.mailAccountHas(Capability.tracking) {
            for r in rows where r.kind == "untrack" {
                guard let id = r.command.submissionId else { continue }
                untrack[id] = ["track": false]
            }
        }
        var create: [String: JSONValue] = [:]
        var remindByKey: [String: (threadId: String, until: Date)] = [:]
        /// Snoozes by creation key: the messages to put back in the Inbox if the server refuses.
        var snoozeByKey: [String: [String]] = [:]
        var unsnooze: [String] = []
        let snoozes = session.mailAccountHas(Capability.snooze)
        if snoozes {
            for r in rows where r.kind == "remind" || r.kind == "snooze" {
                guard let thread = r.command.threadId, let until = r.command.until else { continue }
                let key = "r\(r.id)"
                create[key] = [
                    "threadId": .string(thread),
                    "until": .string(JMAPDate.format(until)),
                    "returnOnReply": true,
                    "followUp": .bool(r.kind == "remind"),
                ]
                remindByKey[key] = (thread, until)
                if r.kind == "snooze" { snoozeByKey[key] = r.command.emailIds ?? [] }
            }
            unsnooze = rows.compactMap { $0.kind == "unsnooze" ? $0.command.threadId : nil }
        } else {
            // Nothing can hold it: the snoozed messages go back to the Inbox.
            for r in rows where r.kind == "snooze" { snoozeByKey["r\(r.id)"] = r.command.emailIds ?? [] }
        }
        var putBack: [String] = snoozes ? [] : snoozeByKey.values.flatMap { $0 }
        var createdSnoozes: [(threadId: String, snoozeId: String, until: Date, remindOnly: Bool)] = []
        var refusedThreads: [String] = snoozes ? [] : rows.compactMap { $0.kind == "snooze" || $0.kind == "remind" ? $0.command.threadId : nil }
        let u = untrack.isEmpty ? nil : b.add("EmailSubmission/set", ["accountId": acct, "update": .object(untrack)])
        let c = create.isEmpty ? nil : b.add("Snooze/set", ["accountId": acct, "create": .object(create)])
        // Without the capability nothing can stop it: the send shows as tracked again.
        var refused = session.mailAccountHas(Capability.tracking) ? [] : rows.compactMap { $0.kind == "untrack" ? $0.command.submissionId : nil }
        var toUpdate: [(threadId: String, until: Date)] = []
        if u != nil || c != nil {
            let response = try await client.call(b)
            if let u {
                do {
                    let set = try response.result(u, as: SetDTO.self)
                    // A retired submission (`notFound`) has nothing left to stop; any other refusal means it still tracks.
                    refused = (set.notUpdated ?? [:]).filter { $0.value.type != "notFound" }.map(\.key)
                } catch let e as JMAPError where e.isTransientMethod {
                    throw e
                } catch let e as JMAPError where e.isMethod {
                    refused = Array(untrack.keys)
                }
            }
            if let c {
                do {
                    let set = try response.result(c, as: SetDTO.self)
                    for (key, obj) in set.created ?? [:] {
                        if let item = remindByKey[key], let snoozeId = obj["id"]?.string {
                            let isReminder = obj["reminder"]?.bool ?? (snoozeByKey[key] == nil)
                            createdSnoozes.append((item.threadId, snoozeId, item.until, isReminder))
                        }
                    }
                    for (key, err) in set.notCreated ?? [:] {
                        if err.type == "alreadyExists" {
                            if let item = remindByKey[key] { toUpdate.append(item) }
                        } else {
                            if let item = remindByKey[key] { refusedThreads.append(item.threadId) }
                            if let ids = snoozeByKey[key] { putBack += ids }
                        }
                    }
                } catch let e as JMAPError where e.isTransientMethod {
                    throw e
                } catch let e as JMAPError where e.isMethod {
                    putBack += snoozeByKey.values.flatMap { $0 }
                    refusedThreads += remindByKey.values.map(\.threadId)
                }
            }
        }
        if !toUpdate.isEmpty {
            // Replace an existing snooze's time with the newly requested follow-up time.
            var qb = RequestBuilder()
            let queries = toUpdate.map { item in
                (item, qb.add("Snooze/query", ["accountId": acct, "filter": ["threadId": .string(item.threadId)]]))
            }
            do {
                let qr = try await client.call(qb)
                var updates: [String: JSONValue] = [:]
                for (item, cid) in queries {
                    if let ids = try? qr.result(cid)["ids"]?.array?.compactMap(\.string), let snoozeId = ids.first {
                        updates[snoozeId] = ["until": .string(JMAPDate.format(item.until)), "returnOnReply": true]
                    }
                }
                if !updates.isEmpty {
                    var ub = RequestBuilder()
                    let uid = ub.add("Snooze/set", ["accountId": acct, "update": .object(updates)])
                    _ = try await client.call(ub).result(uid, as: SetDTO.self)
                }
            } catch let e as JMAPError where e.isTransientMethod {
                throw e
            } catch let e as JMAPError where e.isMethod {}
        }
        if !unsnooze.isEmpty {
            // Ending a snooze returns its thread: find each thread's Snooze, then destroy it.
            var qb = RequestBuilder()
            let queries = unsnooze.map { qb.add("Snooze/query", ["accountId": acct, "filter": ["threadId": .string($0)]]) }
            do {
                let qr = try await client.call(qb)
                let ids = queries.flatMap { (try? qr.result($0)["ids"]?.array?.compactMap(\.string)) ?? [] }
                if !ids.isEmpty {
                    var db = RequestBuilder()
                    let did = db.add("Snooze/set", ["accountId": acct, "destroy": .array(ids.map { .string($0) })])
                    _ = try await client.call(db).result(did, as: SetDTO.self)
                }
            } catch let e as JMAPError where e.isTransientMethod {
                throw e
            } catch let e as JMAPError where e.isMethod {}
        }
        let last = rows.last!.id, still = refused, back = putBack, made = createdSnoozes, dropped = refusedThreads
        let returned = try mail.write { db -> Set<String> in
            for id in still { try db.execute(sql: "UPDATE tracked_send SET stopped = 0 WHERE submission_id = ?", arguments: [id]) }
            for s in made { try db.upsertLocalSnooze(threadId: s.threadId, until: s.until, remindOnly: s.remindOnly, snoozeId: s.snoozeId) }
            for t in dropped { try db.deleteSnooze(threadId: t) }
            try db.execute(sql: "DELETE FROM outbox WHERE kind IN \(followUpKinds) AND id <= ?", arguments: [last])
            guard !back.isEmpty, let inbox = try db.mailboxId(role: "inbox") else { return Set(dropped) }
            var threads = Set(dropped)
            for id in back { if let t = try db.applyPatch(id, ["mailboxIds/\(inbox)": .bool(true)]) { threads.insert(t) } }
            try db.rebuildThreads(threads)
            return threads
        }
        if !still.isEmpty { emit(.opensChanged) }
        if !returned.isEmpty { emit(.threadsChanged(returned)) }
    }
}

extension MetaKey {
    /// Present while the server advertises snooze: Remind Me If No Reply shows.
    static let remindsIfNoReply = "server.snooze"
}

extension Database {
    fileprivate func snoozeTargets(_ threadIds: [String], inbox: String) throws -> [String: Set<String>] {
        var targets: [String: Set<String>] = [:]
        for id in threadIds {
            let messages = try emailIds(inThread: id, mailbox: inbox)
            if !messages.isEmpty { targets[id] = Set(messages) }
        }
        return targets
    }

    /// The server takes "remind me if no reply".
    public func remindsIfNoReply() throws -> Bool { try meta(MetaKey.remindsIfNoReply) != nil }

    func addFollowUp(_ kind: String, _ command: FollowUpCommand) throws {
        try execute(sql: "INSERT INTO outbox (kind, payload, created_at) VALUES (?, ?, ?)",
                    arguments: [kind, String(decoding: try JSONEncoder.jmap.encode(command), as: UTF8.self), Date().timeIntervalSince1970])
    }
}
