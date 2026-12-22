import Foundation
import GRDB

/// A local draft. Lives in `work.sqlite` until the server has it and it is sent or discarded.
public struct Draft: Sendable, Hashable, Identifiable, Codable {
    public var id: String
    public var identityId: String?
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var subject: String
    public var body: String
    public var inReplyTo: String?
    public var references: [String]
    public var updatedAt: Date
    /// The server Email holding the newest confirmed version, if any.
    public var serverEmailId: String?
    /// Increases with every local save.
    public var revision: Int = 0
    /// The revision `serverEmailId` holds. Equal to `revision` when synced.
    public var syncedRevision: Int?
    /// Older server versions to destroy once the newest is confirmed.
    public var staleEmailIds: [String]
    /// Confirmed edits awaiting cleanup, keyed by the old Email id. A discard has no replacement.
    var draftReplacedBy: [String: String]? = nil

    func replacements(for ids: [String]) -> [String: String]? {
        guard let draftReplacedBy else { return nil }
        let keys = Set(ids)
        let matches = draftReplacedBy.filter { keys.contains($0.key) }
        return matches.isEmpty ? nil : matches
    }

    /// The Message-ID of a version whose create was sent but not confirmed.
    public var pendingMessageId: String?
    /// Set once the user discards the draft. A discarded draft only has its server copies removed;
    /// it is never uploaded again and leaves `work.sqlite` when the server has none left.
    public var discarded: Bool? = nil
    /// Files sent with the message by reference to blobs already on the server, such as a forward's attachments.
    public var attachments: [DraftAttachment]? = nil
    /// Composer file IDs stay stable across autosaves and send fingerprints. Each saved MIME
    /// revision gives the same files new part IDs, independent of the original upload's expiry.
    var fileBlobs: [String: String]?
    struct FileRefresh: Codable, Hashable, Sendable {
        let emailId: String
        let files: [DraftAttachment]
    }
    /// A committed create awaiting its attachment IDs. Resume this read before replacing any copy.
    var fileRefresh: FileRefresh?

    mutating func refreshFiles(from emailId: String, files: [DraftAttachment]?) {
        fileRefresh = files.flatMap { $0.isEmpty ? nil : FileRefresh(emailId: emailId, files: $0) }
        if fileRefresh == nil { fileBlobs = nil }
    }

    /// The email this draft forwards.
    public var forwardOf: String? = nil
    /// Formatting over UTF-16 ranges of `body` (design.md "Composing"). Nil: plain text.
    public var format: RichFormat? = nil
    /// Links over UTF-16 ranges of `body`.
    public var links: [LinkSpan]? = nil
    /// Blind copies: sent to, and named only in the sender's copy.
    public var bcc: [EmailAddress]? = nil
    /// The email this draft replies to, and whether it was started as Reply All. Kept on this device only, so a
    /// started reply comes back for the same message and mode; nil for drafts that came from the server.
    public var replyOf: String? = nil
    public var replyAll: Bool? = nil
    /// Whether the send asks the server to track opens, where it can (design.md "Send and open tracking"). Only an explicit true opts in.
    public var track: Bool? = nil
    /// Stable across members editing separate versions of one shared server draft.
    public var sharedDraftKey: String? = nil
    public var versionFamily: String { sharedDraftKey ?? id.replacingOccurrences(of: "-", with: "").lowercased() }
    /// Server Emails of this draft that an unknown or held send, since replaced by Send Again, may have delivered.
    /// Kept apart from the intents, so the record outlives the send that replaced it: never destroyed.
    public var deliveredMaybe: [String]? = nil
    /// Ids of unknown or held sends of this draft, since replaced by Send Again, whose submission the server never
    /// confirmed, newest first. With `outbound` a send names them as `idempotencyAliases`, so one of them that did
    /// land is answered with its own submission instead of sending again.
    public var lostSendKeys: [String]? = nil
    /// The content each of `lostSendKeys` carried (`contentFingerprint`): a key is named as an alias only by a send of
    /// that same content, so an edited draft goes as a new message and is never answered with the lost one.
    public var lostSendContent: [String: String]? = nil
    /// When the create of `pendingMessageId` went out.
    public var pendingSince: Date? = nil
    /// Creates whose answer was lost, by Message-ID, with when each went out. Kept after the Drafts lookup resolves
    /// them: another device may have sent the copy that landed, so a send looks for each through the whole account
    /// before it goes (`AccountContext.send`).
    public var lostCreates: [String: Date]? = nil
    /// Older versions that left Drafts some other way than this device's cleanup (removed, sent or filed elsewhere):
    /// the next send that checks holds for review.
    public var versionsGone: [String]? = nil
    /// The revision the user chose Send Now for on an unknown or held send, while that send waits for the server: it
    /// goes out at the next sync without the checks the user overrode. Edited since, it is checked again.
    public var overrideRevision: Int? = nil

    public init(id: String = UUID().uuidString.lowercased(), identityId: String? = nil, to: [EmailAddress] = [],
                cc: [EmailAddress] = [], subject: String = "", body: String = "", inReplyTo: String? = nil,
                references: [String] = []) {
        self.id = id
        self.identityId = identityId
        self.to = to
        self.cc = cc
        self.subject = subject
        self.body = body
        self.inReplyTo = inReplyTo
        self.references = references
        self.updatedAt = Date()
        self.staleEmailIds = []
    }

    public var isSynced: Bool { serverEmailId != nil && syncedRevision == revision && fileRefresh == nil }
    /// Everyone the message goes to.
    public var hasRecipients: Bool { !to.isEmpty || !cc.isEmpty || !(bcc ?? []).isEmpty }
    /// What the user wrote is the same: identity, recipients, subject, text, threading and tracking choice.
    func sameContent(as o: Draft) -> Bool {
        identityId == o.identityId && to == o.to && cc == o.cc && (bcc ?? []) == (o.bcc ?? []) && subject == o.subject && body == o.body
            && inReplyTo == o.inReplyTo && references == o.references && (attachments ?? []) == (o.attachments ?? [])
            && (format ?? RichFormat()) == (o.format ?? RichFormat()) && (links ?? []) == (o.links ?? [])
            && track == o.track
    }
    public var isDiscarded: Bool { discarded == true }

    /// A stable digest of what `sameContent` compares (FNV-1a over its sorted-key JSON): equal for the same message.
    var contentFingerprint: String {
        struct Content: Encodable {
            var identityId: String?
            var to: [EmailAddress]
            var cc: [EmailAddress]
            var bcc: [EmailAddress]
            var subject: String
            var body: String
            var inReplyTo: String?
            var references: [String]
            var attachments: [DraftAttachment]
            var format: RichFormat
            var links: [LinkSpan]
            var track: Bool?
        }
        let c = Content(identityId: identityId, to: to, cc: cc, bcc: bcc ?? [], subject: subject, body: body, inReplyTo: inReplyTo,
                        references: references, attachments: attachments ?? [], format: format ?? RichFormat(), links: links ?? [],
                        track: track)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in (try? encoder.encode(c)) ?? Data() {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}

/// A file a draft sends by reference to a blob on the server (RFC 8621 section 4.6, `attachments` in `Email/set`).
public struct DraftAttachment: Sendable, Hashable, Codable {
    public var blobId: String
    public var name: String
    public var type: String
    public var size: Int

    public init(blobId: String, name: String, type: String, size: Int) {
        self.blobId = blobId
        self.name = name
        self.type = type
        self.size = size
    }
}

/// What the user sees for a send (design.md "Sending").
public enum SendState: String, Sendable, Codable {
    /// Sent while the server could not be reached: nothing has gone out. It goes out once, at the next sync that
    /// reaches the server. `emailId` is empty until then.
    case queued
    /// Recorded, request not yet answered.
    case sending
    /// The server created the submission. A server with the outbound extension then reports whether it was
    /// sent: until then the intent and its draft stay.
    case submitted
    /// The server refused it. Edit and resend.
    case failed
    /// The request was lost or timed out. Never retried automatically.
    case unknown
    /// Restored with this device from a backup. Waits for review.
    case held
}

public struct SendIntent: Sendable, Hashable, Identifiable {
    public var id: String
    public var draftId: String
    public var emailId: String
    public var state: SendState
    public var submissionId: String?
    public var error: String?
    public var createdAt: Date
    /// The draft revision the submission carried. Text saved after it was not sent.
    public var sentRevision: Int? = nil
    /// Scheduled delivery time (`HOLDUNTIL`), persisted across offline queuing.
    public var sendAt: Date? = nil
    /// Follow-up reminder time armed automatically once submission succeeds.
    public var remindIfNoReply: Date? = nil

    public init(id: String, draftId: String, emailId: String, state: SendState, submissionId: String? = nil,
                error: String? = nil, createdAt: Date, sentRevision: Int? = nil,
                sendAt: Date? = nil, remindIfNoReply: Date? = nil) {
        self.id = id
        self.draftId = draftId
        self.emailId = emailId
        self.state = state
        self.submissionId = submissionId
        self.error = error
        self.createdAt = createdAt
        self.sentRevision = sentRevision
        self.sendAt = sendAt
        self.remindIfNoReply = remindIfNoReply
    }
}

/// `work.sqlite`: work that exists only on this device. Included in device backups. An item leaves only
/// after the server's acknowledgement is recorded (design.md "Durable local work").
public final class WorkStore: Sendable {
    /// A queue in rollback-journal mode: small, rarely written, and with no WAL file beside it in the
    /// backed-up folder.
    public let pool: DatabaseQueue

    public init(path: String) throws {
        pool = try DatabaseQueue(path: path)
        var m = DatabaseMigrator()
        m.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE draft (id TEXT PRIMARY KEY, json TEXT NOT NULL, updated_at REAL NOT NULL);
                CREATE TABLE send_intent (
                    id TEXT PRIMARY KEY, draft_id TEXT NOT NULL, email_id TEXT NOT NULL, state TEXT NOT NULL,
                    submission_id TEXT, error TEXT, created_at REAL NOT NULL);
                """)
        }
        m.registerMigration("v2") { db in
            // Drafts that were sent or discarded. A late save from a closing composer is ignored.
            try db.execute(sql: "CREATE TABLE draft_tombstone (id TEXT PRIMARY KEY, reason TEXT NOT NULL, at REAL NOT NULL)")
        }
        m.registerMigration("v3") { db in
            // A submitted send waits for the server's verdict, then keeps only text saved after this revision.
            try db.execute(sql: "ALTER TABLE send_intent ADD COLUMN sent_revision INTEGER")
        }
        Self.registerCalendarChanges(&m)
        m.registerMigration("collaboration.outbox") { db in
            try db.execute(sql: """
                CREATE TABLE note_outbox (id TEXT PRIMARY KEY NOT NULL, account TEXT NOT NULL,
                    member TEXT NOT NULL, thread_id TEXT NOT NULL, json BLOB NOT NULL,
                    failed INTEGER NOT NULL DEFAULT 0)
                """)
        }
        m.registerMigration("send.scheduled") { db in
            try db.execute(sql: """
                ALTER TABLE send_intent ADD COLUMN send_at REAL;
                ALTER TABLE send_intent ADD COLUMN remind_if_no_reply REAL;
                """)
        }
        try m.migrate(pool)
    }

    public func drafts() throws -> [Draft] {
        try pool.read { db in
            try String.fetchAll(db, sql: "SELECT json FROM draft ORDER BY updated_at DESC").compactMap(Self.decode)
        }
    }

    public func draft(_ id: String) throws -> Draft? {
        try pool.read { db in
            try String.fetchOne(db, sql: "SELECT json FROM draft WHERE id = ?", arguments: [id]).flatMap(Self.decode)
        }
    }

    public func intents() throws -> [SendIntent] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM send_intent ORDER BY created_at").map(Self.intent)
        }
    }

    func save(_ d: Draft) throws {
        try pool.write { db in try Self.write(d, db) }
    }

    /// Reads the newest stored version and changes it in one transaction, so bookkeeping from a
    /// request never overwrites text typed while the request was out. Returns nil if it is gone.
    @discardableResult
    func mutate(_ id: String, _ change: (inout Draft) -> Void) throws -> Draft? {
        try pool.write { db in
            guard var d = try String.fetchOne(db, sql: "SELECT json FROM draft WHERE id = ?", arguments: [id]).flatMap(Self.decode) else {
                return nil
            }
            change(&d)
            try Self.write(d, db)
            return d
        }
    }

    /// Saves the composer's text. Server bookkeeping stays as stored. A sent or discarded draft is not
    /// brought back: returns false and writes nothing.
    func saveText(_ draft: Draft) throws -> Bool {
        try pool.write { db in
            if try Bool.fetchOne(db, sql: "SELECT 1 FROM draft_tombstone WHERE id = ?", arguments: [draft.id]) == true { return false }
            var d = draft
            if let existing = try String.fetchOne(db, sql: "SELECT json FROM draft WHERE id = ?", arguments: [draft.id]).flatMap(Self.decode) {
                if existing.isDiscarded { return false }
                // The same text again is not a new revision (a close or a send saves what is already stored).
                if existing.sameContent(as: draft) { return true }
                d.serverEmailId = existing.serverEmailId
                d.fileBlobs = existing.fileBlobs
                d.fileRefresh = existing.fileRefresh
                if existing.isSynced, existing.fileBlobs == nil, let emailId = existing.serverEmailId {
                    // A revision saved by a build that still referenced uploads or an earlier Email.
                    d.refreshFiles(from: emailId, files: existing.attachments)
                }
                d.sharedDraftKey = existing.sharedDraftKey
                d.syncedRevision = existing.syncedRevision
                d.revision = existing.revision + 1
                d.staleEmailIds = existing.staleEmailIds
                d.draftReplacedBy = existing.draftReplacedBy
                d.pendingMessageId = existing.pendingMessageId
                d.pendingSince = existing.pendingSince
                d.lostCreates = existing.lostCreates
                d.versionsGone = existing.versionsGone
                d.overrideRevision = existing.overrideRevision
                d.discarded = existing.discarded
                d.deliveredMaybe = existing.deliveredMaybe
                // Kept for a send of the same content: each key names the content it carried.
                d.lostSendKeys = existing.lostSendKeys
                d.lostSendContent = existing.lostSendContent
                d.forwardOf = d.forwardOf ?? existing.forwardOf
                d.replyOf = d.replyOf ?? existing.replyOf
                d.replyAll = d.replyAll ?? existing.replyAll
            }
            d.updatedAt = Date()
            try Self.write(d, db)
            return true
        }
    }

    /// Called only on confirmed cancellation. A plain JMAP send already retired its local ID.
    /// Keep that tombstone so a late save from the original composer stays harmless.
    func reopenCanceled(_ sent: Draft, emailId: String, submissionId: String, filed: Bool) throws -> Draft {
        try pool.write { db in
            let existing = try Self.draft(sent.id, db)
            var draft = existing ?? Self.unsynced(sent)
            if existing == nil {
                draft.sharedDraftKey = sent.sharedDraftKey
                draft.refreshFiles(from: emailId, files: sent.attachments)
                draft.serverEmailId = filed ? emailId : nil
                draft.syncedRevision = filed ? draft.revision : nil
            } else if !filed, draft.serverEmailId == emailId {
                // The cancel succeeded but the move failed. Never send a non-draft Email.
                draft.serverEmailId = nil
                draft.syncedRevision = nil
            }
            draft.updatedAt = Date()
            try Self.write(draft, db)
            try db.execute(sql: "DELETE FROM send_intent WHERE submission_id = ? AND draft_id = ?", arguments: [submissionId, sent.id])
            return draft
        }
    }

    /// Removes a draft for good, with its send intents, and leaves a tombstone so a late save cannot bring it
    /// back. `sentRevision`: the revision a send submitted. Text saved after it was never sent, so it is kept
    /// as a new local draft (returned) with no server copy; the sent Email is not touched.
    @discardableResult
    func finish(_ id: String, reason: String, sentRevision: Int? = nil) throws -> Draft? {
        try pool.write { db in
            var kept: Draft?
            let stored = try Self.draft(id, db)
            if let sentRevision, let stored, stored.revision > sentRevision, !stored.isDiscarded {
                let copy = Self.unsynced(stored)
                try Self.write(copy, db)
                kept = copy
            }
            // Older versions not yet destroyed outlive the draft, in a discarded record of their own that the next sync
            // finishes (`reconcileDrafts`), checking each against Drafts and submissions as before.
            if let stored, !stored.isDiscarded {
                let delivered = try Self.deliveredMaybe(id, db)
                let left = stored.staleEmailIds.filter { !delivered.contains($0) && $0 != stored.serverEmailId }
                if !left.isEmpty {
                    var cleanup = Draft(identityId: stored.identityId)
                    cleanup.discarded = true
                    cleanup.staleEmailIds = left
                    cleanup.draftReplacedBy = stored.replacements(for: left)
                    try Self.write(cleanup, db)
                }
            }
            try Self.remove(id, reason: reason, db)
            return kept
        }
    }

    private static func draft(_ id: String, _ db: Database) throws -> Draft? {
        try String.fetchOne(db, sql: "SELECT json FROM draft WHERE id = ?", arguments: [id]).flatMap(decode)
    }

    /// The draft as a new local draft with no server copy: its next save uploads it afresh, under a new Message-ID.
    private static func unsynced(_ d: Draft) -> Draft {
        var copy = d
        copy.id = UUID().uuidString.lowercased()
        copy.serverEmailId = nil
        copy.sharedDraftKey = nil
        copy.syncedRevision = nil
        copy.staleEmailIds = []
        copy.draftReplacedBy = nil
        copy.pendingMessageId = nil
        copy.pendingSince = nil
        copy.lostCreates = nil
        copy.versionsGone = nil
        copy.overrideRevision = nil
        // A new draft: its send must not be taken for one of the old one's.
        copy.lostSendKeys = nil
        copy.lostSendContent = nil
        return copy
    }

    /// Deletes a draft and every intent to send it, and leaves its tombstone.
    private static func remove(_ id: String, reason: String, _ db: Database) throws {
        try db.execute(sql: "DELETE FROM draft WHERE id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM send_intent WHERE draft_id = ?", arguments: [id])
        try db.execute(sql: "INSERT OR REPLACE INTO draft_tombstone (id, reason, at) VALUES (?, ?, ?)",
                       arguments: [id, reason, Date().timeIntervalSince1970])
        try db.execute(sql: "DELETE FROM draft_tombstone WHERE at < ?", arguments: [Date().timeIntervalSince1970 - 30 * 86400])
    }

    /// Server Emails of this draft that a send may have delivered: those of its unknown or held intents, and those of
    /// one Send Again replaced. On a standard server a delivered Email is the Sent copy, so it is never destroyed as
    /// an older version.
    func deliveredMaybe(_ draftId: String) throws -> Set<String> {
        try pool.read { db in try Self.deliveredMaybe(draftId, db) }
    }

    private static func deliveredMaybe(_ draftId: String, _ db: Database) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: """
            SELECT email_id FROM send_intent WHERE draft_id = ? AND state IN ('unknown', 'held') AND email_id != ''
            """, arguments: [draftId])).union(try draft(draftId, db)?.deliveredMaybe ?? [])
    }

    /// Marks a draft discarded and drops its intents, in one transaction. Its server copy is queued for removal,
    /// except one a send may have delivered. Refused while a send of it is out with the server. Nil if it is gone.
    func discard(_ id: String) throws -> Draft? {
        try pool.write { db in
            let out = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM send_intent WHERE draft_id = ? AND state IN ('sending', 'submitted')",
                                       arguments: [id]) ?? 0
            guard out == 0 else { throw SendError.alreadySending }
            guard var d = try Self.draft(id, db) else { return nil }
            let delivered = try Self.deliveredMaybe(id, db)
            d.discarded = true
            if let current = d.serverEmailId, !delivered.contains(current) { d.staleEmailIds.append(current) }
            d.staleEmailIds.removeAll { delivered.contains($0) }
            d.draftReplacedBy = d.replacements(for: d.staleEmailIds)
            d.serverEmailId = nil
            try Self.write(d, db)
            try db.execute(sql: "DELETE FROM send_intent WHERE draft_id = ?", arguments: [id])
            return d
        }
    }

    /// The user chose to keep the draft of an unknown or held send. Its server Email may be the delivered message,
    /// so the draft goes on as a new local draft that knows nothing of it (returned), and the intent leaves. A failed
    /// intent only leaves: its Email is still a draft. Refused for a send that is waiting or out.
    @discardableResult
    func keepAsDraft(_ intentId: String) throws -> Draft? {
        try pool.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM send_intent WHERE id = ?", arguments: [intentId]) else { return nil }
            let i = Self.intent(row)
            switch i.state {
            case .failed:
                try db.execute(sql: "DELETE FROM send_intent WHERE id = ?", arguments: [intentId])
                return try Self.draft(i.draftId, db)
            case .unknown, .held:
                guard let stored = try Self.draft(i.draftId, db) else {
                    try db.execute(sql: "DELETE FROM send_intent WHERE id = ?", arguments: [intentId])
                    return nil
                }
                let delivered = try Self.deliveredMaybe(i.draftId, db)
                var copy = Self.unsynced(stored)
                // Versions no send submitted are plain drafts: they still go.
                copy.staleEmailIds = (stored.staleEmailIds + [stored.serverEmailId].compactMap { $0 }).filter { !delivered.contains($0) }
                copy.draftReplacedBy = stored.replacements(for: copy.staleEmailIds)
                try Self.write(copy, db)
                try Self.remove(i.draftId, reason: "kept", db)
                return copy
            case .queued, .sending, .submitted:
                throw SendError.alreadySending
            }
        }
    }

    func wasSent(_ draftId: String) throws -> Bool {
        try pool.read { db in
            try Bool.fetchOne(db, sql: "SELECT 1 FROM draft_tombstone WHERE id = ? AND reason = 'sent'", arguments: [draftId]) == true
        }
    }

    func isFinished(_ id: String) throws -> Bool {
        try pool.read { db in try Bool.fetchOne(db, sql: "SELECT 1 FROM draft_tombstone WHERE id = ?", arguments: [id]) == true }
    }

    private static func write(_ d: Draft, _ db: Database) throws {
        let data = try JSONEncoder.jmap.encode(d)
        try db.execute(
            sql: "INSERT OR REPLACE INTO draft (id, json, updated_at) VALUES (?, ?, ?)",
            arguments: [d.id, String(decoding: data, as: UTF8.self), d.updatedAt.timeIntervalSince1970])
    }

    /// Records a new intent. `replacing` names an earlier intent the user chose to send again, or a waiting one now
    /// going out: it leaves in the same transaction, so it stays on screen until the new one is on record. Returns
    /// false, recording nothing, when that intent is gone: the user took it back meanwhile. A failed send of the same
    /// draft leaves too: a draft has one current intent.
    @discardableResult
    func insert(_ i: SendIntent, replacing old: String? = nil) throws -> Bool {
        try pool.write { db in
            if let old {
                let replaced = try Row.fetchOne(db, sql: "SELECT * FROM send_intent WHERE id = ?", arguments: [old]).map(Self.intent)
                guard let replaced else { return false }
                try db.execute(sql: "DELETE FROM send_intent WHERE id = ?", arguments: [old])
                // The Email of an unknown or held send may have been delivered: the draft keeps that record.
                if replaced.state == .unknown || replaced.state == .held, var d = try Self.draft(replaced.draftId, db) {
                    if !replaced.emailId.isEmpty, !(d.deliveredMaybe ?? []).contains(replaced.emailId) {
                        d.deliveredMaybe = (d.deliveredMaybe ?? []) + [replaced.emailId]
                    }
                    // No submission on record: the request may have landed under its id (`lostSendKeys`).
                    if replaced.submissionId == nil, replaced.id != i.id {
                        let keys = Array(([replaced.id] + (d.lostSendKeys ?? []).filter { $0 != replaced.id }).prefix(4))
                        var content = (d.lostSendContent ?? [:]).filter { keys.contains($0.key) }
                        // What it carried is known only while the draft is still the revision it sent.
                        if let sent = replaced.sentRevision, sent == d.revision { content[replaced.id] = d.contentFingerprint }
                        d.lostSendKeys = keys
                        d.lostSendContent = content.isEmpty ? nil : content
                    }
                    try Self.write(d, db)
                }
            }
            try db.execute(sql: "DELETE FROM send_intent WHERE draft_id = ? AND state = 'failed'", arguments: [i.draftId])
            try db.execute(
                sql: """
                    INSERT INTO send_intent
                        (id, draft_id, email_id, state, submission_id, error, created_at, sent_revision, send_at, remind_if_no_reply)
                    VALUES (?,?,?,?,?,?,?,?,?,?)
                    """,
                arguments: [i.id, i.draftId, i.emailId, i.state.rawValue, i.submissionId, i.error,
                            i.createdAt.timeIntervalSince1970, i.sentRevision,
                            i.sendAt?.timeIntervalSince1970, i.remindIfNoReply?.timeIntervalSince1970])
            return true
        }
    }

    /// Takes a waiting send back, so its draft can be edited. False when it has already started going out.
    func withdraw(_ id: String) throws -> Bool {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM send_intent WHERE id = ? AND state = 'queued'", arguments: [id])
            return db.changesCount > 0
        }
    }

    func update(_ id: String, state: SendState, submissionId: String? = nil, error: String? = nil) throws {
        try pool.write { db in
            try db.execute(
                sql: "UPDATE send_intent SET state = ?, submission_id = COALESCE(?, submission_id), error = ? WHERE id = ?",
                arguments: [state.rawValue, submissionId, error, id])
        }
    }

    func deleteIntent(_ id: String) throws {
        try pool.write { db in try db.execute(sql: "DELETE FROM send_intent WHERE id = ?", arguments: [id]) }
    }

    func installId() throws -> String? {
        try pool.read { db in try db.meta("install_id") }
    }

    /// After a launch, an intent still `sending` was cut off mid-request: its outcome is unknown. A `submitted`
    /// one waits for the next sync, which finishes it (`settleSends`), and a `queued` one goes out then.
    /// After a device restore, every failed, unknown or waiting intent is held for review: the device the backup came
    /// from may have sent a waiting one since. Returns how many were held.
    func recover(restored: Bool) throws -> Int {
        try pool.write { db in
            try db.execute(sql: "UPDATE send_intent SET state = 'unknown' WHERE state = 'sending'")
            guard restored else { return 0 }
            try db.execute(sql: "UPDATE send_intent SET state = 'held' WHERE state IN ('unknown', 'failed', 'queued')")
            return db.changesCount
        }
    }

    func setInstallId(_ id: String) throws {
        try pool.write { db in try db.setMeta("install_id", id) }
    }

    /// The server account this work belongs to, kept here too so a restored backup (with no mail.sqlite) still
    /// knows it (`AccountContext.recordServerAccount`).
    func serverAccountId() throws -> String? {
        try pool.read { db in try db.meta(MetaKey.serverAccountId) }
    }

    func setServerAccountId(_ id: String) throws {
        try pool.write { db in try db.setMeta(MetaKey.serverAccountId, id) }
    }

    private static func decode(_ json: String) -> Draft? {
        try? JSONDecoder.jmap.decode(Draft.self, from: Data(json.utf8))
    }

    private static func intent(_ r: Row) -> SendIntent {
        SendIntent(
            id: r["id"], draftId: r["draft_id"], emailId: r["email_id"],
            state: SendState(rawValue: r["state"]) ?? .unknown, submissionId: r["submission_id"],
            error: r["error"], createdAt: Date(timeIntervalSince1970: r["created_at"]), sentRevision: r["sent_revision"],
            sendAt: (r["send_at"] as Double?).map(Date.init(timeIntervalSince1970:)),
            remindIfNoReply: (r["remind_if_no_reply"] as Double?).map(Date.init(timeIntervalSince1970:)))
    }
}
