import Foundation
import GRDB

/// What the store knows about one person (design.md "Contact view"), read from mail, the calendar and files here.
public struct ContactCard: Sendable, Hashable {
    public struct Conversation: Sendable, Hashable, Identifiable {
        public var id: String
        public var subject: String
        public var latestAt: Date
        public var messageCount: Int
        /// The newest message is the account's own.
        public var youWrote: Bool
        /// When the newest message from them arrived, for a conversation that waits on the account.
        public var theirsAt: Date?
    }

    public struct File: Sendable, Hashable, Identifiable {
        public var id: String { emailId + "#\(index)" }
        public var emailId: String
        public var threadId: String
        public var index: Int
        public var name: String
        public var at: Date
    }

    public var address: EmailAddress
    /// Conversations they are in, and when the first began.
    public var conversations: Int
    public var since: Date?
    /// The median time from a message of the account's to their next one in the same conversation.
    public var replyTime: TimeInterval?
    /// Their newest message passed DMARC.
    public var verified: Bool
    /// Inbox conversations whose newest message is theirs.
    public var waiting: [Conversation]
    public var recent: [Conversation]
    public var files: [File]
    /// Calendar occurrences in the next 30 days that name them.
    public var upcoming: [CalendarItem]
}

extension Database {
    /// The contact card for an address, or nil when no stored message names it.
    public func contactCard(_ email: String, now: Date = Date()) throws -> ContactCard? {
        let key = email.lowercased()
        let mine = Set(try identities().map { $0.email.lowercased() })
        // Messages from them, or naming them in To or Cc. The JSON keeps addresses as written, so the match folds case.
        let pattern = "%\"email\":\"\(key.replacingOccurrences(of: "%", with: "").replacingOccurrences(of: "_", with: "\\_"))\"%"
        let rows = try Row.fetchAll(self, sql: """
            SELECT id, thread_id, received_at, from_email, from_json, to_json, cc_json, dmarc, draft FROM email
            WHERE thread_id IN (
                SELECT thread_id FROM email WHERE from_email = ?
                    OR lower(to_json) LIKE ? ESCAPE '\\' OR lower(cc_json) LIKE ? ESCAPE '\\')
            ORDER BY received_at
            """, arguments: [key, pattern, pattern])
        guard !rows.isEmpty else { return nil }

        var name: String?
        var byThread: [String: [Row]] = [:]
        var verified = false
        for r in rows where !(r["draft"] as Bool) {
            byThread[r["thread_id"], default: []].append(r)
            let from: String? = r["from_email"]
            if from == key {
                verified = (r["dmarc"] as String?) == "pass"
                if let n = decodeAddresses(r["from_json"]).first?.name, !n.isEmpty { name = n }
            } else if name == nil {
                name = (decodeAddresses(r["to_json"]) + decodeAddresses(r["cc_json"]))
                    .first { $0.email.lowercased() == key }?.name.flatMap { $0.isEmpty ? nil : $0 }
            }
        }
        // Conversations they took part in: they wrote, or were written to.
        let threads = byThread.filter { _, msgs in
            msgs.contains { r in
                (r["from_email"] as String?) == key
                    || (decodeAddresses(r["to_json"]) + decodeAddresses(r["cc_json"])).contains { $0.email.lowercased() == key }
            }
        }
        var gaps: [TimeInterval] = []
        for msgs in threads.values {
            var askedAt: Date?
            for r in msgs {
                let from = (r["from_email"] as String?) ?? ""
                let at = Date(timeIntervalSince1970: r["received_at"])
                if mine.contains(from) { askedAt = askedAt ?? at }
                else if from == key, let asked = askedAt { gaps.append(at.timeIntervalSince(asked)); askedAt = nil }
            }
        }
        gaps.sort()

        let inbox = try mailboxId(role: "inbox")
        let inInbox = Set(try inbox.map { box in
            try String.fetchAll(self, sql: "SELECT thread_id FROM thread_mailbox WHERE mailbox_id = ?", arguments: [box])
        } ?? [])
        let conversations: [ContactCard.Conversation] = try threads.compactMap { id, msgs in
            guard let last = msgs.last, let row = try thread(id) else { return nil }
            let lastFrom = (last["from_email"] as String?) ?? ""
            return .init(id: id, subject: row.subject, latestAt: Date(timeIntervalSince1970: last["received_at"]),
                         messageCount: msgs.count, youWrote: mine.contains(lastFrom),
                         theirsAt: lastFrom == key ? Date(timeIntervalSince1970: last["received_at"]) : nil)
        }.sorted { $0.latestAt > $1.latestAt }

        let files = try Row.fetchAll(self, sql: """
            SELECT a.email_id, a.idx, a.name, e.thread_id, e.received_at FROM attachment a JOIN email e ON e.id = a.email_id
            WHERE e.from_email = ? AND a.inline = 0 ORDER BY e.received_at DESC, a.idx LIMIT 5
            """, arguments: [key]).map {
            ContactCard.File(emailId: $0["email_id"], threadId: $0["thread_id"], index: $0["idx"], name: $0["name"],
                             at: Date(timeIntervalSince1970: $0["received_at"]))
        }

        let later = now.addingTimeInterval(30 * 86_400)
        let named = Set(try String.fetchAll(self, sql: "SELECT href FROM event WHERE lower(ics) LIKE ?",
                                            arguments: ["%mailto:\(key)%"]))
        let upcoming = named.isEmpty ? [] : Array(try occurrences(from: now, to: later)
            .filter { named.contains($0.eventHref) && !$0.cancelled }.prefix(3))

        return ContactCard(
            address: EmailAddress(name: name, email: email),
            conversations: threads.count,
            since: threads.values.compactMap { $0.first.map { Date(timeIntervalSince1970: $0["received_at"]) } }.min(),
            replyTime: gaps.isEmpty ? nil : gaps[gaps.count / 2],
            verified: verified,
            waiting: Array(conversations.filter { $0.theirsAt != nil && inInbox.contains($0.id) }.prefix(3)),
            recent: Array(conversations.prefix(5)),
            files: files,
            upcoming: upcoming)
    }
}
