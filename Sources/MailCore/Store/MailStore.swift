import Foundation
import GRDB
import Synchronization

/// `mail.sqlite`: everything downloaded from the server, plus unsent triage commands. It is a cache,
/// rebuilt by sync, and excluded from device backups (design.md "Durable local work").
public final class MailStore: Sendable {
    public let pool: DatabasePool
    /// A second connection that only checkpoints the WAL. SQLite's automatic checkpoint runs inside the
    /// commit that crosses 1,000 pages, with a full fsync of the database file: hundreds of milliseconds on a
    /// large store, charged to whichever action committed. A passive checkpoint here never blocks the writer.
    private let checkpointer: DatabaseQueue
    private let checkpointQueue = DispatchQueue(label: "courier.mail.checkpoint", qos: .utility)
    private let checkpointPending = Mutex(false)
    /// Set by `close()`: a checkpoint scheduled before it does nothing.
    private let isClosed = Mutex(false)

    public init(path: String) throws {
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
            db.add(function: Addressed.function)
        }
        pool = try DatabasePool(path: path, configuration: config)
        try Self.migrator.migrate(pool)
        try pool.write { db in
            try db.upgradeDefaultLanes()
            // A terminated send has no running composer to finish its preview.
            let interrupted = try String.fetchAll(db, sql: "SELECT DISTINCT thread_id FROM pending_done")
            if !interrupted.isEmpty {
                try db.execute(sql: "DELETE FROM pending_done")
                try db.rebuildThreads(interrupted)
            }
        }
        var checkpointConfig = Configuration()
        checkpointConfig.label = "checkpoint"
        checkpointer = try DatabaseQueue(path: path, configuration: checkpointConfig)
    }

    /// Reads for views. Writes go through the account's `AccountContext`.
    public func read<T>(_ block: (Database) throws -> T) throws -> T {
        try pool.read(block)
    }

    func write<T>(_ block: (Database) throws -> T) throws -> T {
        let result = try pool.write(block)
        scheduleCheckpoint()
        return result
    }

    /// Checkpoints the WAL off the write path, at most one pending at a time.
    private func scheduleCheckpoint() {
        guard checkpointPending.withLock({ pending in
            if pending { return false }
            pending = true
            return true
        }) else { return }
        checkpointQueue.asyncAfter(deadline: .now() + .milliseconds(500)) { [self] in
            checkpointPending.withLock { $0 = false }
            guard !isClosed.withLock({ $0 }) else { return }
            Perf.measure("wal_checkpoint") { _ = try? checkpointer.inDatabase { try $0.checkpoint(.passive) } }
        }
    }

    /// Runs a checkpoint now and waits for it (tests and the benchmark).
    public func checkpointNow() throws {
        try checkpointQueue.sync { try Perf.measure("wal_checkpoint") { _ = try checkpointer.inDatabase { try $0.checkpoint(.passive) } } }
    }

    /// Closes both connections. The checkpoint connection closes on its own queue, after any checkpoint
    /// already running, so removing the account's files never races it.
    public func close() throws {
        isClosed.withLock { $0 = true }
        try checkpointQueue.sync { try checkpointer.close() }
        try pool.close()
    }

    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE mailbox (
                    id TEXT PRIMARY KEY, name TEXT NOT NULL, parent_id TEXT, role TEXT,
                    sort_order INTEGER NOT NULL DEFAULT 0,
                    total INTEGER NOT NULL DEFAULT 0, unread INTEGER NOT NULL DEFAULT 0);
                CREATE TABLE email (
                    id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, blob_id TEXT,
                    received_at REAL NOT NULL, sent_at REAL, size INTEGER NOT NULL DEFAULT 0,
                    message_id TEXT, in_reply_to TEXT, refs TEXT,
                    from_name TEXT, from_email TEXT,
                    from_json TEXT, to_json TEXT, cc_json TEXT, bcc_json TEXT, reply_to_json TEXT,
                    subject TEXT NOT NULL DEFAULT '', preview TEXT NOT NULL DEFAULT '',
                    has_attachment INTEGER NOT NULL DEFAULT 0,
                    keywords TEXT NOT NULL DEFAULT '[]',
                    seen INTEGER NOT NULL DEFAULT 0, flagged INTEGER NOT NULL DEFAULT 0,
                    draft INTEGER NOT NULL DEFAULT 0,
                    list_id TEXT, has_list_unsubscribe INTEGER NOT NULL DEFAULT 0,
                    precedence TEXT, auto_submitted TEXT, is_reply INTEGER NOT NULL DEFAULT 0,
                    draft_id TEXT);
                CREATE INDEX email_thread ON email (thread_id, received_at);
                CREATE INDEX email_received ON email (received_at);
                CREATE TABLE email_mailbox (
                    email_id TEXT NOT NULL REFERENCES email(id) ON DELETE CASCADE,
                    mailbox_id TEXT NOT NULL,
                    PRIMARY KEY (email_id, mailbox_id)) WITHOUT ROWID;
                CREATE INDEX email_mailbox_mailbox ON email_mailbox (mailbox_id);
                CREATE TABLE body (
                    email_id TEXT PRIMARY KEY REFERENCES email(id) ON DELETE CASCADE,
                    format TEXT NOT NULL, data BLOB NOT NULL, fetched_at REAL NOT NULL);
                CREATE TABLE thread_row (
                    thread_id TEXT PRIMARY KEY, latest_at REAL NOT NULL,
                    subject TEXT NOT NULL, preview TEXT NOT NULL, participants TEXT NOT NULL,
                    message_count INTEGER NOT NULL, unread_count INTEGER NOT NULL,
                    flagged INTEGER NOT NULL, has_draft INTEGER NOT NULL, has_attachment INTEGER NOT NULL);
                CREATE TABLE thread_mailbox (
                    mailbox_id TEXT NOT NULL, thread_id TEXT NOT NULL, latest_at REAL NOT NULL,
                    PRIMARY KEY (mailbox_id, thread_id)) WITHOUT ROWID;
                CREATE INDEX thread_mailbox_list ON thread_mailbox (mailbox_id, latest_at DESC);
                CREATE TABLE identity (id TEXT PRIMARY KEY, name TEXT, email TEXT NOT NULL, text_signature TEXT);
                CREATE TABLE submission (
                    id TEXT PRIMARY KEY, email_id TEXT, thread_id TEXT, undo_status TEXT, send_at REAL);
                CREATE TABLE outbox (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, payload TEXT NOT NULL,
                    created_at REAL NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, last_error TEXT);
                """)
        }
        m.registerMigration("v2") { db in
            // Rebuilding a thread deletes its rows by thread id; paging reads (mailbox, latest_at, thread_id).
            try db.execute(sql: """
                CREATE INDEX thread_mailbox_thread ON thread_mailbox (thread_id);
                DROP INDEX thread_mailbox_list;
                CREATE INDEX thread_mailbox_list ON thread_mailbox (mailbox_id, latest_at DESC, thread_id DESC);
                CREATE TABLE reconcile_seen (id TEXT PRIMARY KEY) WITHOUT ROWID;
                """)
        }
        m.registerMigration("v3") { db in
            // Lanes (design.md "Lanes"): who this account has written to. Threads are placed once every migration has
            // run (`upgradeDefaultLanes`), since placing reads columns later migrations add.
            try db.execute(sql: "CREATE TABLE known_address (email TEXT PRIMARY KEY) WITHOUT ROWID")
            if let sent = try db.mailboxId(role: "sent") {
                for r in try Row.fetchAll(db, sql: """
                    SELECT e.to_json, e.cc_json, e.bcc_json FROM email e JOIN email_mailbox m ON m.email_id = e.id
                    WHERE m.mailbox_id = ?
                    """, arguments: [sent]) {
                    for a in Database.addresses(r["to_json"]) + Database.addresses(r["cc_json"]) + Database.addresses(r["bcc_json"]) {
                        try db.execute(sql: "INSERT OR IGNORE INTO known_address (email) VALUES (?)", arguments: [a])
                    }
                }
            }
        }
        m.registerMigration("v4") { db in
            // Starred (design.md "Navigation"): every thread with a flagged message.
            try db.execute(sql: """
                INSERT OR IGNORE INTO thread_mailbox (mailbox_id, thread_id, latest_at)
                SELECT 'view:starred', thread_id, latest_at FROM thread_row WHERE flagged = 1
                """)
        }
        m.registerMigration("v5") { db in
            // Attachments (design.md "Reading"): listed with the body. `parts` marks a body fetched with them,
            // so older bodies are fetched again when their thread opens.
            try db.execute(sql: """
                ALTER TABLE body ADD COLUMN parts INTEGER NOT NULL DEFAULT 0;
                CREATE TABLE attachment (
                    email_id TEXT NOT NULL REFERENCES email(id) ON DELETE CASCADE,
                    idx INTEGER NOT NULL,
                    blob_id TEXT NOT NULL,
                    name TEXT NOT NULL,
                    type TEXT NOT NULL,
                    size INTEGER NOT NULL,
                    cid TEXT,
                    inline INTEGER NOT NULL,
                    file TEXT,
                    opened_at REAL,
                    PRIMARY KEY (email_id, idx)
                );
                CREATE INDEX attachment_opened ON attachment(opened_at) WHERE file IS NOT NULL;
                """)
        }
        registerCalendar(&m)
        registerFeeds(&m)
        m.registerMigration("v8") { db in
            // The List-Unsubscribe header itself, for the quiet unsubscribe link (design.md "Reading"). Messages
            // stored before have only the flag until they sync again.
            try db.execute(sql: "ALTER TABLE email ADD COLUMN list_unsubscribe TEXT")
        }
        m.registerMigration("v9") { db in
            // Row senders as the design shows them: full names, `me` for this account (Participants).
            let mine = Set(try String.fetchAll(db, sql: "SELECT lower(email) FROM identity"))
            var thread: String?, senders: [(name: String?, email: String)] = []
            func flush() throws {
                guard let thread else { return }
                try db.execute(sql: "UPDATE thread_row SET participants = ? WHERE thread_id = ?",
                               arguments: [Participants.list(senders, mine: mine).suffix(3).joined(separator: ", "), thread])
            }
            let rows = try Row.fetchCursor(db, sql: "SELECT thread_id, from_name, from_email FROM email ORDER BY thread_id, received_at")
            while let r = try rows.next() {
                let t: String = r["thread_id"]
                if t != thread { try flush(); thread = t; senders = [] }
                senders.append(((r["from_name"] as String?).flatMap { $0.isEmpty ? nil : $0 }, (r["from_email"] as String?) ?? ""))
            }
            try flush()
        }
        m.registerMigration("v10") { db in
            // The outbound extension's submission state, so a send is finished only when the server says so. A body
            // whose part was cut at `maxBodyValueBytes` says so. The server's triage and authentication per Email.
            try db.execute(sql: """
                ALTER TABLE submission ADD COLUMN send_state TEXT;
                ALTER TABLE submission ADD COLUMN send_error TEXT;
                ALTER TABLE submission ADD COLUMN sent_email_id TEXT;
                ALTER TABLE body ADD COLUMN truncated INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE email ADD COLUMN importance TEXT;
                ALTER TABLE email ADD COLUMN importance_reason TEXT;
                ALTER TABLE email ADD COLUMN key_code TEXT;
                ALTER TABLE email ADD COLUMN dmarc TEXT;
                """)
            // The Important lane reads the server's triage where there is one (`is:important`).
            if let text = try db.meta(MetaKey.lanes), var lanes = try? JSONDecoder.jmap.decode([Lane].self, from: Data(text.utf8)) {
                for i in lanes.indices where lanes[i].id == "important" && lanes[i].rule == "not fact:bulk or from:known" {
                    lanes[i].rule = "is:important"
                }
                try db.setMeta(MetaKey.lanes, String(decoding: try JSONEncoder.jmap.encode(lanes), as: UTF8.self))
            }
        }
        m.registerMigration("v11") { db in
            // Search (design.md "Search"): keyed by the message's date and rowid (`SearchIndex.key`), so a match
            // streams newest first. Nothing renumbers rowids: the store is never vacuumed. Messages already stored
            // are indexed after launch, a batch at a time (`indexBacklog`).
            try db.execute(sql: """
                CREATE VIRTUAL TABLE email_fts USING fts5(
                    subject, sender, recipients, body,
                    content='', contentless_delete=1, tokenize='unicode61 remove_diacritics 2', prefix='3');
                CREATE TRIGGER email_fts_delete AFTER DELETE ON email BEGIN
                    DELETE FROM email_fts WHERE rowid = \(SearchIndex.keySQL("old"));
                END;
                """)
            if try Bool.fetchOne(db, sql: "SELECT 1 FROM email LIMIT 1") == true { try db.setMeta(MetaKey.searchBackfill, "0") }
        }
        m.registerMigration("v12") { db in
            // The server's triage category, which lanes follow (`Lane.defaults`). Mail already stored gets it with
            // its next change, such as the server's re-triage. `upgradeDefaultLanes` places threads again.
            try db.execute(sql: "ALTER TABLE email ADD COLUMN category TEXT")
        }
        m.registerMigration("v13") { db in
            // The newest message a row's Reply or quick action answers, and its preview, so the row shows what they
            // act on. A thread of drafts only keeps its draft's preview.
            try db.execute(sql: """
                ALTER TABLE thread_row ADD COLUMN answer_id TEXT;
                UPDATE thread_row SET answer_id = (SELECT e.id FROM email e WHERE e.thread_id = thread_row.thread_id
                    AND e.draft = 0 ORDER BY e.received_at DESC LIMIT 1);
                """)
        }
        m.registerMigration("v14") { db in
            // Apart from v13, which stores made by earlier builds of it have already run: the row previews the
            // message its actions answer.
            try db.execute(sql: """
                UPDATE thread_row SET preview = (SELECT e.preview FROM email e WHERE e.id = thread_row.answer_id)
                    WHERE answer_id IS NOT NULL;
                """)
        }
        m.registerMigration("v15") { db in
            // That this account sent a message outlives the server's record of the submission, which it may retire.
            try db.execute(sql: """
                CREATE TABLE sent_email (id TEXT PRIMARY KEY NOT NULL) WITHOUT ROWID;
                INSERT OR IGNORE INTO sent_email (id) SELECT email_id FROM submission WHERE email_id IS NOT NULL;
                INSERT OR IGNORE INTO sent_email (id) SELECT sent_email_id FROM submission WHERE sent_email_id IS NOT NULL;
                """)
        }
        // Row senders whose name is another address show the address (EmailAddress.displayName), with the address
        // as written. v16 is kept as a no-op so fresh stores run Participants.rebuildAll once in v17.
        m.registerMigration("v16") { _ in }
        m.registerMigration("v17") { db in try Participants.rebuildAll(db) }
        m.registerMigration("v18") { db in
            // Which of a command's emails a flush sent without an answer, per email rather than per command: Undo takes
            // a patch that never left this device back out of the outbox. A command counted before keeps every email.
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS outbox_attempt (command_id INTEGER NOT NULL, email_id TEXT NOT NULL,
                    PRIMARY KEY (command_id, email_id)) WITHOUT ROWID;
                """)
            for r in try Row.fetchAll(db, sql: "SELECT id, payload FROM outbox WHERE kind = 'patch' AND attempts > 0") {
                let text: String = r["payload"]
                guard let patches = try? JSONDecoder.jmap.decode(Patches.self, from: Data(text.utf8)) else { continue }
                for email in patches.keys {
                    try db.execute(sql: "INSERT OR IGNORE INTO outbox_attempt (command_id, email_id) VALUES (?, ?)",
                                   arguments: [r["id"] as Int64, email])
                }
            }
        }
        registerTracking(&m)
        registerInvitations(&m)
        m.registerMigration("login.facts") { db in
            // Contextual login detection metadata from server triage keyFacts: confidence ("probable" vs sure/nil)
            // and login link URL/kind so Courier renders one-tap chips without a duplicate client regex detector.
            try db.execute(sql: """
                ALTER TABLE email ADD COLUMN key_code_confidence TEXT;
                ALTER TABLE email ADD COLUMN login_link TEXT;
                ALTER TABLE email ADD COLUMN login_link_confidence TEXT;
                ALTER TABLE email ADD COLUMN login_link_kind TEXT;
                """)
        }
        m.registerMigration("triage.contextual") { db in
            // Server-assigned contextual rollup id inside a split (cf-mail-server ADR-0011 amended 2026-12-11).
            try db.execute(sql: "ALTER TABLE email ADD COLUMN rollup_id TEXT")
        }
        m.registerMigration("lanes.ancestor") { db in
            // Pending edits are not an acknowledged ancestor. Resolve those explicitly if needed.
            if try db.meta(MetaKey.lanesPending) == nil, try db.meta(LaneSync.ancestor) == nil,
               let current = try db.meta(MetaKey.lanes) {
                try db.setMeta(LaneSync.ancestor, current)
            }
        }
        m.registerMigration("collaboration.cache") { db in
            try db.execute(sql: """
                CREATE TABLE collaboration (thread_id TEXT PRIMARY KEY NOT NULL, json BLOB,
                    dirty INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID
                """)
        }
        m.registerMigration("send.done.preview") { db in
            // Only list queries see a provisional archive. Sync and Undo still use the real memberships.
            try db.execute(sql: """
                CREATE TABLE pending_done (
                    email_id TEXT NOT NULL, draft_id TEXT NOT NULL, thread_id TEXT NOT NULL,
                    inbox_id TEXT NOT NULL, archive_id TEXT NOT NULL,
                    PRIMARY KEY (email_id, draft_id)) WITHOUT ROWID;
                CREATE VIEW list_membership AS
                    SELECT m.email_id, COALESCE((
                        SELECT p.archive_id FROM pending_done p
                        WHERE p.email_id = m.email_id AND p.inbox_id = m.mailbox_id LIMIT 1
                    ), m.mailbox_id) AS mailbox_id FROM email_mailbox m;
                """)
        }
        m.registerMigration("identity.htmlSignature") { db in
            try db.execute(sql: "ALTER TABLE identity ADD COLUMN html_signature TEXT")
        }
        m.registerMigration("snooze.cache") { db in
            try db.execute(sql: """
                CREATE TABLE snooze (
                    thread_id TEXT PRIMARY KEY NOT NULL,
                    snooze_id TEXT,
                    until REAL NOT NULL,
                    remind_only INTEGER NOT NULL DEFAULT 0
                ) WITHOUT ROWID;
                CREATE INDEX snooze_until ON snooze (until);
                """)
        }
        m.registerMigration("search.attachments") { db in
            try db.execute(sql: """
                CREATE VIRTUAL TABLE email_attachment_fts USING fts5(
                    filename,
                    content='', contentless_delete=1, tokenize='unicode61 remove_diacritics 2', prefix='3');
                CREATE TRIGGER email_attachment_fts_delete AFTER DELETE ON email BEGIN
                    DELETE FROM email_attachment_fts WHERE rowid = \(SearchIndex.keySQL("old"));
                END;
                """)
            let rows = try Row.fetchAll(db, sql: """
                SELECT e.rowid AS rowid, e.received_at, group_concat(a.name, ' ') AS names
                FROM attachment a JOIN email e ON e.id = a.email_id
                GROUP BY e.id
                """)
            for r in rows {
                let names: String = r["names"] ?? ""
                guard !names.isEmpty else { continue }
                try SearchIndex.putAttachments(db, key: SearchIndex.key(rowid: r["rowid"], receivedAt: r["received_at"]), filenames: names)
            }
        }
        m.registerMigration("triage.order") { db in
            // Keep the shared projection once. Membership belongs to each individual Email.
            try db.execute(sql: """
                CREATE TABLE purchase_order (
                    id TEXT PRIMARY KEY NOT NULL, version INTEGER NOT NULL, payload BLOB NOT NULL
                ) WITHOUT ROWID;
                ALTER TABLE email ADD COLUMN order_id TEXT REFERENCES purchase_order(id);
                CREATE INDEX order_members ON email(order_id, received_at DESC, id DESC) WHERE order_id IS NOT NULL;
                CREATE TRIGGER order_removed AFTER DELETE ON email WHEN OLD.order_id IS NOT NULL BEGIN
                    DELETE FROM purchase_order WHERE id = OLD.order_id AND NOT EXISTS (
                        SELECT 1 FROM email WHERE order_id = OLD.order_id);
                END;
                CREATE TRIGGER order_changed AFTER UPDATE OF order_id ON email
                WHEN OLD.order_id IS NOT NULL AND OLD.order_id IS NOT NEW.order_id BEGIN
                    DELETE FROM purchase_order WHERE id = OLD.order_id AND NOT EXISTS (
                        SELECT 1 FROM email WHERE order_id = OLD.order_id);
                END;
                """)
            try db.queueLegacyOrderRefresh()
        }
        return m
    }
}

// MARK: - Meta

extension Database {
    func meta(_ key: String) throws -> String? {
        try String.fetchOne(self, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key])
    }

    func setMeta(_ key: String, _ value: String?) throws {
        if let value {
            try execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", arguments: [key, value])
        } else {
            try execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [key])
        }
    }
}

/// A settings read can race a save, even one already acknowledged before the response arrives.
struct SettingSnapshot {
    private let key: String
    private let pendingKey: String
    let text: String?
    let pending: Bool

    init(_ db: Database, key: String, pending: String) throws {
        self.key = key
        pendingKey = pending
        text = try db.meta(key)
        self.pending = try db.meta(pending) != nil
    }

    func apply(_ value: Data, to db: Database) throws -> Bool {
        guard !pending, try db.meta(pendingKey) == nil, try db.meta(key) == text else { return false }
        try db.setMeta(key, String(decoding: value, as: UTF8.self))
        return true
    }
}

// MARK: - Writes from sync

/// A thread's senders as its row shows them (the Main artboard): one person by full name, several by first name,
/// and this account's own addresses as `me`, in the order they first wrote.
enum Participants {
    static func list(_ senders: [(name: String?, email: String)], mine: Set<String>) -> [String] {
        var people: [String] = [], order: [String] = []
        for s in senders {
            if mine.contains(s.email.lowercased()) {
                if !order.contains(me) { order.append(me) }
                continue
            }
            let n = EmailAddress(name: s.name?.trimmingCharacters(in: .whitespaces).nilIfEmpty, email: s.email).displayName
            guard !n.isEmpty, !people.contains(n) else { continue }
            people.append(n)
            order.append(n)
        }
        let others = order.filter { $0 != me }.count
        return order.map { n in n == me || others == 1 ? n : first(n) }
    }

    static let me = "me"

    /// Every row's senders again, as `list` and `sender` show them now.
    static func rebuildAll(_ db: Database) throws {
        let mine = Set(try String.fetchAll(db, sql: "SELECT lower(email) FROM identity"))
        var thread: String?, senders: [(name: String?, email: String)] = []
        func flush() throws {
            guard let thread else { return }
            try db.execute(sql: "UPDATE thread_row SET participants = ? WHERE thread_id = ?",
                           arguments: [list(senders, mine: mine).suffix(3).joined(separator: ", "), thread])
        }
        let rows = try Row.fetchCursor(db, sql: "SELECT thread_id, from_name, from_email, from_json FROM email ORDER BY thread_id, received_at")
        while let r = try rows.next() {
            let t: String = r["thread_id"]
            if t != thread { try flush(); thread = t; senders = [] }
            senders.append(sender(r))
        }
        try flush()
    }

    /// A message's sender for `list`: its name, and its address as written (`from_email` is lowercased, and a server
    /// may tell `Ops@x` from `ops@x`), so the row shows the mailbox a reply goes to.
    static func sender(_ r: Row) -> (name: String?, email: String) {
        let name = (r["from_name"] as String?).flatMap { $0.isEmpty ? nil : $0 }
        let email = (r["from_email"] as String?) ?? ""
        guard let sent = decodeAddresses(r["from_json"]).first?.email, sent.lowercased() == email else { return (name, email) }
        return (name, sent)
    }

    /// The first word of a name, or the whole name when that word is a title such as `Dr.`.
    static func first(_ name: String) -> String {
        guard let w = name.split(separator: " ").first.map(String.init), !w.hasSuffix(".") else { return name }
        return w
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

enum Facts {
    /// Mail facts computed from standard headers (design.md "Lanes"). The same function runs on every device.
    static func isReply(_ e: EmailDTO) -> Bool {
        if let r = e.inReplyTo, !r.isEmpty { return true }
        let s = (e.subject ?? "").lowercased()
        return s.hasPrefix("re:") || s.hasPrefix("re ")
    }
}

private func jsonText<T: Encodable>(_ v: T?) -> String? {
    guard let v, let d = try? JSONEncoder.jmap.encode(v) else { return nil }
    return String(decoding: d, as: UTF8.self)
}

extension Database {
    /// Inserts or updates a message's metadata and its mailbox membership. Returns its thread id. An update
    /// never deletes the row: `INSERT OR REPLACE` would, and its cascade would drop the stored body. `index: false`
    /// leaves a new message out of search for a caller that indexes it with its body in the same transaction.
    @discardableResult
    func upsertEmail(_ e: EmailDTO, index: Bool = true) throws -> String {
        let threadId = e.threadId ?? e.id
        let keywords = (e.keywords ?? [:]).filter(\.value).map(\.key).sorted()
        let from = e.from?.first
        // A message's text never changes (RFC 8621 section 4.1), so only a new one is indexed here, or one whose
        // date moved, since the date is part of its search key.
        let receivedAt = (e.receivedAt ?? Date()).timeIntervalSince1970
        let stored = try Row.fetchOne(cachedStatement(sql: "SELECT rowid, received_at FROM email WHERE id = ?"), arguments: [e.id])
        let isNew = stored == nil
        try execute(
            sql: """
                INSERT INTO email (
                    id, thread_id, blob_id, received_at, sent_at, size, message_id, in_reply_to, refs,
                    from_name, from_email, from_json, to_json, cc_json, bcc_json, reply_to_json,
                    subject, preview, has_attachment, keywords, seen, flagged, draft,
                    list_id, has_list_unsubscribe, precedence, auto_submitted, is_reply, draft_id, list_unsubscribe,
                    importance, importance_reason, key_code, key_code_confidence,
                    login_link, login_link_confidence, login_link_kind, dmarc, category, rollup_id, order_id)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET
                    thread_id = excluded.thread_id,
                    blob_id = excluded.blob_id,
                    received_at = excluded.received_at,
                    sent_at = excluded.sent_at,
                    size = excluded.size,
                    message_id = excluded.message_id,
                    in_reply_to = excluded.in_reply_to,
                    refs = excluded.refs,
                    from_name = excluded.from_name,
                    from_email = excluded.from_email,
                    from_json = excluded.from_json,
                    to_json = excluded.to_json,
                    cc_json = excluded.cc_json,
                    bcc_json = excluded.bcc_json,
                    reply_to_json = excluded.reply_to_json,
                    subject = excluded.subject,
                    preview = excluded.preview,
                    has_attachment = excluded.has_attachment,
                    keywords = excluded.keywords,
                    seen = excluded.seen,
                    flagged = excluded.flagged,
                    draft = excluded.draft,
                    list_id = excluded.list_id,
                    has_list_unsubscribe = excluded.has_list_unsubscribe,
                    precedence = excluded.precedence,
                    auto_submitted = excluded.auto_submitted,
                    is_reply = excluded.is_reply,
                    draft_id = excluded.draft_id,
                    list_unsubscribe = excluded.list_unsubscribe,
                    importance = excluded.importance,
                    importance_reason = excluded.importance_reason,
                    key_code = excluded.key_code,
                    key_code_confidence = excluded.key_code_confidence,
                    login_link = excluded.login_link,
                    login_link_confidence = excluded.login_link_confidence,
                    login_link_kind = excluded.login_link_kind,
                    dmarc = excluded.dmarc,
                    category = excluded.category,
                    rollup_id = excluded.rollup_id,
                    order_id = excluded.order_id
                """,
            arguments: [
                e.id, threadId, e.blobId, receivedAt,
                e.sentAt?.timeIntervalSince1970, e.size ?? 0, e.messageId?.first,
                e.inReplyTo?.joined(separator: " "), e.references?.joined(separator: " "),
                from?.name, from?.email.lowercased(), jsonText(e.from), jsonText(e.to), jsonText(e.cc),
                jsonText(e.bcc), jsonText(e.replyTo),
                e.subject ?? "", e.preview ?? "", e.hasAttachment ?? false, jsonText(keywords) ?? "[]",
                keywords.contains("$seen"), keywords.contains("$flagged"), keywords.contains("$draft"),
                e.listId?.trimmingCharacters(in: .whitespaces), e.listUnsubscribe != nil,
                e.precedence?.trimmingCharacters(in: .whitespaces).lowercased(),
                e.autoSubmitted?.trimmingCharacters(in: .whitespaces).lowercased(),
                Facts.isReply(e), e.draftId?.trimmingCharacters(in: .whitespaces),
                e.listUnsubscribe?.trimmingCharacters(in: .whitespaces),
                e.triage?.importance?.lowercased(), e.triage?.reason, e.triage?.keyCode, e.triage?.keyCodeConfidence,
                e.triage?.loginLink, e.triage?.loginLinkConfidence, e.triage?.loginLinkKind,
                e.authResult?.dmarc?.lowercased(), e.triage?.category?.lowercased(), e.triage?.rollupId?.lowercased(),
                try cacheOrder(e),
            ])
        if isNew {
            if index { try SearchIndex.put(self, key: SearchIndex.key(rowid: lastInsertedRowID, receivedAt: receivedAt), subject: e.subject ?? "",
                                sender: SearchIndex.people(e.from ?? []),
                                recipients: SearchIndex.people((e.to ?? []) + (e.cc ?? []) + (e.bcc ?? [])), body: e.preview ?? "") }
        } else if let stored, SearchIndex.key(rowid: stored["rowid"], receivedAt: stored["received_at"])
                    != SearchIndex.key(rowid: stored["rowid"], receivedAt: receivedAt) {
            try SearchIndex.remove(self, key: SearchIndex.key(rowid: stored["rowid"], receivedAt: stored["received_at"]))
            try indexForSearch(emailId: e.id)
        }
        try setMailboxes(e.id, Set((e.mailboxIds ?? [:]).filter(\.value).keys))
        try learnRecipients(e)
        try noteCalendarEvent(e)
        return threadId
    }

    /// Applies the mutable properties of an Email that were fetched (`EmailDTO.mutableProperties(for:)`). `triage`: the
    /// server's triage was asked for, so a null one clears it. A message that moves into Sent teaches its recipients
    /// (`learned`: the addresses new to `from:known`). Returns its thread id, or nil if it is not stored.
    func updateMutable(_ e: EmailDTO, triage: Bool, learned: inout Set<String>) throws -> String? {
        guard let threadId = try String.fetchOne(cachedStatement(sql: "SELECT thread_id FROM email WHERE id = ?"), arguments: [e.id])
        else { return nil }
        if let keywords = e.keywords { try setKeywords(e.id, Set(keywords.filter(\.value).keys)) }
        if let mailboxIds = e.mailboxIds {
            let next = Set(mailboxIds.filter(\.value).keys)
            var intoSent = false
            if let sent = try mailboxId(role: "sent"), next.contains(sent) { intoSent = !(try mailboxes(e.id)).contains(sent) }
            try setMailboxes(e.id, next)
            if intoSent { learned.formUnion(try learnRecipients(ofStored: e.id)) }
        }
        try noteCalendarEvent(e)
        if triage {
            let t = Self.triageColumns(e.triage)
            try cachedStatement(sql: """
                UPDATE email SET importance = ?, importance_reason = ?, key_code = ?, key_code_confidence = ?,
                    login_link = ?, login_link_confidence = ?, login_link_kind = ?, category = ?, rollup_id = ?, order_id = ? WHERE id = ?
                """)
                .execute(arguments: [t.importance, t.reason, t.keyCode, t.keyCodeConfidence, t.loginLink, t.loginLinkConfidence, t.loginLinkKind, t.category, t.rollupId, try cacheOrder(e), e.id])
        }
        return threadId
    }

    func updateMutable(_ e: EmailDTO, triage: Bool) throws -> String? {
        var learned = Set<String>()
        return try updateMutable(e, triage: triage, learned: &learned)
    }

    /// The columns the server's triage fills, as `upsertEmail` writes them.
    static func triageColumns(_ t: TriageDTO?) -> (importance: String?, reason: String?, keyCode: String?, keyCodeConfidence: String?,
                                                   loginLink: String?, loginLinkConfidence: String?, loginLinkKind: String?, category: String?, rollupId: String?) {
        (t?.importance?.lowercased(), t?.reason, t?.keyCode, t?.keyCodeConfidence, t?.loginLink, t?.loginLinkConfidence, t?.loginLinkKind, t?.category?.lowercased(), t?.rollupId?.lowercased())
    }

    /// True if the stored triage of a message differs from `t`.
    func triageDiffers(_ id: String, _ t: TriageDTO?) throws -> Bool {
        guard let r = try Row.fetchOne(cachedStatement(sql: """
            SELECT importance, importance_reason, key_code, key_code_confidence, login_link, login_link_confidence, login_link_kind, category, rollup_id, order_id
            FROM email WHERE id = ?
            """), arguments: [id]) else { return false }
        let c = Self.triageColumns(t)
        return try (r["importance"] as String?) != c.importance || (r["importance_reason"] as String?) != c.reason
            || (r["key_code"] as String?) != c.keyCode || (r["key_code_confidence"] as String?) != c.keyCodeConfidence
            || (r["login_link"] as String?) != c.loginLink || (r["login_link_confidence"] as String?) != c.loginLinkConfidence
            || (r["login_link_kind"] as String?) != c.loginLinkKind || (r["category"] as String?) != c.category
            || (r["rollup_id"] as String?) != c.rollupId || (r["order_id"] as String?) != t?.order?.id || orderDiffers(t?.order)
    }

    func setKeywords(_ id: String, _ set: Set<String>) throws {
        let list = set.sorted()
        try cachedStatement(sql: "UPDATE email SET keywords = ?, seen = ?, flagged = ?, draft = ? WHERE id = ?")
            .execute(arguments: [jsonText(list), set.contains("$seen"), set.contains("$flagged"), set.contains("$draft"), id])
    }

    func keywords(_ id: String) throws -> Set<String> {
        guard let text = try String.fetchOne(cachedStatement(sql: "SELECT keywords FROM email WHERE id = ?"), arguments: [id])
        else { return [] }
        return Set((try? JSONDecoder().decode([String].self, from: Data(text.utf8))) ?? [])
    }

    func mailboxes(_ id: String) throws -> Set<String> {
        Set(try String.fetchAll(cachedStatement(sql: "SELECT mailbox_id FROM email_mailbox WHERE email_id = ?"), arguments: [id]))
    }

    func setMailboxes(_ id: String, _ set: Set<String>) throws {
        try cachedStatement(sql: "DELETE FROM email_mailbox WHERE email_id = ?").execute(arguments: [id])
        let insert = try cachedStatement(sql: "INSERT INTO email_mailbox (email_id, mailbox_id) VALUES (?, ?)")
        for m in set { try insert.execute(arguments: [id, m]) }
    }

    /// Deletes a message. Returns its thread id, or nil if it was not stored.
    func deleteEmail(_ id: String) throws -> String? {
        let threadId = try String.fetchOne(self, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [id])
        try execute(sql: "DELETE FROM email WHERE id = ?", arguments: [id])
        try execute(sql: "DELETE FROM sent_email WHERE id = ?", arguments: [id])
        return threadId
    }

    func upsertMailbox(_ m: MailboxDTO) throws {
        try execute(
            sql: """
                INSERT OR REPLACE INTO mailbox (id, name, parent_id, role, sort_order, total, unread)
                VALUES (?,?,?,?,?,?,?)
                """,
            arguments: [m.id, m.name, m.parentId, m.role, m.sortOrder ?? 0, m.totalEmails ?? 0, m.unreadEmails ?? 0])
    }

    func upsertIdentity(_ i: IdentityDTO) throws {
        try execute(
            sql: "INSERT OR REPLACE INTO identity (id, name, email, text_signature, html_signature) VALUES (?,?,?,?,?)",
            arguments: [i.id, i.name, i.email, i.textSignature, i.htmlSignature])
    }

    func upsertSubmission(_ s: SubmissionDTO) throws {
        try execute(
            sql: """
                INSERT OR REPLACE INTO submission
                    (id, email_id, thread_id, undo_status, send_at, send_state, send_error, sent_email_id, tracking_state)
                VALUES (?,?,?,?,?,?,?,?,?)
                """,
            arguments: [s.id, s.emailId, s.threadId, s.undoStatus, s.sendAt?.timeIntervalSince1970, s.sendState, s.sendError,
                        s.sentEmailId, s.trackingState])
        try noteTracking(s)
        let mine = try cachedStatement(sql: "INSERT OR IGNORE INTO sent_email (id) VALUES (?)")
        for id in [s.emailId, s.sentEmailId].compactMap({ $0 }) { try mine.execute(arguments: [id]) }
    }

    /// Whether this account sent the message, by its own record of the submission: still true after the message
    /// is filed out of Sent, and after the server retires the submission.
    public func sentHere(_ emailId: String) throws -> Bool {
        try Bool.fetchOne(cachedStatement(sql: "SELECT EXISTS(SELECT 1 FROM sent_email WHERE id = ?)"), arguments: [emailId]) ?? false
    }

    func submission(_ id: String) throws -> SubmissionDTO? {
        try Row.fetchOne(self, sql: "SELECT * FROM submission WHERE id = ?", arguments: [id]).map { r in
            SubmissionDTO(id: r["id"], emailId: r["email_id"], threadId: r["thread_id"], identityId: nil, undoStatus: r["undo_status"],
                          sendAt: (r["send_at"] as Double?).map(Date.init(timeIntervalSince1970:)), sendState: r["send_state"],
                          sendError: r["send_error"], sentEmailId: r["sent_email_id"], trackingState: r["tracking_state"])
        }
    }

    /// The mailboxes a message is in that still exist here: a deletion synced before the message's own change can
    /// leave a row for a mailbox that is gone.
    func liveMailboxes(_ id: String) throws -> Set<String> {
        Set(try String.fetchAll(cachedStatement(sql: """
            SELECT em.mailbox_id FROM email_mailbox em JOIN mailbox m ON m.id = em.mailbox_id WHERE em.email_id = ?
            """), arguments: [id]))
    }

    func mailboxExists(_ id: String) throws -> Bool {
        try Bool.fetchOne(self, sql: "SELECT EXISTS(SELECT 1 FROM mailbox WHERE id = ?)", arguments: [id]) ?? false
    }

    func mailboxId(role: String) throws -> String? {
        try String.fetchOne(self, sql: "SELECT id FROM mailbox WHERE role = ? LIMIT 1", arguments: [role])
    }

    /// Recomputes `thread_row` and `thread_mailbox` for the given threads from their messages, in the
    /// caller's transaction. Every list reads only these two tables.
    func rebuildThreads(_ ids: some Sequence<String>) throws {
        let ids = Set(ids)
        guard !ids.isEmpty else { return }
        let inbox = try mailboxId(role: "inbox")
        let lanes = try compiledLanes(), laneContext = try ruleContext()
        let mine = Set(laneContext.identities)
        for id in ids {
            try cachedStatement(sql: "DELETE FROM thread_mailbox WHERE thread_id = ?").execute(arguments: [id])
            let rows = try Row.fetchAll(
                cachedStatement(sql: """
                    SELECT id, received_at, subject, preview, from_name, from_email, from_json, seen, flagged, draft, has_attachment
                    FROM email WHERE thread_id = ? ORDER BY received_at
                    """),
                arguments: [id])
            guard let summary = ThreadSummary(id: id, messages: rows, mine: mine) else {
                try cachedStatement(sql: "DELETE FROM thread_row WHERE thread_id = ?").execute(arguments: [id])
                continue
            }
            try cachedStatement(sql: """
                    INSERT OR REPLACE INTO thread_row (thread_id, latest_at, subject, preview, participants,
                        message_count, unread_count, flagged, has_draft, has_attachment, answer_id)
                    VALUES (?,?,?,?,?,?,?,?,?,?,?)
                    """).execute(
                arguments: [
                    id, summary.latestAt.timeIntervalSince1970, summary.subject, summary.preview, summary.participants,
                    summary.messageCount, summary.unreadCount, summary.flagged, summary.hasDraft, summary.hasAttachment,
                    summary.answerId,
                ])
            try cachedStatement(sql: """
                    INSERT INTO thread_mailbox (mailbox_id, thread_id, latest_at)
                    SELECT m.mailbox_id, e.thread_id, MAX(e.received_at)
                    FROM email e JOIN list_membership m ON m.email_id = e.id
                    WHERE e.thread_id = ? GROUP BY m.mailbox_id
                    """).execute(
                arguments: [id])
            if let inbox { try placeInLanes(id, inbox: inbox, lanes: lanes, context: laneContext) }
            if summary.flagged {
                try cachedStatement(sql: "INSERT INTO thread_mailbox (mailbox_id, thread_id, latest_at) VALUES (?, ?, ?)")
                    .execute(arguments: [MailboxSelector.starredList, id, summary.latestAt.timeIntervalSince1970])
            }
        }
    }
}
