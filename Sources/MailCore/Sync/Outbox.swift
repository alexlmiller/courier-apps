import Foundation
import GRDB

/// A triage command: per-email JMAP patches (RFC 8620 section 5.3), e.g. `keywords/$seen: true` or
/// `mailboxIds/<inbox>: null`. Patches are idempotent, so an unknown outcome is simply sent again.
typealias Patches = [String: [String: JSONValue]]

/// A reader may change their own flags and move between Inbox and Archive. Every other
/// organizer action still requires mailbox-wide write access. Older shares don't isolate flags.
private struct SharedActions {
    let access: MailboxAccess
    let inbox, archive: String?

    init(_ db: Database, _ access: MailboxAccess) throws {
        self.access = access
        inbox = try db.mailboxId(role: "inbox").map { "mailboxIds/" + $0 }
        archive = try db.mailboxId(role: "archive").map { "mailboxIds/" + $0 }
    }

    enum Action { case denied, allowed, dismiss }

    func check(_ own: [String: JSONValue]) -> Action {
        let fromInbox = inbox.flatMap { own[$0] } == .null && archive.flatMap { own[$0] } == .bool(true)
        let toInbox = archive.flatMap { own[$0] } == .null && inbox.flatMap { own[$0] } == .bool(true)
        for path in own.keys {
            if path == "keywords/$seen" {
                if !access.mayMarkRead { return .denied }
            } else if path == "keywords/$flagged" ||
                ((fromInbox || toInbox) && (path == inbox || path == archive)) {
                if !access.canDismiss { return .denied }
            } else if !access.writable {
                return .denied
            }
        }
        return fromInbox ? .dismiss : .allowed
    }
}

extension Database {
    /// Applies a patch to the local copy of an Email. Returns its thread id, or nil if it is not stored.
    /// Only the parts the patch touches are read and written; statements are cached, since a bulk action
    /// runs this for every message it changes.
    @discardableResult
    func applyPatch(_ emailId: String, _ patch: [String: JSONValue]) throws -> String? {
        guard let threadId = try String.fetchOne(cachedStatement(sql: "SELECT thread_id FROM email WHERE id = ?"),
                                                 arguments: [emailId])
        else { return nil }
        var keywordOps: [(String, Bool)] = []
        for (path, value) in patch {
            let parts = path.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let on = value.bool == true
            switch parts[0] {
            case "keywords":
                keywordOps.append((parts[1], on))
            case "mailboxIds":
                if on {
                    try cachedStatement(sql: "INSERT OR IGNORE INTO email_mailbox (email_id, mailbox_id) VALUES (?, ?)")
                        .execute(arguments: [emailId, parts[1]])
                } else {
                    try cachedStatement(sql: "DELETE FROM email_mailbox WHERE email_id = ? AND mailbox_id = ?")
                        .execute(arguments: [emailId, parts[1]])
                }
            default: continue
            }
        }
        if !keywordOps.isEmpty {
            var keywords = try keywords(emailId)
            for (k, on) in keywordOps { if on { keywords.insert(k) } else { keywords.remove(k) } }
            try setKeywords(emailId, keywords)
        }
        return threadId
    }

    /// The threads' messages in the inbox now.
    public func inboxEmailIds(inThreads threadIds: [String], excludingOrders: Bool = false) throws -> Set<String> {
        guard let inbox = try mailboxId(role: "inbox") else { return [] }
        return Set(try threadIds.flatMap { try emailIds(inThread: $0, mailbox: inbox, excludingOrders: excludingOrders) })
    }

    /// What Delete in a split takes (design.md "Clearing a lane"): only unstarred single-message emails (never
    /// multi-message threads, which are left for manual review), read together so mail arriving afterwards stays.
    public func clearTargets(inList listId: String) throws -> (threads: [String], emails: Set<String>) {
        try clearTargets(threadIds: threadIds(inList: listId), excludingOrders: showsOrders(inList: listId))
    }

    /// Unstarred target threads and their messages for bulk clear. Split-wide Delete (`singleOnly: true`) takes only
    /// single-message emails; rollup Delete (`singleOnly: false`) also takes multi-message notification threads such as
    /// GitHub PR comments while leaving any thread with a starred message behind.
    public func clearTargets(threadIds: [String], singleOnly: Bool = true, excludingOrders: Bool = false) throws -> (threads: [String], emails: Set<String>) {
        var threads: [String] = [], emails: Set<String> = []
        for t in threadIds {
            let rows = try Row.fetchAll(cachedStatement(sql: "SELECT id, flagged, order_id FROM email WHERE thread_id = ?"), arguments: [t])
            guard !rows.isEmpty else { continue }
            if excludingOrders, rows.contains(where: { ($0["order_id"] as String?) != nil }) { continue }
            if singleOnly, rows.count != 1 { continue }
            if rows.contains(where: { $0["flagged"] as Bool }) { continue }
            threads.append(t)
            for r in rows { emails.insert(r["id"]) }
        }
        return (threads, emails)
    }

    func emailIds(inThread threadId: String, excludingOrders: Bool) throws -> [String] {
        try String.fetchAll(cachedStatement(sql: """
            SELECT id FROM email WHERE thread_id = ? AND (? = 0 OR order_id IS NULL)
            """), arguments: [threadId, excludingOrders])
    }

    /// A thread's messages in one mailbox. Reached through the thread index, then each message's own
    /// memberships: a join from `email_mailbox` would scan the whole mailbox once per thread.
    func emailIds(inThread threadId: String, mailbox: String, excludingOrders: Bool = false) throws -> [String] {
        try String.fetchAll(cachedStatement(sql: """
            SELECT e.id FROM email e WHERE e.thread_id = ? AND (? = 0 OR e.order_id IS NULL)
            AND EXISTS (SELECT 1 FROM email_mailbox m WHERE m.email_id = e.id AND m.mailbox_id = ?)
            """), arguments: [threadId, excludingOrders, mailbox])
    }

    func pendingPatches() throws -> [(id: Int64, patches: Patches)] {
        try Row.fetchAll(self, sql: "SELECT id, payload FROM outbox WHERE kind = 'patch' ORDER BY id").compactMap { r in
            let text: String = r["payload"]
            guard let p = try? JSONDecoder.jmap.decode(Patches.self, from: Data(text.utf8)) else { return nil }
            return (r["id"], p)
        }
    }

    /// A pending command Undo can still take back out of the outbox, with its patches and the emails whose patch an
    /// earlier flush sent without an answer (`outbox_attempt`): those may have reached the server, and the rest never
    /// left this device. Nil while a running flush has read it (`after`).
    func undoableCommand(_ id: Int64?, after flushing: Int64?) throws -> (id: Int64, patches: Patches, attempted: Set<String>)? {
        guard let id, flushing.map({ id > $0 }) ?? true,
              let text = try String.fetchOne(self, sql: "SELECT payload FROM outbox WHERE id = ? AND kind = 'patch'", arguments: [id]),
              let patches = try? JSONDecoder.jmap.decode(Patches.self, from: Data(text.utf8)) else { return nil }
        let attempted = Set(try String.fetchAll(self, sql: "SELECT email_id FROM outbox_attempt WHERE command_id = ?", arguments: [id]))
        return (id, patches, attempted)
    }

    /// Records that each command's patch for an email is going out: it may reach the server from now on. Returns the
    /// pairs not already on record, which an answer, or a request that never left this device, takes back off.
    func markAttempted(_ pairs: [(row: Int64, email: String)]) throws -> [(row: Int64, email: String)] {
        var fresh: [(row: Int64, email: String)] = []
        for p in pairs {
            try cachedStatement(sql: "INSERT OR IGNORE INTO outbox_attempt (command_id, email_id) VALUES (?, ?)").execute(arguments: [p.row, p.email])
            if changesCount > 0 { fresh.append(p) }
        }
        return fresh
    }

    func unmarkAttempted(_ pairs: [(row: Int64, email: String)]) throws {
        for p in pairs {
            try cachedStatement(sql: "DELETE FROM outbox_attempt WHERE command_id = ? AND email_id = ?").execute(arguments: [p.row, p.email])
        }
    }

    /// Every command's emails an earlier flush sent without an answer, as `row|email`.
    func attemptedPairs() throws -> Set<String> {
        Set(try Row.fetchAll(self, sql: "SELECT command_id, email_id FROM outbox_attempt").map { r in
            "\(r["command_id"] as Int64)|\(r["email_id"] as String)"
        })
    }

    /// The paths pending commands after `id` change, by email: read once for a whole Undo, since a bulk action's
    /// command can name thousands of emails.
    func laterPaths(after id: Int64) throws -> [String: Set<String>] {
        var paths: [String: Set<String>] = [:]
        for command in try pendingPatches() where command.id > id {
            for (emailId, patch) in command.patches { paths[emailId, default: []].formUnion(Expectations.split(patch).own.keys) }
        }
        return paths
    }

    /// Takes the emails' patches out of the pending commands up to `lastId`: the server has answered for them. A command
    /// left with none leaves the outbox.
    func retirePatches(_ emails: Set<String>, through lastId: Int64) throws {
        guard !emails.isEmpty else { return }
        for (id, patches) in try pendingPatches() where id <= lastId {
            let kept = patches.filter { !emails.contains($0.key) }
            if kept.count != patches.count { try rewriteCommand(id, kept) }
        }
    }

    /// Replaces a pending command's patches; one left with none leaves the outbox.
    func rewriteCommand(_ id: Int64, _ patches: Patches) throws {
        let kept = patches.filter { !Expectations.split($0.value).own.isEmpty }
        // An email whose patch leaves the command leaves its attempt record too.
        for email in try String.fetchAll(self, sql: "SELECT email_id FROM outbox_attempt WHERE command_id = ?", arguments: [id])
        where kept[email] == nil {
            try execute(sql: "DELETE FROM outbox_attempt WHERE command_id = ? AND email_id = ?", arguments: [id, email])
        }
        if kept.isEmpty {
            try execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [id])
        } else {
            try execute(sql: "UPDATE outbox SET payload = ? WHERE id = ?",
                        arguments: [String(decoding: try JSONEncoder.jmap.encode(kept), as: UTF8.self), id])
        }
    }

    /// Takes the undo paths a flush found stale out of their commands, with the expectations that gated only them.
    func dropUndoPaths(_ dropped: [(row: Int64, email: String, paths: [String])]) throws {
        for (row, items) in Dictionary(grouping: dropped, by: \.row) {
            guard let text = try String.fetchOne(self, sql: "SELECT payload FROM outbox WHERE id = ?", arguments: [row]),
                  var patches = try? JSONDecoder.jmap.decode(Patches.self, from: Data(text.utf8)) else { continue }
            for item in items {
                guard var patch = patches[item.email] else { continue }
                for path in item.paths { patch[path] = nil }
                let own = Expectations.split(patch).own
                patch = patch.filter { path, _ in
                    guard path.hasPrefix(Expectations.prefix) else { return true }
                    let gated = String(path.dropFirst(Expectations.prefix.count))
                    if gated.hasPrefix("mailboxIds/") || gated == Expectations.mention {
                        return own.keys.contains { $0.hasPrefix("mailboxIds/") }
                    }
                    return own[gated] != nil
                }
                patches[item.email] = patch
            }
            try rewriteCommand(row, patches)
        }
    }

    /// Records the obligation to fetch the server's copy of these Emails (`refetchRejected`).
    func addRefetch(_ ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try execute(sql: "INSERT INTO outbox (kind, payload, created_at) VALUES ('refetch', ?, ?)",
                    arguments: [String(decoding: try JSONEncoder.jmap.encode(ids), as: UTF8.self), Date().timeIntervalSince1970])
    }

    /// Re-applies pending commands on top of server values just written, in the same transaction.
    func reapplyOutbox(to emailIds: Set<String>) throws {
        guard !emailIds.isEmpty else { return }
        for (_, patches) in try pendingPatches() {
            for (emailId, patch) in patches where emailIds.contains(emailId) {
                try applyPatch(emailId, patch)
            }
        }
    }

    /// Applies patches locally and records them in the outbox, in the caller's transaction.
    func enqueue(_ patches: Patches) throws -> Set<String> {
        try enqueueCommand(patches).threads
    }

    /// `enqueue`, also returning the command's outbox row, which an Undo of it names (`UndoRecord.commandId`).
    func enqueueCommand(_ patches: Patches, localOnly: Bool = false) throws -> (threads: Set<String>, id: Int64) {
        var patches = patches
        let access = try mailboxAccess()
        if let access, access.shared == true {
            guard access.canDismiss || access.writable else { throw SendError.permissionDenied }
            let actions = try SharedActions(self, access)
            for (id, patch) in patches {
                switch actions.check(Expectations.split(patch).own) {
                case .denied: throw SendError.permissionDenied
                case .allowed: break
                case .dismiss:
                    // Remember the mention the reader was able to see, even when offline. A newer one
                    // must survive an old dismissal, including one retried after a lost response.
                    guard let thread = try String.fetchOne(self, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [id])
                    else { throw SendError.permissionDenied }
                    let mention = try collaborationThread(thread)?.latestMentionId
                    patches[id]?[Expectations.prefix + Expectations.mention] = mention.map(JSONValue.string) ?? .null
                }
            }
        } else if let access {
            guard access.writable, access.mayMarkRead || !patches.values.contains(where: { $0["keywords/$seen"] != nil }) else {
                throw SendError.permissionDenied
            }
        }
        var threads = Set<String>()
        var id: Int64 = 0
        try Perf.measure("enqueue_apply", n: patches.count) {
            for (emailId, patch) in patches {
                if let t = try applyPatch(emailId, patch) { threads.insert(t) }
            }
        }
        if localOnly {
            try rebuildThreads(threads)
            return (threads, id)
        }
        try Perf.measure("enqueue_record", n: patches.count) {
            let payload = String(decoding: try JSONEncoder.jmap.encode(patches), as: UTF8.self)
            try execute(
                sql: "INSERT INTO outbox (kind, payload, created_at) VALUES ('patch', ?, ?)",
                arguments: [payload, Date().timeIntervalSince1970])
            id = lastInsertedRowID
        }
        try Perf.measure("rebuild_threads", n: threads.count) { try rebuildThreads(threads) }
        return (threads, id)
    }
}

public enum TriageError: Error, Sendable {
    case noMailbox(String)
}

/// What a triage action changed, kept so `Z` can take it back (design.md "Optimistic actions").
public struct UndoRecord: Sendable, Codable {
    enum CodingKeys: CodingKey { case label, threadIds, leavesList, patches, guards, commandId, snoozeRows }
    /// Names this action, so an Undo bound to its toast takes back this one and no other.
    public let id = UUID()
    /// What the toast says, such as "Done" or "Marked read".
    public let label: String
    public let threadIds: [String]
    /// The action took the threads out of the list they were in (Done, Trash, Spam), so undoing it brings
    /// them back and selects the first again.
    public let leavesList: Bool
    /// Only the paths the action changed (`Database.changes`).
    let patches: Patches
    /// Values that must still hold for an email's mailbox changes to be undone, beyond the patch itself: a move
    /// target the message was already in isn't undone (`changes` leaves it out), but the message must still be there.
    var guards: Patches = [:]
    /// The outbox row of the action's command. While that command has never been sent, Undo takes its changes back
    /// out of the outbox instead of sending an inverse over them.
    var commandId: Int64? = nil
    /// A snooze's outbox rows, one per thread in `threadIds` order: Undo ends the snooze instead of inverting patches.
    var snoozeRows: [Int64] = []
}

extension Database {
    /// True if the stored Email still has the value `path` was set to.
    func holds(_ emailId: String, _ path: String, _ value: JSONValue) throws -> Bool {
        let parts = path.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return false }
        let on = value.bool == true
        switch parts[0] {
        case "mailboxIds":
            let member = try Bool.fetchOne(cachedStatement(sql: "SELECT EXISTS (SELECT 1 FROM email_mailbox WHERE email_id = ? AND mailbox_id = ?)"),
                                           arguments: [emailId, parts[1]]) ?? false
            return member == on
        case "keywords":
            return try keywords(emailId).contains(parts[1]) == on
        default:
            return false
        }
    }

    /// The paths of `patch` that change the stored Email, read before it is applied: what undo takes back. A path
    /// already at its value is left out, since inverting it would undo something this action didn't do.
    func changes(_ emailId: String, _ patch: [String: JSONValue]) throws -> [String: JSONValue] {
        try patch.filter { !(try holds(emailId, $0.key, $0.value)) }
    }

    /// The mailboxes of `patch` the message is already in, which `changes` leaves out: Undo checks it is still
    /// there before taking the move back, so a message moved on since isn't put back.
    func moveGuards(_ patch: [String: JSONValue], changed: [String: JSONValue]) -> [String: JSONValue]? {
        let kept = patch.filter { $0.key.hasPrefix("mailboxIds/") && $0.value.bool == true && changed[$0.key] == nil }
        return kept.isEmpty ? nil : kept
    }

    /// The keyword changes that mark a message spam (`junk`) or not. Only actual changes, since undo inverts each
    /// path: clearing a keyword that was never set would set it on undo.
    func junkKeywords(_ emailId: String, junk: Bool) throws -> [String: JSONValue] {
        let has = try keywords(emailId)
        let (set, clear) = junk ? ("$junk", "$notjunk") : ("$notjunk", "$junk")
        var patch: [String: JSONValue] = [:]
        if !has.contains(set) { patch["keywords/\(set)"] = .bool(true) }
        if has.contains(clear) { patch["keywords/\(clear)"] = .null }
        return patch
    }
}

extension AccountContext {
    /// The threads' messages in the inbox now, for `archive(threadIds:only:)`.
    public nonisolated func inboxEmailIds(threadIds: [String], excludingOrders: Bool = false) throws -> Set<String> {
        try mail.read { try $0.inboxEmailIds(inThreads: threadIds, excludingOrders: excludingOrders) }
    }

    /// Show the original messages in Done as soon as the final edit is saved. No mailbox request
    /// leaves the device until the reply has been submitted or safely queued.
    public func previewDone(draftId: String, thread: String, inbox: Set<String>) throws {
        guard !closed else { throw CancellationError() }
        try mail.write { db in
            guard let source = try db.mailboxId(role: "inbox"), let archive = try db.mailboxId(role: "archive") else { return }
            let insert = try db.cachedStatement(sql: """
                INSERT INTO pending_done (email_id, draft_id, thread_id, inbox_id, archive_id) VALUES (?, ?, ?, ?, ?)
                """)
            for id in inbox {
                try insert.execute(arguments: [id, draftId, thread, source, archive])
            }
            try db.rebuildThreads([thread])
        }
        emit(.threadsChanged([thread]))
    }

    /// Switch to the durable archive, or recompute from current mail on failure. A manual Move to
    /// Inbox during submission has already cleared the preview and wins over a late response.
    public func finishDone(draftId: String, thread: String, intent: SendIntent?) throws -> UndoRecord? {
        guard !closed else { throw CancellationError() }
        let ids = try mail.read { db in
            try String.fetchAll(db, sql: "SELECT email_id FROM pending_done WHERE draft_id = ? AND thread_id = ?",
                                arguments: [draftId, thread])
        }
        guard !ids.isEmpty else { return nil }
        let result = Result { () throws -> UndoRecord? in
            guard let intent, intent.state == .submitted || intent.state == .queued else { return nil }
            return try archive(threadIds: [thread], only: Set(ids), afterSending: [thread: intent])
        }
        try mail.write { db in
            try db.execute(sql: "DELETE FROM pending_done WHERE draft_id = ?", arguments: [draftId])
            try db.rebuildThreads([thread])
        }
        emit(.threadsChanged([thread]))
        return try result.get()
    }

    @discardableResult
    public func archiveOrder(_ order: OrderRollup) throws -> UndoRecord? {
        guard !closed, order.accountId == id, order.active else { return nil }
        return try archive(threadIds: order.inboxThreadIds.sorted(), only: nil, afterSending: [:], order: order)
    }

    /// Done: moves every inbox message of the threads to Archive (design.md "Navigation": JMAP needs
    /// every message in at least one mailbox). `only`: the messages to move, read when the action was taken, so
    /// mail that arrived since stays.
    /// Commerce list actions exclude order members even when a mixed thread is visible.
    @discardableResult
    public func archive(threadIds: [String], only: Set<String>? = nil, afterSending: [String: SendIntent] = [:],
                        excludingOrders: Bool = false) throws -> UndoRecord? {
        try archive(threadIds: threadIds, only: only, afterSending: afterSending, order: nil, excludingOrders: excludingOrders)
    }

    private func archive(threadIds: [String], only: Set<String>?, afterSending: [String: SendIntent],
                         order: OrderRollup?, excludingOrders: Bool = false) throws -> UndoRecord? {
        let states = afterSending.isEmpty ? [:] : Dictionary(uniqueKeysWithValues: try work.intents().map { ($0.id, $0) })
        var eligible = Set<String>()
        for (thread, expected) in afterSending {
            if let intent = states[expected.id] {
                if intent.state == .queued || intent.state == .submitted { eligible.insert(thread) }
            } else if try work.wasSent(expected.draftId) {
                eligible.insert(thread)
            }
        }
        let t0 = Perf.now()
        var applied: Patches = [:], guards: Patches = [:]
        var command: Int64?
        let threads = try mail.write { db -> Set<String> in
            Perf.report("archive_write_wait", since: t0)
            let only = try order.map { try db.orderTargets($0, .inbox) } ?? only
            guard let inbox = try db.mailboxId(role: "inbox") else { throw TriageError.noMailbox("inbox") }
            guard let archive = try db.mailboxId(role: "archive") else { throw TriageError.noMailbox("archive") }
            var patches: Patches = [:]
            var sentMessages: [String: [String]] = [:]
            try Perf.measure("archive_select", n: threadIds.count) {
                for t in threadIds {
                    if afterSending[t] != nil && !eligible.contains(t) { continue }
                    let intent = afterSending[t].flatMap { states[$0.id] }
                    let ids = try db.emailIds(inThread: t, mailbox: inbox, excludingOrders: excludingOrders)
                    for id in ids where only?.contains(id) ?? true {
                        let patch: [String: JSONValue] = ["mailboxIds/\(inbox)": nil, "mailboxIds/\(archive)": true]
                        if let intent { sentMessages[intent.id, default: []].append(id) }
                        patches[id] = patch
                        applied[id] = try db.changes(id, patch)
                        if let g = db.moveGuards(patch, changed: applied[id]!) { guards[id] = g }
                    }
                }
            }
            guard !patches.isEmpty else { return [] }
            let queued = try db.enqueueCommand(patches, localOnly: isSample)
            command = queued.id
            // Persist the inverse beside the archive command, partitioned by send for bulk replies.
            for (intent, ids) in sentMessages {
                let included = Set(ids)
                let ownThreads = threadIds.filter { afterSending[$0]?.id == intent }
                let undo = UndoRecord(label: isShared ? "Dismissed" : "Done", threadIds: ownThreads, leavesList: true,
                                      patches: applied.filter { included.contains($0.key) },
                                      guards: guards.filter { included.contains($0.key) }, commandId: queued.id)
                try db.setMeta("sendDone." + intent, String(decoding: try JSONEncoder().encode(undo), as: UTF8.self))
            }
            return queued.threads
        }
        Perf.report("archive_committed", since: t0)
        if !threads.isEmpty { emit(.threadsChanged(threads)) }
        requestSync()
        return applied.isEmpty ? nil : UndoRecord(label: isShared ? "Dismissed" : "Done", threadIds: threadIds,
                                                  leavesList: true, patches: applied, guards: guards, commandId: command)
    }

    @discardableResult
    public func restoreOrder(_ order: OrderRollup) throws -> UndoRecord? {
        guard !closed, order.accountId == id, order.canRestore else { return nil }
        let threads = Set(order.order.messages.filter { order.archiveEmailIds.contains($0.emailId) }.map(\.threadId))
        return try moveToInbox(threadIds: threads.sorted(), from: nil, order: order)
    }

    /// Not done (`⇧E`): moves threads from Archive back to the inbox.
    /// `from`: the Archive mailbox the list showed; a role moved to another mailbox since changes nothing.
    @discardableResult
    public func moveToInbox(threadIds: [String], from shown: String? = nil) throws -> UndoRecord? {
        try moveToInbox(threadIds: threadIds, from: shown, order: nil)
    }

    private func moveToInbox(threadIds: [String], from shown: String?, order: OrderRollup?) throws -> UndoRecord? {
        var applied: Patches = [:], guards: Patches = [:]
        var command: Int64?
        let threads = try mail.write { db -> Set<String> in
            guard let inbox = try db.mailboxId(role: "inbox"), let archive = try db.mailboxId(role: "archive") else { return [] }
            if let shown, shown != archive { return [] }
            let only = try order.map { try db.orderTargets($0, .archive) }
            var patches: Patches = [:], restored = Set<String>()
            for t in threadIds {
                // An order action never cancels a thread's provisional Done while a reply sends.
                if order == nil {
                    try db.execute(sql: "DELETE FROM pending_done WHERE thread_id = ?", arguments: [t])
                    if db.changesCount > 0 { restored.insert(t) }
                }
                let ids = try db.emailIds(inThread: t, mailbox: archive)
                for id in ids where only?.contains(id) ?? true {
                    let patch: [String: JSONValue] = ["mailboxIds/\(archive)": nil, "mailboxIds/\(inbox)": true]
                    patches[id] = patch
                    applied[id] = try db.changes(id, patch)
                    if let g = db.moveGuards(patch, changed: applied[id]!) { guards[id] = g }
                }
            }
            try db.rebuildThreads(restored)
            guard !patches.isEmpty else { return restored }
            let queued = try db.enqueueCommand(patches, localOnly: isSample)
            command = queued.id
            return queued.threads.union(restored)
        }
        guard !threads.isEmpty else { return nil }
        emit(.threadsChanged(threads))
        guard !applied.isEmpty else { return nil }
        requestSync()
        return UndoRecord(label: "Moved to Inbox", threadIds: threadIds, leavesList: true, patches: applied, guards: guards, commandId: command)
    }

    @discardableResult
    public func markOrderRead(_ order: OrderRollup) throws -> UndoRecord? {
        guard !closed, order.accountId == id, order.unread else { return nil }
        let threads = Set(order.order.messages.filter { order.unreadEmailIds.contains($0.emailId) }.map(\.threadId))
        return try setSeen(threadIds: threads.sorted(), true, only: nil, order: order)
    }

    /// Marks every message of a thread read or unread.
    @discardableResult
    public func setSeen(threadId: String, _ seen: Bool, excludingOrders: Bool = false) throws -> UndoRecord? {
        try setSeen(threadIds: [threadId], seen, excludingOrders: excludingOrders)
    }

    /// Marks every message of the threads read or unread, as one command. `only`: the messages to mark (an alert's
    /// message and those before it), so mail that arrived since stays unread.
    @discardableResult
    public func setSeen(threadIds: [String], _ seen: Bool, only: Set<String>? = nil, excludingOrders: Bool = false) throws -> UndoRecord? {
        try setSeen(threadIds: threadIds, seen, only: only, order: nil, excludingOrders: excludingOrders)
    }

    private func setSeen(threadIds: [String], _ seen: Bool, only: Set<String>?, order: OrderRollup?,
                         excludingOrders: Bool = false) throws -> UndoRecord? {
        var applied: Patches = [:]
        var command: Int64?
        let threads = try mail.write { db -> Set<String> in
            let only = try order.map { try db.orderTargets($0, .unread) } ?? only
            for t in threadIds {
                let ids = try String.fetchAll(db.cachedStatement(sql: """
                    SELECT id FROM email WHERE thread_id = ? AND seen = ? AND draft = 0 AND (? = 0 OR order_id IS NULL)
                    """), arguments: [t, !seen, excludingOrders])
                for id in ids where only?.contains(id) ?? true { applied[id] = ["keywords/$seen": seen ? JSONValue.bool(true) : .null] }
            }
            guard !applied.isEmpty else { return [] }
            let queued = try db.enqueueCommand(applied, localOnly: isSample)
            command = queued.id
            return queued.threads
        }
        guard !threads.isEmpty else { return nil }
        emit(.threadsChanged(threads))
        requestSync()
        return UndoRecord(label: seen ? "Marked read" : "Marked unread", threadIds: threadIds, leavesList: false, patches: applied, commandId: command)
    }

    /// Star (`S`): flags the thread's newest message; unstarring clears every flag in the thread.
    @discardableResult
    public func setFlagged(threadId: String, _ on: Bool, excludingOrders: Bool = false) throws -> UndoRecord? {
        try setFlagged(threadIds: [threadId], on, excludingOrders: excludingOrders)
    }

    /// Stars one message (an alert's), wherever it sits in its thread.
    @discardableResult
    public func setFlagged(emailId: String, threadId: String) throws -> UndoRecord? {
        var applied: Patches = [:]
        var command: Int64?
        let threads = try mail.write { db -> Set<String> in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM email WHERE id = ? AND thread_id = ?)",
                                    arguments: [emailId, threadId]) == true,
                  !(try db.holds(emailId, "keywords/$flagged", .bool(true))) else { return [] }
            applied[emailId] = ["keywords/$flagged": .bool(true)]
            let queued = try db.enqueueCommand(applied, localOnly: isSample)
            command = queued.id
            return queued.threads
        }
        guard !threads.isEmpty else { return nil }
        emit(.threadsChanged(threads))
        requestSync()
        return UndoRecord(label: "Starred", threadIds: [threadId], leavesList: false, patches: applied, commandId: command)
    }

    /// Stars or unstars the threads, as one command.
    @discardableResult
    public func setFlagged(threadIds: [String], _ on: Bool, excludingOrders: Bool = false) throws -> UndoRecord? {
        var applied: Patches = [:]
        var command: Int64?
        let threads = try mail.write { db -> Set<String> in
            for t in threadIds {
                let ids = on
                    ? try String.fetchAll(db.cachedStatement(sql: """
                        SELECT id FROM email WHERE thread_id = ? AND draft = 0 AND (? = 0 OR order_id IS NULL)
                        ORDER BY received_at DESC LIMIT 1
                        """), arguments: [t, excludingOrders])
                    : try String.fetchAll(db.cachedStatement(sql: """
                        SELECT id FROM email WHERE thread_id = ? AND flagged = 1 AND (? = 0 OR order_id IS NULL)
                        """), arguments: [t, excludingOrders])
                // A newest message already starred is left alone, so undo can't unstar it.
                for id in ids where on ? !(try db.holds(id, "keywords/$flagged", .bool(true))) : true {
                    applied[id] = ["keywords/$flagged": on ? JSONValue.bool(true) : .null]
                }
            }
            guard !applied.isEmpty else { return [] }
            let queued = try db.enqueueCommand(applied, localOnly: isSample)
            command = queued.id
            return queued.threads
        }
        guard !threads.isEmpty else { return nil }
        emit(.threadsChanged(threads))
        requestSync()
        return UndoRecord(label: on ? "Starred" : "Unstarred", threadIds: threadIds, leavesList: false, patches: applied, commandId: command)
    }

    /// Trash (`#`) and spam (`!`): every message of the threads leaves its mailboxes for the one with `role`.
    /// Spam also sets `$junk` and clears `$notjunk` (IANA "IMAP and JMAP Keywords"), which a server can learn from.
    /// `only`: the messages to move, read when the action was taken, so mail that arrived since stays (Delete in a split).
    @discardableResult
    public func move(threadIds: [String], toRole role: String, only: Set<String>? = nil,
                     rollup: (groups: [RollupGroup], lane: String)? = nil, excludingOrders: Bool = false) throws -> UndoRecord? {
        var applied: Patches = [:], guards: Patches = [:]
        var command: Int64?
        let threads = try mail.write { db -> Set<String> in
            guard let target = try db.mailboxId(role: role) else { throw TriageError.noMailbox(role) }
            let only = try rollup.map { try db.rollupTargets($0.groups, threads: Set(threadIds), lane: $0.lane) } ?? only
            var patches: Patches = [:]
            for t in threadIds {
                let ids = try db.emailIds(inThread: t, excludingOrders: excludingOrders)
                for id in ids where only?.contains(id) ?? true {
                    var patch: [String: JSONValue] = [:]
                    // Only mailboxes that still exist: a leftover row for a deleted label would make undo refuse the move.
                    for m in try db.liveMailboxes(id) where m != target { patch["mailboxIds/\(m)"] = .null }
                    guard !patch.isEmpty else { continue }
                    patch["mailboxIds/\(target)"] = .bool(true)
                    if role == "junk" { patch.merge(try db.junkKeywords(id, junk: true)) { _, new in new } }
                    patches[id] = patch
                    applied[id] = try db.changes(id, patch)
                        if let g = db.moveGuards(patch, changed: applied[id]!) { guards[id] = g }
                }
            }
            guard !patches.isEmpty else { return [] }
            let queued = try db.enqueueCommand(patches, localOnly: isSample)
            command = queued.id
            return queued.threads
        }
        guard !threads.isEmpty else { return nil }
        emit(.threadsChanged(threads))
        requestSync()
        let label = role == "trash" ? "Moved to Trash" : role == "junk" ? "Marked as spam" : "Moved"
        return UndoRecord(label: label, threadIds: threadIds, leavesList: true, patches: applied, guards: guards, commandId: command)
    }

    /// Not spam: the threads' messages in Junk go to the inbox, with `$notjunk` set and `$junk` cleared.
    /// `from`: the Junk mailbox the list showed; a role moved to another mailbox since changes nothing.
    @discardableResult
    public func notSpam(threadIds: [String], from shown: String? = nil) throws -> UndoRecord? {
        var applied: Patches = [:], guards: Patches = [:]
        var command: Int64?
        let threads = try mail.write { db -> Set<String> in
            guard let junk = try db.mailboxId(role: "junk") else { throw TriageError.noMailbox("junk") }
            if let shown, shown != junk { return [] }
            guard let inbox = try db.mailboxId(role: "inbox") else { throw TriageError.noMailbox("inbox") }
            var patches: Patches = [:]
            for t in threadIds {
                for id in try db.emailIds(inThread: t, mailbox: junk) {
                    var patch: [String: JSONValue] = ["mailboxIds/\(junk)": .null, "mailboxIds/\(inbox)": .bool(true)]
                    patch.merge(try db.junkKeywords(id, junk: false)) { _, new in new }
                    patches[id] = patch
                    applied[id] = try db.changes(id, patch)
                        if let g = db.moveGuards(patch, changed: applied[id]!) { guards[id] = g }
                }
            }
            guard !patches.isEmpty else { return [] }
            let queued = try db.enqueueCommand(patches, localOnly: isSample)
            command = queued.id
            return queued.threads
        }
        guard !threads.isEmpty else { return nil }
        emit(.threadsChanged(threads))
        requestSync()
        return UndoRecord(label: "Not spam", threadIds: threadIds, leavesList: true, patches: applied, guards: guards, commandId: command)
    }

    func resolveSendDone(_ intent: String, restore: Bool) throws {
        let key = "sendDone." + intent
        guard let text = try mail.read({ try $0.meta(key) }) else { return }
        if restore {
            try undo(JSONDecoder().decode(UndoRecord.self, from: Data(text.utf8)))
        }
        try mail.write { try $0.setMeta(key, nil) }
    }

    /// Takes an action back with a new command of inverse patches, each applied only where the property still
    /// has the value the action set: a change made since, here or on another device, is left alone. A move is
    /// one change: its mailbox paths are undone together or not at all, so a message moved on since is never put
    /// back in its old mailbox while it stays in the new one. An action whose command has never been sent is taken
    /// back out of the outbox instead, so nothing reaches the server: an inverse sent over it would also remove what
    /// another device set meanwhile. Commands queued after it keep theirs, and a path one of them also changes is
    /// undone the usual way.
    public func undo(_ record: UndoRecord) throws {
        if !record.snoozeRows.isEmpty { return try undoSnooze(record) }
        let flushing = outboxFlushingThrough.max()
        let threads = try mail.write { db -> Set<String> in
            var original = try db.undoableCommand(record.commandId, after: flushing)
            // Read once, not once per email.
            let laterPaths = try original.map { try db.laterPaths(after: $0.id) } ?? [:]
            var inverse: Patches = [:]
            var cancelled: Patches = [:]
            for (emailId, patch) in record.patches {
                let mailboxPaths = patch.filter { $0.key.hasPrefix("mailboxIds/") }
                    .merging(record.guards[emailId] ?? [:]) { own, _ in own }
                // Every mailbox the undo expects the message in now must still exist: a leftover row for a deleted one
                // proves nothing. A mailbox it would put the message back in that was deleted since is left out, and the
                // rest of the move is still undone together.
                func box(_ path: String) -> String { String(path.dropFirst("mailboxIds/".count)) }
                let gone = Set(try mailboxPaths.keys.filter { !(try db.mailboxExists(box($0))) })
                let moveHolds = try mailboxPaths.allSatisfy { path, value in
                    if gone.contains(path) { return value.bool != true }
                    return try db.holds(emailId, path, value)
                }
                for (path, value) in patch {
                    if path.hasPrefix("mailboxIds/") { guard moveHolds, !gone.contains(path) else { continue } }
                    else { guard try db.holds(emailId, path, value) else { continue } }
                    inverse[emailId, default: [:]][path] = value.bool == true ? .null : .bool(true)
                }
                // An undo that would leave the message in no mailbox (it left the others since) keeps its mailboxes.
                if let inv = inverse[emailId], inv.contains(where: { $0.key.hasPrefix("mailboxIds/") }) {
                    var after = try db.liveMailboxes(emailId)
                    for (path, value) in inv where path.hasPrefix("mailboxIds/") {
                        let m = String(path.dropFirst("mailboxIds/".count))
                        if value.bool == true { after.insert(m) } else { after.remove(m) }
                    }
                    if after.isEmpty {
                        inverse[emailId] = inv.filter { !$0.key.hasPrefix("mailboxIds/") }
                        if inverse[emailId]?.isEmpty == true { inverse[emailId] = nil }
                    }
                }
                // The command was never sent: what this undo takes back leaves it, unless a later command changes the
                // same path (it then stays, and the inverse goes out over both as usual).
                // Only a patch that never left this device: one an earlier flush sent unanswered may have landed.
                if let inv = inverse[emailId], let command = original, !command.attempted.contains(emailId),
                   var sent = command.patches[emailId] {
                    let later = laterPaths[emailId] ?? []
                    var take: [String: JSONValue] = [:]
                    let boxes = inv.filter { $0.key.hasPrefix("mailboxIds/") }
                    let commandBoxes = Set(sent.keys.filter { $0.hasPrefix("mailboxIds/") })
                    if !boxes.isEmpty, later.isDisjoint(with: commandBoxes.union(boxes.keys)) {
                        for p in commandBoxes { sent[p] = nil }
                        take.merge(boxes) { _, new in new }
                    }
                    for (p, v) in inv where p.hasPrefix("keywords/") && !later.contains(p) {
                        sent[p] = nil
                        take[p] = v
                    }
                    if !take.isEmpty {
                        original?.patches[emailId] = sent.isEmpty ? nil : sent
                        cancelled[emailId] = take
                        let rest = inv.filter { take[$0.key] == nil }
                        inverse[emailId] = rest.isEmpty ? nil : rest
                    }
                }
                // What was checked here is checked again against the server before the undo goes out
                // (`Database.expectations`): another device may have changed the message since this one last synced.
                if let inv = inverse[emailId] {
                    var expected: [String: JSONValue] = [:]
                    if inv.keys.contains(where: { $0.hasPrefix("mailboxIds/") }) {
                        for (path, value) in mailboxPaths where !gone.contains(path) { expected[Expectations.prefix + path] = value }
                    }
                    for (path, value) in patch where path.hasPrefix("keywords/") && inv[path] != nil {
                        expected[Expectations.prefix + path] = value
                    }
                    inverse[emailId] = inv.merging(expected) { own, _ in own }
                }
            }
            var threads = Set<String>()
            if let command = original, !cancelled.isEmpty {
                try db.rewriteCommand(command.id, command.patches)
                for (emailId, take) in cancelled {
                    if let t = try db.applyPatch(emailId, take) { threads.insert(t) }
                }
                try db.rebuildThreads(threads)
                // The local copy may hold another device's change under the command's: the server's copy replaces it.
                try db.addRefetch(Array(cancelled.keys).sorted())
            }
            guard !inverse.isEmpty else { return threads }
            return threads.union(try db.enqueueCommand(inverse, localOnly: isSample).threads)
        }
        guard !threads.isEmpty else { return }
        emit(.threadsChanged(threads))
        requestSync()
    }

    /// Sends every pending command as one coalesced `Email/set` per batch of `maxObjectsInSet`. Commands that fail are
    /// resolved, not retried forever: `notFound` is dropped, any other rejection refetches the server's object. Until
    /// that refetch succeeds, a `refetch` row in the outbox keeps the obligation, so a lost refetch can never leave the
    /// local copy wrong for good. Each answered batch leaves the outbox at once, so a later batch that fails resends
    /// only what was not answered: a change made elsewhere since is never overwritten by a replay.
    ///
    /// Undo paths that carry expectations are checked against the server's copy first (`dropStaleUndos`), and their
    /// emails go in batches of their own conditioned on the state that check read (`ifInState`): a change another
    /// device makes in between refuses the batch, which is checked again. One that keeps moving waits for the next
    /// flush.
    func flushOutbox() async throws {
        let access = mailboxAccess()
        guard access.writable || isShared else { return }
        try await refetchRejected()
        if access.writable { try await flushFollowUps() }
        let (pending, sentBefore) = try mail.read { db in (try db.pendingPatches(), try db.attemptedPairs()) }
        guard let lastId = pending.last?.id else { return }
        // Commands read here may be on their way out from now on: Undo no longer takes them back out of the outbox.
        outboxFlushingThrough.append(lastId)
        defer { if let i = outboxFlushingThrough.firstIndex(of: lastId) { outboxFlushingThrough.remove(at: i) } }
        var merged: Patches = [:]
        // Each email's commands in order, kept apart from the merge when any carries an undo's expectations.
        var queued: [String: [QueuedCommand]] = [:]
        for (row, patches) in pending {
            for (emailId, patch) in patches {
                let (own, expects) = Expectations.split(patch)
                queued[emailId, default: []].append(QueuedCommand(row: row, own: own, expects: expects,
                                                                          mayHaveLanded: sentBefore.contains("\(row)|\(emailId)")))
                merged[emailId, default: [:]].merge(own) { _, new in new }
            }
        }
        // Rights and capabilities may have changed since queuing. Reconcile rejected local edits
        // without ever replaying a personal operation against a server with shared read state.
        if isShared {
            let actions = try mail.read { try SharedActions($0, access) }
            let rejected = queued.compactMap { id, commands in
                commands.contains { command in
                    switch actions.check(command.own) {
                    case .denied: true
                    case .allowed: false
                    case .dismiss: command.expects[Expectations.mention] == nil
                    }
                } ? id : nil
            }
            if !rejected.isEmpty {
                try mail.write { db in
                    try db.retirePatches(Set(rejected), through: lastId)
                    try db.addRefetch(rejected)
                }
                for id in rejected { merged[id] = nil; queued[id] = nil }
            }
        }
        var f = FlushRun(lastId: lastId, accountId: .string(try await client.accountId()), merged: merged,
                         guarded: queued.filter { $0.value.contains { !$0.expects.isEmpty } },
                         rows: queued.mapValues { Set($0.map(\.row)) })
        let session = try await client.sessionIfNeeded()
        let limit = max(1, session.maxObjectsInSet)
        // Room for the patches in a request, past the envelope (RFC 8620 section 2, `maxSizeRequest`).
        let room = max(1, session.maxSizeRequest - 4096)
        func batches(_ ids: [String]) -> [[String]] {
            Self.batches(ids, of: f.merged, limit: limit, bytes: room)
        }
        var state = try await checkUndos(&f, Set(f.guarded.keys), first: true)

        // Guarded emails first, each batch conditioned on the state the check read, or the state the batch before it
        // left. A mismatch checks the rest again, at most three times in all.
        var left = f.guarded.keys.sorted().filter { f.merged[$0]?.isEmpty == false }
        var mismatches = 0
        while !left.isEmpty {
            let chunk = batches(left)[0]
            let (sent, newState) = try await sendBatch(&f, chunk, ifInState: state)
            if sent {
                left.removeFirst(chunk.count)
                state = newState
                continue
            }
            mismatches += 1
            if mismatches == 3 { break }
            state = try await checkUndos(&f, Set(left), first: false)
            left = left.filter { f.merged[$0]?.isEmpty == false }
        }
        let waiting = Set(left)
        for chunk in batches(f.merged.keys.filter({ f.guarded[$0] == nil && f.merged[$0]?.isEmpty == false }).sorted()) {
            _ = try await sendBatch(&f, chunk, ifInState: nil)
        }
        // What is left with nothing to send (undo paths dropped as stale) leaves too; guarded emails still moving stay.
        let settled = Set(f.merged.keys).subtracting(waiting)
        try mail.write { db in try db.retirePatches(settled, through: lastId) }
        try await refetchRejected()
    }

    /// One `flushOutbox` run.
    struct FlushRun {
        let lastId: Int64
        let accountId: JSONValue
        /// Each email's commands coalesced: what goes out.
        var merged: Patches
        /// The commands of each email with an undo's expectations.
        var guarded: [String: [QueuedCommand]]
        /// The commands that carry a patch for each email.
        var rows: [String: Set<Int64>]
    }

    /// Checks the guarded emails' undos against the server. Before anything is sent, the undo paths dropped leave their
    /// commands, with the obligation to fetch the server's copy, so a retry after a lost answer can't find them holding
    /// on what this update did. Returns the Email state the check read.
    private func checkUndos(_ f: inout FlushRun, _ ids: Set<String>, first _: Bool) async throws -> String? {
        let (stale, dropped, state) = try await dropStaleUndos(&f.merged, queued: f.guarded.filter { ids.contains($0.key) })
        for d in dropped {
            guard var commands = f.guarded[d.email], let i = commands.firstIndex(where: { $0.row == d.row }) else { continue }
            for path in d.paths { commands[i].own[path] = nil }
            f.guarded[d.email] = commands
        }
        try mail.write { db in
            try db.dropUndoPaths(dropped)
            try db.addRefetch(stale)
        }
        return state
    }

    /// Splits `ids` into batches of at most `limit` patches whose encoded size stays within `bytes`. A patch bigger
    /// than that on its own goes alone, so a server refusing it as too large refuses only it.
    static func batches(_ ids: [String], of merged: Patches, limit: Int, bytes: Int) -> [[String]] {
        var out: [[String]] = [], current: [String] = [], size = 0
        for id in ids {
            let cost = ((try? JSONEncoder.jmap.encode(merged[id] ?? [:]))?.count ?? 0) + id.utf8.count + 8
            if !current.isEmpty, current.count == limit || size + cost > bytes {
                out.append(current)
                current = []
                size = 0
            }
            current.append(id)
            size += cost
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// What one `Email/set` of outbox patches answered.
    struct SetAnswer {
        var updated: [String: JSONValue?] = [:]
        /// Refused for now (`rateLimit`, say): kept for a retry after the account's backoff.
        var retry: [String] = []
        /// Refused as `invalidProperties`: kept while a repair (`withoutDeletedMailboxes`) is worked out.
        var invalid: [String] = []
        var rejected: [String] = []
        var newState: String?
    }

    enum SetOutcome {
        /// `ifInState` no longer matched: nothing was changed.
        case mismatch
        /// The request was too large for the server (`maxSizeRequest`): nothing was changed.
        case tooLarge
        case answered(SetAnswer)
    }

    /// Sends one batch, and settles what the server answered before anything else goes out: the answered patches leave
    /// the outbox, a rejected change is taken back locally with newer commands laid over it and its server copy fetched,
    /// and keywords the server changed beyond the patch (cf-mail-server `docs/extensions/spam.md`) are written whole,
    /// in one transaction. Only then is a patch refused for a deleted mailbox sent again without it: until its answer
    /// is in, that patch stays queued, so a lost answer to the repair leaves nothing acknowledged unrecorded. `sent` is
    /// false when `ifInState` no longer matched. A batch the server finds too large goes again in halves.
    private func sendBatch(_ f: inout FlushRun, _ chunk: [String], ifInState: String?) async throws -> (sent: Bool, newState: String?) {
        let update = Dictionary(uniqueKeysWithValues: chunk.map { ($0, f.merged[$0] ?? [:]) })
        let answer: SetAnswer
        switch try await sendSet(f, update, ifInState: ifInState) {
        case .mismatch:
            return (false, nil)
        case .tooLarge where chunk.count > 1:
            let half = chunk.count / 2
            let first = try await sendBatch(&f, Array(chunk[..<half]), ifInState: ifInState)
            guard first.sent else { return first }
            return try await sendBatch(&f, Array(chunk[half...]), ifInState: ifInState == nil ? nil : first.newState)
        case .tooLarge:
            answer = SetAnswer(rejected: chunk)
        case .answered(let a):
            answer = a
        }
        try settle(&f, answer, of: chunk, trimmed: [])
        var newState = answer.newState
        var retry = !answer.retry.isEmpty
        if !answer.invalid.isEmpty {
            let repair = try await withoutDeletedMailboxes(f, answer.invalid)
            if !repair.refused.isEmpty { try settle(&f, SetAnswer(rejected: repair.refused), of: repair.refused, trimmed: []) }
            if !repair.update.isEmpty {
                let ids = Array(repair.update.keys)
                switch try await sendSet(f, repair.update, ifInState: ifInState == nil ? nil : newState) {
                case .mismatch:
                    // New mail moved the state: the repair's guard is checked again, as for any mismatch.
                    return (false, nil)
                case .tooLarge:
                    try settle(&f, SetAnswer(rejected: ids), of: ids, trimmed: [])
                case .answered(var a):
                    a.rejected += a.invalid
                    a.invalid = []
                    try settle(&f, a, of: ids, trimmed: Array(a.updated.keys))
                    newState = a.newState ?? newState
                    retry = retry || !a.retry.isEmpty
                }
            }
        }
        // The rest of the flush waits for the backoff too, which keeps the order of commands.
        if retry { throw JMAPError.busy(retryAfter: nil) }
        return (true, newState)
    }

    /// Sends one `Email/set` of `update`. Each command's patch in it is on record as attempted (`outbox_attempt`) while
    /// it is out, and stays so only when it may have reached the server without an answer, or (`serverPartialFail`) may
    /// have been applied in part: Undo takes a patch never sent back out of the outbox, so one of a later batch that never
    /// left this device is still canceled locally.
    private func sendSet(_ f: FlushRun, _ update: Patches, ifInState: String?) async throws -> SetOutcome {
        let emails = update.keys.sorted()
        if ifInState == nil, isShared, emails.contains(where: { id in
            f.guarded[id]?.contains { $0.expects[Expectations.mention] != nil } == true
        }) {
            // A prior split batch omitted its newState. Recheck rather than sending an unguarded dismissal.
            return .mismatch
        }
        let pairs = emails.flatMap { e in (f.rows[e] ?? []).sorted().map { (row: $0, email: e) } }
        let fresh = try mail.write { db in try db.markAttempted(pairs) }
        func unmark(_ which: Set<String>) throws {
            let off = fresh.filter { which.contains($0.email) }
            guard !off.isEmpty else { return }
            try mail.write { db in try db.unmarkAttempted(off) }
        }
        var b = RequestBuilder()
        if isShared, let member = mailboxAccess().collaborationMemberId { b.requireCollaboration(member: member) }
        var args: [String: JSONValue] = ["accountId": f.accountId, "update": .object(update.mapValues { .object($0) })]
        if let ifInState { args["ifInState"] = .string(ifInState) }
        let s = b.add("Email/set", args)
        let result: SetDTO
        do {
            result = try await client.call(b).result(s, as: SetDTO.self)
        } catch JMAPError.method(type: "stateMismatch", _) where ifInState != nil {
            // Refused whole: nothing changed on the server.
            try unmark(Set(emails))
            return .mismatch
        } catch let e as JMAPError where e.isTooLarge {
            try unmark(Set(emails))
            return .tooLarge
        } catch let e as JMAPError {
            // A request that never left this device sent nothing. A rejection is settled by the caller; any other
            // failure may have reached the server, and stays on record.
            if e.isNoConnection { try unmark(Set(emails)) }
            let rows = Array(Set(pairs.map(\.row))).sorted()
            try? mail.write { db in
                try db.execute(sql: "UPDATE outbox SET last_error = ? WHERE id IN (\(rows.map { _ in "?" }.joined(separator: ",")))",
                               arguments: StatementArguments([String(describing: e)]) + StatementArguments(rows))
            }
            // A method error is the server's answer to this request, and the same request would get it
            // again: treat the batch as rejected (rolled back and refetched) so it cannot block sync for
            // good. Anything else (offline, signed out), or a method error that says to try later, keeps
            // every unanswered command for a retry after the account's backoff.
            guard e.isMethod else { throw e }
            if e.isTransientMethod { throw JMAPError.busy(retryAfter: nil) }
            return .answered(SetAnswer(rejected: emails))
        }
        var a = SetAnswer(updated: result.updated ?? [:], newState: result.newState)
        var notApplied = Set<String>()
        for (id, err) in result.notUpdated ?? [:] where err.type != "notFound" {
            if Self.retryableSetErrors.contains(err.type) {
                a.retry.append(id)
                if err.type != "serverPartialFail" { notApplied.insert(id) }
            } else if err.type == "invalidProperties" {
                a.invalid.append(id)
                notApplied.insert(id)
            } else {
                a.rejected.append(id)
            }
        }
        try unmark(notApplied)
        return .answered(a)
    }

    /// Writes what one `Email/set` of `chunk` answered, in one transaction: every patch but those to retry or repair
    /// leaves the outbox (`retirePatches`, which drops their attempt records), rejected ones are rolled back and
    /// refetched, and keywords the server changed are written. What left has nothing more to send in this flush.
    private func settle(_ f: inout FlushRun, _ a: SetAnswer, of chunk: [String], trimmed: [String]) throws {
        let lastId = f.lastId, merged = f.merged
        let answered = Set(chunk).subtracting(a.retry).subtracting(a.invalid)
        let undo = a.rejected.compactMap { id in merged[id].map { (id, $0) } }
        var keywords: [String: Set<String>] = [:]
        for (id, changed) in a.updated {
            guard let k = changed?["keywords"]?.object else { continue }
            keywords[id] = Set(k.filter { $0.value.bool == true }.keys)
        }
        let refused = a.rejected, refetch = a.rejected + trimmed, serverKeywords = keywords
        let threads = try mail.write { db -> Set<String> in
            try db.retirePatches(answered, through: lastId)
            // Take the rejected change back locally at once, then lay any newer commands over it. The
            // refetch replaces this guess with the server's copy.
            var threads = Set<String>()
            for (id, patch) in undo {
                let inverse = patch.mapValues { $0.bool == true ? JSONValue.null : .bool(true) }
                if let t = try db.applyPatch(id, inverse) { threads.insert(t) }
            }
            for (id, set) in serverKeywords {
                guard let t = try String.fetchOne(db, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [id]) else { continue }
                try db.setKeywords(id, set)
                threads.insert(t)
            }
            try db.reapplyOutbox(to: Set(refused).union(serverKeywords.keys))
            try db.rebuildThreads(threads)
            try db.addRefetch(refetch)
            return threads
        }
        for id in answered { f.merged[id] = [:] }
        if !threads.isEmpty { emit(.threadsChanged(threads)) }
    }

    /// Per-object `/set` errors that say the same change may work later (RFC 8620 section 5.3, RFC 8621 section 7.5).
    static let retryableSetErrors: Set<String> = ["rateLimit", "serverUnavailable", "serverPartialFail"]

    /// The patches of `ids` the server refused as invalid that put the message in a mailbox it no longer has (deleted
    /// on another device while the local copy still lists it), without those mailboxes: an Undo Trash then still
    /// restores the Inbox. `refused`: those it can't repair, whose refusal stands.
    private func withoutDeletedMailboxes(_ f: FlushRun, _ ids: [String]) async throws -> (update: Patches, refused: [String]) {
        func added(_ id: String) -> [String] {
            (f.merged[id] ?? [:]).filter { $0.key.hasPrefix("mailboxIds/") && $0.value.bool == true }
                .map { String($0.key.dropFirst("mailboxIds/".count)) }
        }
        let asked = Array(Set(ids.flatMap(added))).sorted()
        guard !asked.isEmpty else { return ([:], ids) }
        var gone = Set<String>()
        for chunk in asked.chunked(max(1, try await client.sessionIfNeeded().maxObjectsInGet)) {
            var b = RequestBuilder()
            let g = b.add("Mailbox/get", ["accountId": f.accountId, "ids": .strings(chunk), "properties": ["id"]])
            // Only ids were asked for: a server honoring the projection returns nothing else.
            gone.formUnion(try await client.call(b).result(g, as: GetDTO<IdOnly>.self).notFound ?? [])
        }
        var update: Patches = [:]
        for id in ids where !gone.isDisjoint(with: added(id)) {
            let patch = (f.merged[id] ?? [:]).filter { !gone.contains(String($0.key.dropFirst("mailboxIds/".count))) || !$0.key.hasPrefix("mailboxIds/") }
            // Nothing left to put it in: the refusal stands.
            guard patch.contains(where: { $0.key.hasPrefix("mailboxIds/") && $0.value.bool == true }) else { continue }
            update[id] = patch
        }
        return (update, ids.filter { update[$0] == nil })
    }

    /// An object of which only the id was asked for.
    struct IdOnly: Decodable, Sendable { var id: String }

    /// One email's part of a pending outbox command.
    struct QueuedCommand {
        var row: Int64
        var own: [String: JSONValue]
        var expects: [String: JSONValue]
        /// Sent by an earlier flush that got no answer: it may or may not have reached the server.
        var mayHaveLanded = false
    }

    /// Checks every undo path that carries expectations against the server's current copy, and drops those whose
    /// expectations no longer hold: the message changed elsewhere since the action this undo takes back. Each email's
    /// commands are laid over the copy in order, so an undo is checked against what the commands before it leave, and
    /// one dropped is not counted on by those after it. Returns the Emails that lost a path, whose local copy then
    /// needs the server's, the paths dropped from each command, and the Email state the check read.
    private func dropStaleUndos(_ merged: inout Patches, queued: [String: [QueuedCommand]]) async throws
        -> (stale: [String], dropped: [(row: Int64, email: String, paths: [String])], state: String?) {
        let ids = queued.keys.sorted()
        guard !ids.isEmpty else { return ([], [], nil) }
        let acct: JSONValue = .string(try await client.accountId())
        let session = try await client.sessionIfNeeded()
        var copies: [String: EmailDTO] = [:]
        // The first read's state: a change between reads makes the conditioned update mismatch and check again.
        var state: String?
        for chunk in ids.chunked(max(1, session.maxObjectsInGet)) {
            var b = RequestBuilder()
            let g = b.add("Email/get", ["accountId": acct, "ids": .strings(chunk), "properties": ["id", "threadId", "mailboxIds", "keywords"]])
            let got = try await client.call(b).result(g, as: GetDTO<EmailDTO>.self)
            state = state ?? got.state
            for e in got.list { copies[e.id] = e }
        }
        // Email state advances on a mention. Read that state first, then check the current mention.
        // A mention arriving after this check makes Email/set(ifInState:) retry the entire check.
        let guarded = Set(ids.compactMap { id -> String? in
            guard queued[id]?.contains(where: { $0.expects[Expectations.mention] != nil }) == true else { return nil }
            return copies[id]?.threadId
        })
        let collaboration = try await loadCollaboration(guarded.sorted())
        if !guarded.isEmpty { emit(.collaborationChanged) }
        var stale: [String] = []
        var dropped: [(row: Int64, email: String, paths: [String])] = []
        for id in ids {
            // Gone on the server: the update reports notFound, which drops it.
            guard let e = copies[id], let commands = queued[id] else { continue }
            var applied: [String: JSONValue] = [:]
            // Paths whose value in `applied` comes from a command that may have landed but that the server's copy does
            // not show, with that command: either it never landed, or it did and another device changed the message
            // since. Only a guess, which an undo of it can't count on.
            var guessed: [String: Int64] = [:]
            // The command whose value `applied` holds for each path.
            var source: [String: Int64] = [:]
            var cancel: [Int64: Set<String>] = [:]
            for c in commands {
                // Checked against what the commands before it leave, then applied whole.
                let before = applied, guessedBefore = guessed
                var lost: [String] = []
                for (path, value) in c.own {
                    if path.hasPrefix("mailboxIds/"), let expected = c.expects[Expectations.mention] {
                        guard let thread = e.threadId, let current = collaboration[thread],
                              current.latestMentionId == expected.string else {
                            lost.append(path)
                            continue
                        }
                    }
                    let gating = Expectations.gating(path, c.expects)
                    if !gating.isEmpty, !Expectations.hold(gating, on: e, after: before) {
                        lost.append(path)
                        continue
                    }
                    // Holds only through a guess: the undo and what it undoes cancel out, and the server's copy stands
                    // (never landed: nothing to undo; landed and changed since: the later change wins).
                    let leaning = gating.keys.filter { guessedBefore[$0] != nil }
                    if !leaning.isEmpty, !Expectations.hold(gating, on: e, after: before.filter { guessedBefore[$0.key] == nil }) {
                        lost.append(path)
                        for k in leaning {
                            let row = guessedBefore[k]!
                            // A move cancels whole: what is left of it would later move the message on its own.
                            let paths = k.hasPrefix("mailboxIds/")
                                ? (commands.first { $0.row == row }?.own.keys.filter { $0.hasPrefix("mailboxIds/") } ?? [k]) : [k]
                            for p in paths {
                                cancel[row, default: []].insert(p)
                                guard source[p] == row else { continue }
                                applied[p] = nil
                                guessed[p] = nil
                                source[p] = nil
                            }
                        }
                        continue
                    }
                    applied[path] = value
                    source[path] = c.row
                    guessed[path] = c.mayHaveLanded && !Expectations.hold([path: value], on: e) ? c.row : nil
                }
                if !lost.isEmpty {
                    if !stale.contains(id) { stale.append(id) }
                    dropped.append((c.row, id, lost))
                }
            }
            for (row, paths) in cancel { dropped.append((row, id, paths.sorted())) }
            merged[id] = applied
        }
        return (stale, dropped, state)
    }

    /// Fetches the server's copy of every Email whose command was rejected, writes it, and only then
    /// drops the obligation. The old local snapshot is never written back.
    private func refetchRejected() async throws {
        let rows = try mail.read { db in
            try Row.fetchAll(db, sql: "SELECT id, payload FROM outbox WHERE kind = 'refetch' ORDER BY id").map { r -> (Int64, [String]) in
                let text: String = r["payload"]
                return (r["id"], (try? JSONDecoder.jmap.decode([String].self, from: Data(text.utf8))) ?? [])
            }
        }
        guard let lastId = rows.last?.0 else { return }
        let ids = Array(Set(rows.flatMap(\.1))).sorted()
        let acct: JSONValue = .string(try await client.accountId())
        let session = try await client.sessionIfNeeded()
        let triage = session.mailAccountHas(Capability.triage)
        var copies: [EmailDTO] = []
        var gone: [String] = []
        for chunk in ids.chunked(max(1, session.maxObjectsInGet)) {
            var b = RequestBuilder()
            let g = b.add("Email/get", ["accountId": acct, "ids": .strings(chunk), "properties": .strings(EmailDTO.mutableProperties(for: session))])
            let got = try await client.call(b).result(g, as: GetDTO<EmailDTO>.self)
            copies += got.list
            gone += got.notFound ?? []
        }
        let found = copies, missing = gone
        let threads = try mail.write { db -> Set<String> in
            var threads = Set<String>()
            for e in found {
                if let t = try db.updateMutable(e, triage: triage) { threads.insert(t) }
            }
            for id in missing { if let t = try db.deleteEmail(id) { threads.insert(t) } }
            try db.reapplyOutbox(to: Set(found.map(\.id)))
            try db.rebuildThreads(threads)
            try db.execute(sql: "DELETE FROM outbox WHERE kind = 'refetch' AND id <= ?", arguments: [lastId])
            return threads
        }
        if !threads.isEmpty { emit(.threadsChanged(threads)) }
    }
}

/// Values an undo command expects the server to still have, stored in its patch under `expect/<path>` beside the
/// paths it changes (`AccountContext.undo`). Applying a patch locally skips them, and they are never sent.
enum Expectations {
    static let prefix = "expect/"
    static let mention = "latestMentionId"

    /// The paths to send and the expectations, apart.
    static func split(_ patch: [String: JSONValue]) -> (own: [String: JSONValue], expects: [String: JSONValue]) {
        var own: [String: JSONValue] = [:], expects: [String: JSONValue] = [:]
        for (path, value) in patch {
            if path.hasPrefix(prefix) { expects[String(path.dropFirst(prefix.count))] = value } else { own[path] = value }
        }
        return (own, expects)
    }

    /// The expectations that gate `path`: all mailbox ones for a mailbox path, since a move is undone whole, and its
    /// own for a keyword.
    static func gating(_ path: String, _ expects: [String: JSONValue]) -> [String: JSONValue] {
        if path.hasPrefix("mailboxIds/") { return expects.filter { $0.key.hasPrefix("mailboxIds/") } }
        return expects.filter { $0.key == path }
    }

    /// True if the server's copy has every expected value.
    static func hold(_ expects: [String: JSONValue], on e: EmailDTO, after earlier: [String: JSONValue] = [:]) -> Bool {
        expects.allSatisfy { path, value in
            if let queued = earlier[path] { return (queued.bool == true) == (value.bool == true) }
            let parts = path.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return true }
            let on = value.bool == true
            switch parts[0] {
            case "mailboxIds": return (e.mailboxIds?[parts[1]] == true) == on
            case "keywords": return (e.keywords?[parts[1]] == true) == on
            default: return true
            }
        }
    }
}
