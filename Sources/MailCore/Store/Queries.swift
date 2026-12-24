import Foundation
import GRDB

/// One row of a thread list. Commerce can preview just the non-order part of a mixed thread.
public struct ThreadSummary: Sendable, Hashable, Identifiable {
    public var id: String
    public var latestAt: Date
    /// The newest message's time in the listed mailbox: the list's order and its page cursor. Equal to
    /// `latestAt` when the row was read without a mailbox.
    public var sortAt: Date
    public var subject: String
    public var preview: String
    public var participants: String
    public var messageCount: Int
    public var unreadCount: Int
    public var flagged: Bool
    public var hasDraft: Bool
    public var hasAttachment: Bool
    /// The newest message that isn't a draft, which the row's Reply and quick actions answer.
    public var answerId: String?
    /// The message the row previews: the newest that isn't a draft, or in search the one that matched. List Reply and
    /// Forward answer it, and a quick action runs only when it is also the newest.
    public var shownId: String?

    init(_ r: Row) {
        id = r["thread_id"]
        latestAt = Date(timeIntervalSince1970: r["latest_at"])
        sortAt = (r["sort_at"] as Double?).map(Date.init(timeIntervalSince1970:)) ?? latestAt
        subject = r["subject"]
        preview = r["preview"]
        participants = r["participants"]
        messageCount = r["message_count"]
        unreadCount = r["unread_count"]
        flagged = r["flagged"]
        hasDraft = r["has_draft"]
        hasAttachment = r["has_attachment"]
        answerId = r["answer_id"]
        shownId = answerId
    }

    init?(id: String, messages: [Row], mine: Set<String>, sortAt: Date? = nil) {
        guard let newest = messages.last else { return nil }
        let answer = messages.last { !($0["draft"] as Bool) }
        self.id = id
        latestAt = Date(timeIntervalSince1970: newest["received_at"])
        self.sortAt = sortAt ?? latestAt
        subject = messages.first(where: { !(($0["subject"] as String?) ?? "").isEmpty })?["subject"] ?? ""
        preview = (answer ?? newest)["preview"]
        participants = Participants.list(messages.map(Participants.sender), mine: mine).suffix(3).joined(separator: ", ")
        messageCount = messages.count
        unreadCount = messages.count { !($0["seen"] as Bool) && !($0["draft"] as Bool) }
        flagged = messages.contains { $0["flagged"] as Bool }
        hasDraft = messages.contains { $0["draft"] as Bool }
        hasAttachment = messages.contains { $0["has_attachment"] as Bool }
        answerId = answer?["id"]
        shownId = answerId
    }
}

/// A position in a mailbox list: its order is `sortAt` descending, then thread id descending.
public struct ListKey: Sendable, Hashable, Comparable {
    public var sortAt: Date
    public var id: String
    public init(sortAt: Date, id: String) { self.sortAt = sortAt; self.id = id }
    /// Earlier in the list (newer) compares greater.
    public static func < (a: ListKey, b: ListKey) -> Bool { (a.sortAt, a.id) < (b.sortAt, b.id) }
}

extension ThreadSummary {
    public var listKey: ListKey { ListKey(sortAt: sortAt, id: id) }
}

public struct MailboxInfo: Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var role: String?
    public var unread: Int
    public var parentId: String? = nil

    /// The name, with its parents' names before it ("Work/Receipts") when another mailbox has the same name.
    public func displayName(among all: [MailboxInfo]) -> String {
        guard all.contains(where: { $0.id != id && $0.name == name }) else { return name }
        var parts = [name], seen: Set<String> = [id], next = parentId
        while let p = next, !seen.contains(p), let m = all.first(where: { $0.id == p }) {
            parts.insert(m.name, at: 0); seen.insert(p); next = m.parentId
        }
        return parts.joined(separator: "/")
    }
}

/// One message of an open thread.
public struct MessageSummary: Sendable, Hashable, Identifiable {
    public var id: String
    public var threadId: String
    public var receivedAt: Date
    public var from: [EmailAddress]
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var replyTo: [EmailAddress]
    public var subject: String
    public var preview: String
    public var messageId: String?
    public var references: [String]
    public var seen: Bool
    public var isDraft: Bool
    public var mailboxIds: Set<String>
    /// The List-Unsubscribe header as sent, if the message has one and it was stored.
    public var listUnsubscribe: String? = nil
    public var unsubscribed: Bool = false
    /// The server's login code/link key facts and DMARC result (`email.key_code`, `email.login_link`, `email.dmarc`).
    public var keyCode: String? = nil
    public var keyCodeConfidence: String? = nil
    public var loginLink: URL? = nil
    public var loginLinkConfidence: String? = nil
    public var loginLinkKind: String? = nil
    public var orderId: String? = nil
    public var dmarc: String? = nil
    /// The server says the message has files, which only its fetched body lists.
    public var hasAttachment: Bool = false
    /// Stored only for mail this account sent: delivered mail leaves the header out.
    public var bcc: [EmailAddress] = []
    /// The Message-ID this message replies to, if any.
    public var inReplyTo: String? = nil
}

/// A list a view can show.
public enum MailboxSelector: Sendable, Hashable {
    case role(String)
    case id(String)
    /// A lane's inbox threads (design.md "Lanes").
    case lane(String)
    /// Threads with a starred message, wherever they are (design.md "Navigation").
    case starred
    /// A search's results (design.md "Search"): not a stored list, so it resolves to no mailbox.
    case search(String)

    public var isLane: Bool { if case .lane = self { true } else { false } }
    public var isSearch: Bool { if case .search = self { true } else { false } }
    static let starredList = "view:starred"
}

/// A lane as a tab or a stack shows it.
public struct LaneSummary: Sendable, Hashable, Identifiable {
    public var lane: Lane
    public var count: Int
    public var unread: Int
    /// The newest threads' senders, for a stack row.
    public var senders: [String]
    public var id: String { lane.id }
}

func decodeAddresses(_ text: String?) -> [EmailAddress] {
    guard let text else { return [] }
    return (try? JSONDecoder().decode([EmailAddress].self, from: Data(text.utf8))) ?? []
}

extension Database {
    public func mailboxList() throws -> [MailboxInfo] {
        try Row.fetchAll(self, sql: "SELECT id, name, role, unread, parent_id FROM mailbox ORDER BY sort_order, name").map {
            MailboxInfo(id: $0["id"], name: $0["name"], role: $0["role"], unread: $0["unread"], parentId: $0["parent_id"])
        }
    }

    public func resolve(_ selector: MailboxSelector) throws -> String? {
        switch selector {
        case .id(let id): return id
        case .role(let role): return try mailboxId(role: role)
        case .lane(let id): return Lane.listId(id)
        case .starred: return MailboxSelector.starredList
        case .search: return nil
        }
    }

    /// Each lane with its counts, Other last. Covered-index reads only.
    public func laneSummaries() throws -> [LaneSummary] {
        let stored = try lanes().filter(\.isVisible)
        let attention = stored.filter { $0.kind == .attention }
        let categories = stored.filter { $0.kind != .attention }
        return try (attention + [Lane.other] + categories).map { lane in
            let key = lane.listId
            let count = try Int.fetchOne(cachedStatement(sql: "SELECT COUNT(*) FROM thread_mailbox WHERE mailbox_id = ?"), arguments: [key]) ?? 0
            let top = try Row.fetchAll(cachedStatement(sql: """
                SELECT t.participants, t.unread_count FROM thread_mailbox m JOIN thread_row t ON t.thread_id = m.thread_id
                WHERE m.mailbox_id = ? ORDER BY m.latest_at DESC, m.thread_id DESC LIMIT 3
                """), arguments: [key])
            let unread = try Int.fetchOne(cachedStatement(sql: """
                SELECT COUNT(*) FROM thread_mailbox m JOIN thread_row t ON t.thread_id = m.thread_id
                WHERE m.mailbox_id = ? AND t.unread_count > 0
                """), arguments: [key]) ?? 0
            var senders: [String] = []
            for r in top {
                let first = (r["participants"] as String).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    .last { $0 != Participants.me } ?? ""
                if !first.isEmpty, !senders.contains(first) { senders.append(first) }
            }
            return LaneSummary(lane: lane, count: count, unread: unread, senders: senders)
        }
    }

    /// Every thread in a list now, loaded or not: what Delete in a split takes.
    public func threadIds(inList listId: String) throws -> [String] {
        try String.fetchAll(self, sql: "SELECT thread_id FROM thread_mailbox WHERE mailbox_id = ?", arguments: [listId])
    }

    /// A page of a mailbox's threads, newest first. `after` is the last row of the previous page; the
    /// thread id breaks ties, so threads sharing a time are never skipped. The order and the cursor are both the
    /// thread's newest message in this mailbox (`sortAt`), not across all mailboxes.
    public func threads(in mailboxId: String, after: ThreadSummary, limit: Int = 200, excludingOrders: Bool = false) throws -> [ThreadSummary] {
        try threads(in: mailboxId, after: after.listKey, limit: limit, excludingOrders: excludingOrders)
    }

    public func threads(in mailboxId: String, after: ListKey? = nil, limit: Int = 200, excludingOrders: Bool = false) throws -> [ThreadSummary] {
        let hide = try excludingOrders && showsOrders(inList: mailboxId)
        var arguments: StatementArguments = [mailboxId]
        if let after { arguments += [after.sortAt.timeIntervalSince1970, after.id] }
        arguments += [limit]
        let rows = try Row.fetchAll(self, sql: """
            SELECT t.*, m.latest_at AS sort_at \(hide ? Self.mixedThread : "")
            FROM thread_mailbox m JOIN thread_row t ON t.thread_id = m.thread_id
            WHERE m.mailbox_id = ? \(after == nil ? "" : "AND (m.latest_at, m.thread_id) < (?, ?)")
            \(hide ? Self.nonOrderInbox : "")
            ORDER BY m.latest_at DESC, m.thread_id DESC LIMIT ?
            """, arguments: arguments)
        return try threadSummaries(rows, excludingOrders: hide)
    }

    func showsOrders(inList listId: String) throws -> Bool {
        try lanes().contains { $0.listId == listId && $0.showsOrders }
    }

    // Filter before LIMIT, including for generic rollups, so an all-order first page
    // cannot hide older mail. The normal index and (time, thread) cursor still apply.
    static let nonOrderInbox = """
        AND EXISTS (SELECT 1 FROM email e WHERE e.thread_id = m.thread_id AND e.order_id IS NULL
            AND EXISTS (SELECT 1 FROM list_membership b WHERE b.email_id = e.id
                        AND b.mailbox_id = (SELECT id FROM mailbox WHERE role = 'inbox' LIMIT 1)))
        """
    private static let mixedThread = """
        , EXISTS (SELECT 1 FROM email e WHERE e.thread_id = m.thread_id AND e.order_id IS NOT NULL) AS mixed
        """

    private func threadSummaries(_ rows: [Row], excludingOrders: Bool) throws -> [ThreadSummary] {
        guard excludingOrders, rows.contains(where: { $0["mixed"] as Bool }) else { return rows.map(ThreadSummary.init) }
        let mine = Set(try String.fetchAll(self, sql: "SELECT lower(email) FROM identity"))
        return try rows.compactMap { row in
            guard row["mixed"] as Bool else { return ThreadSummary(row) }
            let id: String = row["thread_id"]
            let messages = try Row.fetchAll(cachedStatement(sql: """
                SELECT id, received_at, subject, preview, from_name, from_email, from_json, seen, flagged, draft, has_attachment
                FROM email WHERE thread_id = ? AND order_id IS NULL ORDER BY received_at
                """), arguments: [id])
            return ThreadSummary(id: id, messages: messages, mine: mine, sortAt: Date(timeIntervalSince1970: row["sort_at"]))
        }
    }

    /// The given threads as they now stand in a mailbox. A thread no longer in it is absent. Read in
    /// chunks of 500 ids, well under SQLite's limit on bound variables.
    /// One thread's row wherever it is filed, such as one an alert opened outside the list shown.
    public func thread(_ id: String) throws -> ThreadSummary? {
        try Row.fetchOne(self, sql: "SELECT t.*, t.latest_at AS sort_at FROM thread_row t WHERE t.thread_id = ?", arguments: [id])
            .map(ThreadSummary.init)
    }

    public func threads(ids: [String], in mailboxId: String, excludingOrders: Bool = false) throws -> [ThreadSummary] {
        let hide = try excludingOrders && showsOrders(inList: mailboxId)
        var out: [ThreadSummary] = []
        for chunk in ids.chunked(500) {
            let rows = try Row.fetchAll(
                self,
                sql: """
                    SELECT t.*, m.latest_at AS sort_at \(hide ? Self.mixedThread : "")
                    FROM thread_mailbox m JOIN thread_row t ON t.thread_id = m.thread_id
                    WHERE m.mailbox_id = ? AND m.thread_id IN (\(databaseQuestionMarks(count: chunk.count)))
                    \(hide ? Self.nonOrderInbox : "")
                    """,
                arguments: StatementArguments([mailboxId] + chunk)
            )
            out += try threadSummaries(rows, excludingOrders: hide)
        }
        return out
    }

    /// A thread's messages, oldest first, with their mailboxes: two queries whatever its length.
    public func messages(inThread threadId: String) throws -> [MessageSummary] {
        let rows = try Row.fetchAll(
            self, sql: "SELECT * FROM email WHERE thread_id = ? ORDER BY received_at", arguments: [threadId])
        var boxes: [String: Set<String>] = [:]
        for r in try Row.fetchAll(self, sql: """
            SELECT m.email_id, m.mailbox_id FROM email_mailbox m JOIN email e ON e.id = m.email_id WHERE e.thread_id = ?
            """, arguments: [threadId]) {
            boxes[r["email_id"], default: []].insert(r["mailbox_id"])
        }
        return rows.map { r in
            let id: String = r["id"]
            return MessageSummary(
                id: id, threadId: r["thread_id"], receivedAt: Date(timeIntervalSince1970: r["received_at"]),
                from: decodeAddresses(r["from_json"]), to: decodeAddresses(r["to_json"]),
                cc: decodeAddresses(r["cc_json"]), replyTo: decodeAddresses(r["reply_to_json"]),
                subject: r["subject"], preview: r["preview"], messageId: r["message_id"],
                references: ((r["refs"] as String?) ?? "").split(separator: " ").map(String.init),
                seen: r["seen"], isDraft: r["draft"], mailboxIds: boxes[id] ?? [], listUnsubscribe: r["list_unsubscribe"],
                unsubscribed: (r["list_unsubscribe"] as String?) != nil &&
                    (try? JSONDecoder().decode([String].self, from: Data((r["keywords"] as String).utf8)))?.contains("courier-unsubscribed") == true,
                keyCode: r["key_code"], keyCodeConfidence: r["key_code_confidence"],
                loginLink: (r["login_link"] as String?).flatMap(SignInLink.clean),
                loginLinkConfidence: r["login_link_confidence"], loginLinkKind: r["login_link_kind"],
                orderId: r["order_id"],
                dmarc: r["dmarc"], hasAttachment: r["has_attachment"] ?? false,
                bcc: decodeAddresses(r["bcc_json"]),
                inReplyTo: ((r["in_reply_to"] as String?) ?? "").split(separator: " ").first.map(String.init))
        }
    }

    /// A thread's unread messages.
    public func unreadIds(inThread threadId: String) throws -> Set<String> {
        Set(try String.fetchAll(self, sql: "SELECT id FROM email WHERE thread_id = ? AND seen = 0", arguments: [threadId]))
    }

    /// The stored bodies of a thread's messages, compressed, in one query. `except`: ids already decoded.
    public func storedBodies(inThread threadId: String, except: Set<String> = []) throws -> [String: StoredBody] {
        var out: [String: StoredBody] = [:]
        for r in try Row.fetchAll(self, sql: """
            SELECT b.email_id, b.format, b.data, b.parts, b.truncated FROM body b JOIN email e ON e.id = b.email_id WHERE e.thread_id = ?
            """, arguments: [threadId]) where !except.contains(r["email_id"]) {
            out[r["email_id"]] = StoredBody(format: r["format"], data: r["data"], parts: r["parts"], truncated: r["truncated"])
        }
        guard !out.isEmpty else { return out }
        for a in try attachments(inThread: threadId) where out[a.emailId] != nil { out[a.emailId]?.attachments.append(a) }
        return out
    }

    /// A message's stored body, or nil if it has not been fetched.
    public func body(_ emailId: String) throws -> StoredBody? {
        guard var b = try Row.fetchOne(self, sql: "SELECT format, data, parts, truncated FROM body WHERE email_id = ?", arguments: [emailId])
            .map({ StoredBody(format: $0["format"], data: $0["data"], parts: $0["parts"], truncated: $0["truncated"]) }) else { return nil }
        b.attachments = try attachments(emailId)
        return b
    }

    /// The stored body of a message as plain text, or nil if it has not been fetched.
    public func bodyText(_ emailId: String) throws -> String? {
        try body(emailId)?.decode().text
    }

    /// `meta` key: the primary send-as address, as the server's settings last said.
    static let primaryIdentityKey = "identity.primary"
    static func signatureOverrideKey(_ identityId: String) -> String { "identity.signature.\(identityId)" }

    struct SignatureOverride: Codable, Equatable {
        var text: String
        var html: String
    }

    func localSignatureOverride(for identityId: String) throws -> (text: String, html: String)? {
        guard let raw = try meta(Self.signatureOverrideKey(identityId)),
              let decoded = try? JSONDecoder.jmap.decode(SignatureOverride.self, from: Data(raw.utf8)) else { return nil }
        return (decoded.text, decoded.html)
    }

    func setLocalSignatureOverride(for identityId: String, text: String?, html: String?) throws {
        if let text, let html {
            let data = try JSONEncoder.jmap.encode(SignatureOverride(text: text, html: html))
            try setMeta(Self.signatureOverrideKey(identityId), String(decoding: data, as: UTF8.self))
        } else {
            try setMeta(Self.signatureOverrideKey(identityId), nil)
        }
    }

    /// The text and HTML signatures for an identity, applying any local override when the server doesn't support `Identity/set`.
    public func signature(for identityId: String) throws -> (text: String, html: String) {
        if let override = try localSignatureOverride(for: identityId) { return override }
        guard let row = try Row.fetchOne(self, sql: "SELECT text_signature, html_signature FROM identity WHERE id = ?", arguments: [identityId]) else {
            return ("", "")
        }
        return ((row["text_signature"] as String?) ?? "", (row["html_signature"] as String?) ?? "")
    }

    /// The account's identities, the primary first (the first of the server's send-as addresses, as last read), then
    /// by address. New mail goes out from the first.
    public func identities() throws -> [IdentityDTO] {
        let access = try mailboxAccess()
        let rows = try Row.fetchAll(self, sql: """
            SELECT * FROM identity
            ORDER BY lower(email) = lower(COALESCE((SELECT value FROM meta WHERE key = ?), '')) DESC, email
            """, arguments: [Self.primaryIdentityKey]).map { r -> IdentityDTO in
            let id: String = r["id"]
            let override = try localSignatureOverride(for: id)
            return IdentityDTO(
                id: id,
                name: r["name"],
                email: r["email"],
                textSignature: override?.text ?? r["text_signature"],
                htmlSignature: override?.html ?? r["html_signature"]
            )
        }
        guard let allowed = access?.allowed else { return rows }
        return rows.filter { allowed.contains($0.email.lowercased()) }.sorted {
            ($0.email.lowercased() == access?.primary ? 0 : 1) < ($1.email.lowercased() == access?.primary ? 0 : 1)
        }
    }

    /// Pending scheduled/delayed submissions (`undo_status = 'pending'`, with `send_at`), earliest first.
    public func scheduledSubmissions() throws -> [ScheduledSubmission] {
        try Row.fetchAll(self, sql: """
            SELECT s.id, s.email_id, s.thread_id, s.undo_status, s.send_at, s.send_state,
                   e.subject, e.to_json, e.cc_json, e.bcc_json
            FROM submission s
            LEFT JOIN email e ON e.id = s.email_id
            WHERE s.send_at IS NOT NULL
              AND s.undo_status = 'pending'
              AND (s.send_state IS NULL OR s.send_state IN ('queued', 'held'))
            ORDER BY s.send_at ASC, s.id ASC
            """).compactMap { r in
            guard let sendAt: Double = r["send_at"] else { return nil }
            let recipients = decodeAddresses(r["to_json"]) + decodeAddresses(r["cc_json"]) + decodeAddresses(r["bcc_json"])
            return ScheduledSubmission(
                submissionId: r["id"],
                emailId: (r["email_id"] as String?) ?? "",
                threadId: r["thread_id"],
                subject: (r["subject"] as String?) ?? "",
                recipients: recipients,
                sendAt: Date(timeIntervalSince1970: sendAt),
                undoStatus: r["undo_status"],
                sendState: r["send_state"]
            )
        }
    }

    /// Cached snoozed threads and follow-up reminders, ordered by soonest `until` first.
    public func snoozedThreads(includeReminders: Bool = true) throws -> [SnoozedThread] {
        let whereClause = includeReminders ? "" : "WHERE s.remind_only = 0"
        return try Row.fetchAll(self, sql: """
            SELECT t.*, t.latest_at AS sort_at, s.snooze_id, s.until, s.remind_only
            FROM snooze s
            JOIN thread_row t ON t.thread_id = s.thread_id
            \(whereClause)
            ORDER BY s.until ASC, t.latest_at DESC, t.thread_id DESC
            """).map { r in
            SnoozedThread(
                thread: ThreadSummary(r),
                until: Date(timeIntervalSince1970: r["until"]),
                remindOnly: r["remind_only"],
                snoozeId: r["snooze_id"]
            )
        }
    }

    /// Number of currently snoozed threads (and optionally follow-up reminders) whose threads exist locally.
    public func snoozeCount(includeReminders: Bool = true) throws -> Int {
        let whereClause = includeReminders ? "" : "WHERE s.remind_only = 0"
        return try Int.fetchOne(self, sql: """
            SELECT COUNT(*) FROM snooze s
            JOIN thread_row t ON t.thread_id = s.thread_id
            \(whereClause)
            """) ?? 0
    }

    /// Active snooze/reminder metadata for a single thread, if any.
    public func snooze(forThread threadId: String) throws -> (until: Date, remindOnly: Bool, snoozeId: String?)? {
        guard let r = try Row.fetchOne(self, sql: "SELECT snooze_id, until, remind_only FROM snooze WHERE thread_id = ?", arguments: [threadId]) else {
            return nil
        }
        return (Date(timeIntervalSince1970: r["until"]), r["remind_only"], r["snooze_id"])
    }

    func upsertSnooze(_ s: SnoozeDTO) throws {
        let remindOnly = (s.reminder == true) || (s.followUp == true)
        try execute(
            sql: """
                INSERT INTO snooze (thread_id, snooze_id, until, remind_only)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(thread_id) DO UPDATE SET
                    snooze_id = excluded.snooze_id,
                    until = excluded.until,
                    remind_only = excluded.remind_only
                """,
            arguments: [s.threadId, s.id, s.until.timeIntervalSince1970, remindOnly])
    }

    func upsertLocalSnooze(threadId: String, until: Date, remindOnly: Bool, snoozeId: String? = nil) throws {
        try execute(
            sql: """
                INSERT INTO snooze (thread_id, snooze_id, until, remind_only)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(thread_id) DO UPDATE SET
                    snooze_id = COALESCE(excluded.snooze_id, snooze.snooze_id),
                    until = excluded.until,
                    remind_only = excluded.remind_only
                """,
            arguments: [threadId, snoozeId, until.timeIntervalSince1970, remindOnly])
    }

    @discardableResult
    func deleteSnooze(id snoozeId: String) throws -> String? {
        let threadId = try String.fetchOne(self, sql: "SELECT thread_id FROM snooze WHERE snooze_id = ?", arguments: [snoozeId])
        try execute(sql: "DELETE FROM snooze WHERE snooze_id = ?", arguments: [snoozeId])
        return threadId
    }

    func deleteSnooze(threadId: String) throws {
        try execute(sql: "DELETE FROM snooze WHERE thread_id = ?", arguments: [threadId])
    }

    public func pendingOutboxCount() throws -> Int {
        try Int.fetchOne(self, sql: "SELECT COUNT(*) FROM outbox") ?? 0
    }
}

/// A body as stored: `text` (the sender's plain text), `html`, or `html-stripped` (text reduced from HTML by
/// a build before the HTML reader, fetched again as HTML when opened).
public struct StoredBody: Sendable {
    public var format: String
    public var data: Data
    /// What the fetch stored: 1 with its attachment list, 2 with every display part. An older body is fetched again
    /// when its thread opens, and shown meanwhile.
    public var parts: Int = StoredBody.currentParts
    /// A part was longer than the fetch's `maxBodyValueBytes`: the stored text is not the whole message.
    public var truncated = false
    public var attachments: [Attachment] = []

    public static let currentParts = 2

    public var isCurrent: Bool { format != "html-stripped" && parts >= Self.currentParts }

    /// Decoded, off the main thread: the HTML's text is read here too, for quoting and the fallback.
    public func decode() -> MessageBody {
        let s = BodyCodec.decode(data)
        var b = format == "html" ? MessageBody(text: PlainText.fromHTML(s), html: s) : MessageBody(text: s, html: nil)
        // The reader doesn't draw `cid:` parts in the HTML yet, so every part is a chip, inline ones included:
        // otherwise an invoice whose only file is an inline image couldn't be opened.
        b.attachments = attachments
        b.inlineImages = b.html == nil ? [] : attachments.filter(\.inline)
        b.truncated = truncated
        return b
    }
}

/// A message's body as views use it.
public struct MessageBody: Sendable, Equatable {
    public var text: String
    public var html: String?
    /// Files shown as chips: every part, including the inline ones the HTML places with `cid:`.
    public var attachments: [Attachment] = []
    /// The inline parts the HTML places with `cid:` (also in `attachments`).
    public var inlineImages: [Attachment] = []
    /// Not the whole message: a part was too long to fetch in full.
    public var truncated = false

    public init(text: String, html: String?, attachments: [Attachment] = []) {
        self.text = text
        self.html = html
        self.attachments = attachments
    }
}

/// Bodies are stored LZFSE-compressed (design.md "Tables").
public enum BodyCodec {
    static func encode(_ text: String) -> Data {
        let raw = Data(text.utf8)
        return (try? (raw as NSData).compressed(using: .lzfse) as Data) ?? raw
    }

    public static func decode(_ data: Data) -> String {
        if let d = try? (data as NSData).decompressed(using: .lzfse) as Data { return String(decoding: d, as: UTF8.self) }
        return String(decoding: data, as: UTF8.self)
    }
}
