import Foundation
import GRDB

/// One individual thread inside a collapsed `RollupGroup`.
public struct RollupItem: Sendable, Equatable, Identifiable {
    public var id: String { threadId }
    public var threadId: String
    public var subject: String
    public var receivedAt: Date
    public var unread: Bool
    public var emailId: String? = nil

    public init(threadId: String, subject: String, receivedAt: Date, unread: Bool) {
        self.threadId = threadId
        self.subject = subject
        self.receivedAt = receivedAt
        self.unread = unread
    }
}

/// A collection ("rollup") of matching threads inside a split, configured at runtime via `Lane.rollups`
/// (synced through the server `Setting` `server.splits` without needing a software deploy).
public struct RollupGroup: Sendable, Equatable, Identifiable {
    public var id: String
    /// Optional prefix shown before `label` (e.g. "GitHub" → "GitHub · Comments"). Empty when omitted.
    public var sender: String
    public var label: String
    public var items: [RollupItem]

    public var count: Int { items.count }
    public var unreadCount: Int { items.count(where: \.unread) }
    public var threadIds: [String] { items.map(\.threadId) }

    public init(id: String, sender: String, label: String, items: [RollupItem]) {
        self.id = id
        self.sender = sender
        self.label = label
        self.items = items
    }
}

public typealias DevRollupItem = RollupItem
public typealias DevRollupGroup = RollupGroup

private struct CompiledRollup {
    let definition: RollupRule
    let rule: LaneRule?
    let category: String?

    init?(_ definition: RollupRule, in lane: Lane) {
        guard definition.enabled else { return nil }
        let text = definition.rule.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, let parsed = try? LaneRule.parse(text), parsed.unknownTerm() == nil {
            rule = parsed
        } else {
            rule = nil
        }
        let contextual = !(definition.description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        guard rule != nil || contextual else { return nil }
        category = contextual ? lane.canonicalCategory : nil
        self.definition = definition
    }

    func matches(_ facts: MessageFacts, _ context: RuleContext) -> Bool {
        rule?.matches(facts, context) == true ||
            (category != nil && category == facts.category && facts.rollupId == definition.id)
    }
}

extension Database {
    /// A group's position in the parent's list takes priority over recency and over how the
    /// message matched. Anchor each thread on its newest matching message in the winning group.
    public func rollupGroups(inLane laneId: String, excludingOrders: Bool = false) throws -> [RollupGroup] {
        guard let inbox = try mailboxId(role: "inbox"),
              let lane = try lanes().first(where: { $0.id == laneId && $0.isVisible }) else { return [] }
        let active = lane.rollups.compactMap { CompiledRollup($0, in: lane) }
        guard !active.isEmpty else { return [] }
        let context = try ruleContext()
        let readsCode = active.contains { $0.rule?.uses("fact", "code") == true }
        let hideOrders = excludingOrders && lane.showsOrders
        let rows = try Row.fetchCursor(self, sql: """
            WITH recent AS MATERIALIZED (
                SELECT m.thread_id, m.latest_at FROM thread_mailbox m
                WHERE m.mailbox_id = ? \(hideOrders ? Self.nonOrderInbox : "")
                ORDER BY m.latest_at DESC, m.thread_id DESC LIMIT 250
            )
            SELECT tm.thread_id, e.id, e.from_email, e.from_name, e.to_json, e.cc_json, e.keywords,
                   e.list_id, e.has_list_unsubscribe, e.precedence, e.auto_submitted, e.is_reply,
                   e.subject, e.received_at, e.importance, e.importance_reason, e.category, e.rollup_id,
                   e.seen, e.key_code, e.key_code_confidence
            FROM recent tm
            JOIN email e ON e.thread_id = tm.thread_id
            JOIN list_membership em ON em.email_id = e.id AND em.mailbox_id = ?
            \(hideOrders ? "WHERE e.order_id IS NULL" : "")
            ORDER BY tm.latest_at DESC, tm.thread_id DESC, e.received_at DESC, e.id DESC
            """, arguments: [Lane.listId(laneId), inbox])

        var threadOrder: [String] = []
        var winners: [String: (index: Int, item: RollupItem)] = [:]
        while let row = try rows.next() {
            let thread: String = row["thread_id"]
            let best = winners[thread]?.index ?? active.count
            guard best > 0 else { continue }
            let facts = try messageFacts(row, readsCode: readsCode)
            guard let index = active.prefix(best).firstIndex(where: { $0.matches(facts, context) }) else { continue }
            let received = Date(timeIntervalSince1970: row["received_at"] as Double)
            var item = RollupItem(threadId: thread, subject: facts.subject, receivedAt: received, unread: !(row["seen"] as Bool))
            item.emailId = row["id"]
            if winners[thread] == nil { threadOrder.append(thread) }
            winners[thread] = (index, item)
        }
        var buckets: [Int: [RollupItem]] = [:]
        for thread in threadOrder {
            if let winner = winners[thread] { buckets[winner.index, default: []].append(winner.item) }
        }
        return active.enumerated().compactMap { index, group in
            guard let items = buckets[index] else { return nil }
            let def = group.definition
            let prefix = def.groupLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return RollupGroup(id: def.id, sender: prefix, label: def.name, items: items)
        }
    }

    /// Use the displayed message as the cutoff. Earlier messages qualify only on their own facts.
    func rollupTargets(_ groups: [RollupGroup], threads: Set<String>, lane: String) throws -> Set<String> {
        guard let inbox = try mailboxId(role: "inbox"),
              let parent = try lanes().first(where: { $0.id == lane && $0.isVisible }) else { return [] }
        let active = parent.rollups.compactMap { CompiledRollup($0, in: parent) }
        let compiled = try compiledLanes(), context = try ruleContext()
        var ids = Set<String>()
        for group in groups {
            guard let index = active.firstIndex(where: { $0.definition.id == group.id }) else { continue }
            for item in group.items where threads.contains(item.threadId) {
                guard let anchor = item.emailId else { continue }
                let facts = try laneFacts(item.threadId, inbox: inbox, lanes: compiled).facts
                let matches = facts.filter { message in
                    active.firstIndex(where: { $0.matches(message.facts, context) }) == index
                }
                guard matches.contains(where: { $0.id == anchor }) else { continue }
                for message in matches {
                    guard try Row.fetchOne(self, sql: """
                        SELECT id FROM email WHERE id = ? AND draft = 0 AND received_at <= ?
                        \(parent.showsOrders ? "AND order_id IS NULL" : "")
                        AND NOT EXISTS (SELECT 1 FROM email WHERE thread_id = ? AND flagged = 1)
                        AND EXISTS (SELECT 1 FROM thread_mailbox WHERE thread_id = ? AND mailbox_id = ?)
                        """, arguments: [message.id, item.receivedAt.timeIntervalSince1970, item.threadId, item.threadId, Lane.listId(lane)]) != nil else { continue }
                    ids.insert(message.id)
                }
            }
        }
        return ids
    }

    /// Convenience for the `dev` split's configured rollups.
    public func devRollupGroups() throws -> [RollupGroup] {
        try rollupGroups(inLane: "dev")
    }
}
