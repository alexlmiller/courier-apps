import Foundation
import GRDB

/// One order across threads. The server owns identity and shipment state. Mailboxes and
/// unread state come from the same local snapshot as the rest of the inbox, including Undo.
public struct OrderRollup: Hashable, Sendable, Identifiable {
    let accountId: String
    public internal(set) var order: PurchaseOrder
    public let name: String?
    public var id: String { order.id }
    public var active: Bool { !inboxEmailIds.isEmpty }
    public var canRestore: Bool { !active && !archiveEmailIds.isEmpty }
    public var unread: Bool { !unreadEmailIds.isEmpty }
    public internal(set) var latestAt = Date.distantPast
    public internal(set) var emailIds: Set<String> = []
    public internal(set) var inboxEmailIds: Set<String> = []
    public internal(set) var inboxThreadIds: Set<String> = []
    var archiveEmailIds: Set<String> = []
    public internal(set) var unreadEmailIds: Set<String> = []
    public internal(set) var trashEmailIds: Set<String> = []
    public internal(set) var mailboxByEmailId: [String: String] = [:]
}

extension Lane {
    public var showsOrders: Bool {
        isVisible && kind == .category && ["transactional", "commerce"].contains(canonicalCategory)
    }
}

extension MetaKey {
    static let orderRefresh = "orders.refresh"
}

extension Database {
    // A client predating order support may already have consumed the server's backfill
    // changes. Seed only its recent Commerce mail. New accounts sync triage normally.
    func queueLegacyOrderRefresh() throws {
        let ids = try String.fetchAll(self, sql: """
            SELECT id FROM email WHERE received_at >= ? AND draft = 0 AND category IN ('transactional', 'commerce')
            ORDER BY received_at DESC LIMIT 1000
            """, arguments: [Date().addingTimeInterval(-30 * 86_400).timeIntervalSince1970])
        if !ids.isEmpty { try setMeta(MetaKey.orderRefresh, String(decoding: JSONEncoder.jmap.encode(ids), as: UTF8.self)) }
    }

    /// An Email can be fetched out of order during a paged sync. Do not replace a newer
    /// group with the snapshot attached to an earlier member of the same order.
    func orderDiffers(_ order: PurchaseOrder?) throws -> Bool {
        guard let order else { return false }
        guard let version = try Int.fetchOne(cachedStatement(sql: "SELECT version FROM purchase_order WHERE id = ?"),
                                             arguments: [order.id]) else { return true }
        if version < 0 { return true }
        if let incoming = order.version { return incoming > version }
        guard version == 0 else { return false }
        let data = try Data.fetchOne(cachedStatement(sql: "SELECT payload FROM purchase_order WHERE id = ?"), arguments: [order.id])
        return try data != JSONEncoder.jmap.encode(order)
    }

    func cacheOrder(_ email: EmailDTO) throws -> String? {
        guard let order = email.triage?.order, !order.id.isEmpty,
              order.truncated == true || order.messages.contains(where: { $0.emailId == email.id })
        else { return nil }
        if try orderDiffers(order) {
            try cachedStatement(sql: """
                INSERT INTO purchase_order (id, version, payload) VALUES (?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET version = excluded.version, payload = excluded.payload
                """).execute(arguments: [order.id, order.version ?? 0, try JSONEncoder.jmap.encode(order)])
        }
        return order.id
    }

    /// The partial index on order_id keeps this independent of inbox size. An older metadata
    /// page can list messages we haven't synced or have since lost. Never infer local membership
    /// from that list. A truncated server timeline still gets every locally linked email.
    func orderRollups(accountId: String, names: [String: String]) throws -> [OrderRollup] {
        let records = try Row.fetchCursor(self, sql: """
            SELECT e.order_id, e.id, e.thread_id, e.received_at, e.subject, e.from_name, e.from_email, e.seen,
                   MAX(b.role = 'trash') AS trashed, MAX(b.role = 'inbox') AS in_inbox,
                   MAX(b.role = 'archive') AND NOT EXISTS (
                       SELECT 1 FROM pending_done WHERE email_id = e.id
                   ) AS in_archive,
                   MIN(CASE WHEN b.role = 'trash' THEN '0' WHEN b.role = 'inbox' THEN '1'
                            WHEN b.role = 'archive' THEN '2' ELSE '3' END || b.name) AS folder
            FROM email e INDEXED BY order_members
            JOIN list_membership m ON m.email_id = e.id
            JOIN mailbox b ON b.id = m.mailbox_id
            WHERE e.order_id IS NOT NULL AND e.draft = 0
            GROUP BY e.order_id, e.received_at, e.id
            HAVING COALESCE(MAX(b.role = 'junk'), 0) = 0
            ORDER BY e.order_id, e.received_at DESC, e.id DESC
            """)
        var results: [OrderRollup] = []
        var details: [String: PurchaseOrder.Message] = [:]
        let projection = try cachedStatement(sql: "SELECT payload FROM purchase_order WHERE id = ?")
        while let record = try records.next() {
            let key: String = record["order_id"], email: String = record["id"], thread: String = record["thread_id"]
            if key != results.last?.id {
                guard let data = try Data.fetchOne(projection, arguments: [key]) else { continue }
                var order = try JSONDecoder.jmap.decode(PurchaseOrder.self, from: data)
                details = Dictionary(order.messages.map { ($0.emailId, $0) }, uniquingKeysWith: { first, _ in first })
                order.messages = []
                results.append(OrderRollup(accountId: accountId, order: order, name: names[key]))
            }
            let i = results.count - 1
            let detail = details[email], date = Date(timeIntervalSince1970: record["received_at"])
            results[i].order.messages.append(PurchaseOrder.Message(
                emailId: email, threadId: thread, subject: record["subject"], receivedAt: date,
                status: detail?.status ?? .unknown, sender: detail?.sender ?? record["from_name"] ?? record["from_email"],
                eta: detail?.eta, tracking: detail?.tracking))
            results[i].emailIds.insert(email)
            results[i].mailboxByEmailId[email] = String((record["folder"] as String).dropFirst())
            if record["trashed"] as Bool? == true {
                results[i].trashEmailIds.insert(email)
                continue
            }
            results[i].latestAt = max(results[i].latestAt, date)
            if !(record["seen"] as Bool) { results[i].unreadEmailIds.insert(email) }
            if record["in_inbox"] as Bool? == true {
                results[i].inboxEmailIds.insert(email)
                results[i].inboxThreadIds.insert(thread)
            } else if record["in_archive"] as Bool? == true {
                results[i].archiveEmailIds.insert(email)
            }
        }
        results.removeAll { $0.emailIds == $0.trashEmailIds }
        results.sort {
            if $0.active != $1.active { return $0.active }
            return ($0.latestAt, $0.id) > ($1.latestAt, $1.id)
        }
        return results
    }

    enum OrderTarget { case inbox, archive, unread }

    /// Revalidate the displayed IDs inside the outbox transaction. A new arrival, a reclassified
    /// email, or a message that moved to Trash while the detail was open must never be swept up.
    func orderTargets(_ order: OrderRollup, _ target: OrderTarget) throws -> Set<String> {
        let ids = try String.fetchAll(self, sql: """
            SELECT e.id FROM email e JOIN list_membership m ON m.email_id = e.id
            JOIN mailbox b ON b.id = m.mailbox_id WHERE e.order_id = ? AND e.draft = 0
            GROUP BY e.id HAVING COALESCE(MAX(b.role IN ('trash', 'junk')), 0) = 0
            AND (? = 0 OR MAX(b.role = 'inbox') = 1)
            AND (? = 0 OR (MAX(b.role = 'archive') = 1 AND MAX(b.role = 'inbox') = 0
                AND NOT EXISTS (SELECT 1 FROM pending_done WHERE email_id = e.id)))
            """, arguments: [order.id, target == .inbox, target == .archive])
        switch target {
        case .inbox: return order.inboxEmailIds.intersection(ids)
        case .archive: return order.archiveEmailIds.intersection(ids)
        case .unread: return order.unreadEmailIds.intersection(ids)
        }
    }
}

extension AccountContext {
    /// Order nicknames are local preferences in this mailbox's durable work store.
    public nonisolated func orderRollups() throws -> [OrderRollup] {
        let names = try work.pool.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT key, value FROM meta WHERE key GLOB 'order.name.*'")
            return Dictionary(uniqueKeysWithValues: rows.map { (String(($0["key"] as String).dropFirst("order.name.".count)), $0["value"] as String) })
        }
        return try mail.read { try $0.orderRollups(accountId: id, names: names) }
    }

    public func nameOrder(_ id: String, name: String?) throws {
        guard !closed else { throw CancellationError() }
        let threads = try mail.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT thread_id FROM email WHERE order_id = ?", arguments: [id])
        }
        guard !threads.isEmpty else { return }
        let value = String((name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        try work.pool.write { try $0.setMeta("order.name." + id, value.isEmpty ? nil : value) }
        emit(.threadsChanged(Set(threads)))
    }
}
