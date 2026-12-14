import Foundation
import GRDB

/// One image load the server recorded for a tracked send (cf-mail-server `docs/extensions/tracking.md`).
public struct TrackingEventDTO: Sendable, Codable, Hashable {
    public var id: String
    public var submissionId: String
    public var at: Date
    /// `client`, `proxy`, `apple-privacy` or `scanner`.
    public var source: String
    /// `phone`, `tablet` or `desktop`, from a `client` event's user agent. Nil when the user agent names none and for
    /// every other source.
    public var device: String? = nil

    /// A mail program or a caching proxy loaded the image: shown as an open. Apple's privacy fetch and scanners are not.
    public var isOpen: Bool { source == "client" || source == "proxy" }
}

/// What a sent message shows about its opens (design.md "Send and open tracking").
public struct ReadStatus: Sendable, Hashable {
    /// The one person the message went to, when it went to one: one image goes to every recipient, so a group
    /// message's opens name nobody.
    public var opener: EmailAddress?
    /// Each open, newest first.
    public var opens: [Open]

    public struct Open: Sendable, Hashable {
        public var at: Date
        /// `phone`, `tablet` or `desktop` when the server could tell.
        public var device: String?

        public init(at: Date, device: String? = nil) {
            self.at = at
            self.device = device
        }
    }
}

/// One line of Recent opens.
public struct RecentOpen: Sendable, Hashable, Identifiable {
    public var id: String
    public var at: Date
    public var threadId: String
    public var emailId: String
    public var subject: String
    public var opener: EmailAddress?
}

/// One tracked send in the Mac's Recent opens panel: who it went to, and how often it was opened.
public struct TrackedSendSummary: Sendable, Hashable, Identifiable {
    public var id: String
    public var emailId: String
    public var threadId: String
    public var subject: String
    /// To and Cc, without the account's own addresses.
    public var recipients: [EmailAddress]
    public var sentAt: Date
    public var opens: Int
    public var lastOpen: Date?
    /// The newest of the send and its last open: what the panel orders by.
    public var at: Date { max(sentAt, lastOpen ?? sentAt) }
}

extension MailStore {
    static func registerTracking(_ m: inout DatabaseMigrator) {
        m.registerMigration("v19") { db in
            // Tracked sends outlive the server's submission records, which it retires before their events: opens stay
            // tied to the messages they were for. Events are the server's, kept as listed.
            try db.execute(sql: """
                ALTER TABLE submission ADD COLUMN tracking_state TEXT;
                CREATE TABLE tracked_send (
                    submission_id TEXT PRIMARY KEY, email_id TEXT, sent_email_id TEXT, state TEXT NOT NULL);
                CREATE INDEX tracked_send_email ON tracked_send (email_id);
                CREATE INDEX tracked_send_sent ON tracked_send (sent_email_id);
                CREATE TABLE tracking_event (
                    id TEXT PRIMARY KEY, submission_id TEXT NOT NULL, at REAL NOT NULL, source TEXT NOT NULL);
                CREATE INDEX tracking_event_submission ON tracking_event (submission_id, at);
                CREATE INDEX tracking_event_at ON tracking_event (at);
                """)
        }
        m.registerMigration("tracking.2") { db in
            // `stopped`: tracking of the send was stopped here or on another device (`track: false`).
            try db.execute(sql: """
                ALTER TABLE tracking_event ADD COLUMN device TEXT;
                ALTER TABLE tracked_send ADD COLUMN stopped INTEGER NOT NULL DEFAULT 0;
                """)
        }
    }
}

extension Database {
    /// Records a submission's tracking, if it was tracked. Called with every submission written.
    func noteTracking(_ s: SubmissionDTO) throws {
        guard let state = s.trackingState, state != "notTracked" else { return }
        try execute(sql: """
            INSERT INTO tracked_send (submission_id, email_id, sent_email_id, state, stopped) VALUES (?,?,?,?,?)
            ON CONFLICT (submission_id) DO UPDATE SET
                email_id = COALESCE(excluded.email_id, email_id),
                sent_email_id = COALESCE(excluded.sent_email_id, sent_email_id),
                state = excluded.state,
                stopped = MAX(stopped, excluded.stopped)
            """, arguments: [s.id, s.emailId, s.sentEmailId, state, s.track == false])
    }

    func upsertTrackingEvent(_ e: TrackingEventDTO) throws {
        try execute(sql: "INSERT OR REPLACE INTO tracking_event (id, submission_id, at, source, device) VALUES (?,?,?,?,?)",
                    arguments: [e.id, e.submissionId, e.at.timeIntervalSince1970, e.source, e.device])
    }

    /// The sent messages among `emailIds` that were opened, with their opens. A message not listed has none.
    public func readStatus(_ emailIds: [String]) throws -> [String: ReadStatus] {
        guard !emailIds.isEmpty else { return [:] }
        let mine = Set(try identities().map { $0.email.lowercased() })
        var out: [String: ReadStatus] = [:]
        for chunk in emailIds.chunked(400) {
            let marks = databaseQuestionMarks(count: chunk.count)
            let rows = try Row.fetchAll(self, sql: """
                SELECT e.id AS email_id, e.to_json, e.cc_json, ev.at, ev.device FROM email e
                JOIN tracked_send t ON t.sent_email_id = e.id OR t.email_id = e.id
                JOIN tracking_event ev ON ev.submission_id = t.submission_id AND ev.source IN ('client', 'proxy')
                WHERE e.id IN (\(marks))
                ORDER BY ev.at DESC
                """, arguments: StatementArguments(chunk))
            for r in rows {
                let id: String = r["email_id"]
                if out[id] == nil {
                    out[id] = ReadStatus(opener: Self.soleRecipient(r["to_json"], r["cc_json"], mine: mine), opens: [])
                }
                out[id]?.opens.append(ReadStatus.Open(at: Date(timeIntervalSince1970: r["at"]), device: r["device"]))
            }
        }
        return out
    }

    /// The sends among `emailIds` still tracked, each by its submission: what Stop Tracking acts on.
    public func trackedSends(_ emailIds: [String]) throws -> [String: String] {
        guard !emailIds.isEmpty else { return [:] }
        var out: [String: String] = [:]
        for chunk in emailIds.chunked(400) {
            let marks = databaseQuestionMarks(count: chunk.count)
            for r in try Row.fetchAll(self, sql: """
                SELECT submission_id, email_id, sent_email_id FROM tracked_send
                WHERE stopped = 0 AND (email_id IN (\(marks)) OR sent_email_id IN (\(marks)))
                """, arguments: StatementArguments(chunk + chunk)) {
                let ids = Set(chunk)
                for key in ["sent_email_id", "email_id"] {
                    if let id: String = r[key], ids.contains(id) { out[id] = r["submission_id"] }
                }
            }
        }
        return out
    }

    /// The server tracks opens: its tracking events have been listed here.
    public func tracksOpens() throws -> Bool { try meta("state.TrackingEvent") != nil }

    /// Opens of this account's tracked sends, newest first.
    public func recentOpens(limit: Int = 50) throws -> [RecentOpen] {
        let mine = Set(try identities().map { $0.email.lowercased() })
        // A send's Sent copy when the store has it, else the submitted Email.
        return try Row.fetchAll(self, sql: """
            SELECT ev.id, ev.at, e.id AS email_id, e.thread_id, e.subject, e.to_json, e.cc_json
            FROM tracking_event ev
            JOIN tracked_send t ON t.submission_id = ev.submission_id
            JOIN email e ON e.id = COALESCE((SELECT id FROM email WHERE id = t.sent_email_id), t.email_id)
            WHERE ev.source IN ('client', 'proxy')
            ORDER BY ev.at DESC LIMIT ?
            """, arguments: [limit]).map { r in
            RecentOpen(id: r["id"], at: Date(timeIntervalSince1970: r["at"]), threadId: r["thread_id"], emailId: r["email_id"],
                       subject: r["subject"], opener: Self.soleRecipient(r["to_json"], r["cc_json"], mine: mine))
        }
    }

    /// Tracked sends, opened or not, newest activity first (a send, or its latest open), with how often each was
    /// opened: the Mac's Recent opens panel (design.md "Opens").
    public func recentTrackedSends(limit: Int = 50) throws -> [TrackedSendSummary] {
        let mine = Set(try identities().map { $0.email.lowercased() })
        return try Row.fetchAll(self, sql: """
            SELECT t.submission_id, e.id AS email_id, e.thread_id, e.subject, e.to_json, e.cc_json,
                   COALESCE(e.sent_at, e.received_at) AS sent_at,
                   COUNT(ev.id) AS opens, MAX(ev.at) AS last_open
            FROM tracked_send t
            JOIN email e ON e.id = COALESCE((SELECT id FROM email WHERE id = t.sent_email_id), t.email_id)
            LEFT JOIN tracking_event ev ON ev.submission_id = t.submission_id AND ev.source IN ('client', 'proxy')
            GROUP BY t.submission_id
            -- A send whose tracking was stopped keeps its earlier opens, but isn't listed as unopened.
            HAVING t.stopped = 0 OR COUNT(ev.id) > 0
            ORDER BY MAX(COALESCE(MAX(ev.at), 0), COALESCE(e.sent_at, e.received_at)) DESC
            LIMIT ?
            """, arguments: [limit]).map { r in
            var seen = Set<String>()
            let people = (decodeAddresses(r["to_json"]) + decodeAddresses(r["cc_json"])).filter {
                let key = $0.email.lowercased()
                return !mine.contains(key) && seen.insert(key).inserted
            }
            let last: Double? = r["last_open"]
            return TrackedSendSummary(id: r["submission_id"], emailId: r["email_id"], threadId: r["thread_id"], subject: r["subject"],
                                      recipients: people, sentAt: Date(timeIntervalSince1970: r["sent_at"]), opens: r["opens"],
                                      lastOpen: last.map { Date(timeIntervalSince1970: $0) })
        }
    }

    /// The one address a message went to in To and Cc other than the account's own, or nil for none or several.
    static func soleRecipient(_ to: String?, _ cc: String?, mine: Set<String>) -> EmailAddress? {
        var seen = Set<String>()
        var out: [EmailAddress] = []
        for a in decodeAddresses(to) + decodeAddresses(cc) {
            let key = a.email.lowercased()
            guard !mine.contains(key), seen.insert(key).inserted else { continue }
            out.append(a)
        }
        return out.count == 1 ? out[0] : nil
    }
}
