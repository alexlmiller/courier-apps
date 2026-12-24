import Foundation
import GRDB

/// Labels are JMAP mailboxes (design.md "Navigation"): `L` adds a thread's messages to one or takes them out, `V`
/// moves them there out of the inbox. Both are outbox commands with Undo, like the other triage actions.
extension AccountContext {
    /// Adds every message of the threads to the mailbox (`on`), or takes them out of it. Taking a message out of its
    /// only mailbox would leave it nowhere, which JMAP refuses, so such a message stays.
    @discardableResult
    public func setLabel(threadIds: [String], mailboxId: String, on: Bool, excludingOrders: Bool = false) throws -> UndoRecord? {
        var applied: Patches = [:]
        var command: Int64?
        let threads = try mail.write { db -> Set<String> in
            guard try db.mailboxExists(mailboxId) else { throw TriageError.noMailbox(mailboxId) }
            for t in threadIds {
                for id in try db.emailIds(inThread: t, excludingOrders: excludingOrders) {
                    let now = try db.mailboxes(id)
                    if on, !now.contains(mailboxId) {
                        applied[id] = ["mailboxIds/\(mailboxId)": .bool(true)]
                    } else if !on, now.contains(mailboxId), try db.liveMailboxes(id).subtracting([mailboxId]).count > 0 {
                        applied[id] = ["mailboxIds/\(mailboxId)": .null]
                    }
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
        let name = (try? mail.read { try String.fetchOne($0, sql: "SELECT name FROM mailbox WHERE id = ?", arguments: [mailboxId]) }) ?? nil
        let label = on ? "Labeled \(name ?? "")" : "Removed \(name ?? "label")"
        return UndoRecord(label: label.trimmingCharacters(in: .whitespaces), threadIds: threadIds, leavesList: false, patches: applied, commandId: command)
    }

    /// Moves the threads' inbox messages to the mailbox, the way Done moves them to Archive. Messages outside the
    /// inbox keep their mailboxes. From a list that isn't the inbox (a label's own list, say), the messages leave that
    /// list's mailbox instead.
    @discardableResult
    public func move(threadIds: [String], toMailbox target: String, from source: String? = nil, excludingOrders: Bool = false) throws -> UndoRecord? {
        var applied: Patches = [:], undoable: Patches = [:], guards: Patches = [:]
        var command: Int64?
        let threads = try mail.write { db -> Set<String> in
            guard let from = try source ?? db.mailboxId(role: "inbox") else { throw TriageError.noMailbox("inbox") }
            guard from != target else { return [] }
            // A destination deleted since it was picked: moving there would leave the messages in no mailbox.
            guard try db.mailboxExists(target), try db.mailboxExists(from) else { throw TriageError.noMailbox(target) }
            for t in threadIds {
                for id in try db.emailIds(inThread: t, mailbox: from, excludingOrders: excludingOrders) {
                    // The server is always told the target, in case another device has taken the message out of
                    // it. Undo leaves a target the message was already in.
                    applied[id] = ["mailboxIds/\(from)": .null, "mailboxIds/\(target)": .bool(true)]
                    if try db.mailboxes(id).contains(target) {
                        undoable[id] = ["mailboxIds/\(from)": .null]
                        guards[id] = ["mailboxIds/\(target)": .bool(true)]
                    } else {
                        undoable[id] = applied[id]
                    }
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
        let name = (try? mail.read { try String.fetchOne($0, sql: "SELECT name FROM mailbox WHERE id = ?", arguments: [target]) }) ?? nil
        return UndoRecord(label: "Moved to \(name ?? "mailbox")", threadIds: threadIds, leavesList: true, patches: undoable, guards: guards, commandId: command)
    }

    /// The mailboxes every message of the threads is in: the labels a picker shows as already set. One read.
    public func labels(ofThreads threadIds: [String], excludingOrders: Bool = false) throws -> Set<String> {
        try mail.read { db in
            var common: Set<String>?
            for t in threadIds {
                for id in try db.emailIds(inThread: t, excludingOrders: excludingOrders) {
                    let m = try db.mailboxes(id)
                    common = common.map { $0.intersection(m) } ?? m
                    if common?.isEmpty == true { return [] }
                }
            }
            return common ?? []
        }
    }
}

extension AccountContext {
    /// The account's lane definitions as stored, for the Mac's Settings › Splits.
    public func storedLanes() throws -> [Lane] {
        try mail.read { try $0.lanes() }
    }
}

extension Lane {
    /// Why a rule doesn't parse, or nil when it does. A rule that doesn't parse matches nothing.
    public static func ruleProblem(_ rule: String) -> String? {
        guard !rule.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        do {
            // A term it doesn't know matches nothing, and `not` of one matches everything: a typo is refused, not run.
            if let unknown = try LaneRule.parse(rule).unknownTerm() { return "“\(unknown)” isn’t something a rule can match" }
            return nil
        } catch LaneRule.ParseError.unexpected(let t) {
            return "“\(t)” is out of place"
        } catch LaneRule.ParseError.unbalanced {
            return "A quote or parenthesis isn’t closed"
        } catch {
            return "Something is missing at the end"
        }
    }
}
