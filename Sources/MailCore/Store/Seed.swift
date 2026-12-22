import Foundation
import GRDB

/// One synthetic message for a benchmark profile: its metadata and its stored body.
package struct SeedMessage: Sendable {
    package var email: EmailDTO
    package var body: String?
    package var htmlOnly: Bool
    package var attachments: [BodyPartDTO]

    package init(email: EmailDTO, body: String?, htmlOnly: Bool = false, attachments: [BodyPartDTO] = []) {
        self.email = email
        self.body = body
        self.htmlOnly = htmlOnly
        self.attachments = attachments
    }
}

/// Writes sample data through the same upserts and thread rebuilds as sync.
extension MailStore {
    package func seed(mailboxes: [MailboxDTO], identities: [IdentityDTO]) throws {
        try write { db in
            for m in mailboxes { try db.upsertMailbox(m) }
            for i in identities { try db.upsertIdentity(i) }
            // The first is the primary, as the server's settings name one: new mail goes out from it.
            if let first = identities.first { try db.setMeta(Database.primaryIdentityKey, first.email) }
        }
    }

    /// Stores a batch of messages and rebuilds their threads, in one transaction.
    package func seed(_ batch: [SeedMessage], rebuild: Bool = true) throws {
        try write { db in
            var threads = Set<String>()
            // Oldest first and indexed once, with the body: FTS5 writes out what it holds whenever a search key is not
            // higher than the one before (`SearchIndex.key`).
            for m in batch.sorted(by: { ($0.email.receivedAt ?? .distantFuture) < ($1.email.receivedAt ?? .distantFuture) }) {
                threads.insert(try db.upsertEmail(m.email, index: m.body == nil))
                if !m.attachments.isEmpty { try db.storeAttachments(m.email.id, m.attachments, html: nil) }
                if let body = m.body {
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO body (email_id, format, data, fetched_at, parts) VALUES (?, ?, ?, ?, ?)",
                        arguments: [m.email.id, m.htmlOnly ? "html" : "text", BodyCodec.encode(body), Date().timeIntervalSince1970,
                                    StoredBody.currentParts])
                    try db.indexForSearch(emailId: m.email.id)
                }
            }
            if rebuild { try db.rebuildThreads(threads) }
        }
    }

    #if DEBUG
    /// Stores lane definitions before seeding, so the rebuild places threads in them.
    package func setLanesForSeed(_ lanes: [Lane]) throws {
        let text = String(decoding: try JSONEncoder.jmap.encode(lanes), as: UTF8.self)
        try write { db in try db.setMeta(MetaKey.lanes, text) }
    }

    /// Rebuilds every thread (after seeding with `rebuild: false`).
    package func seedRebuildAll() throws {
        try write { db in try db.rebuildThreads(try String.fetchAll(db, sql: "SELECT DISTINCT thread_id FROM email")) }
    }
    #endif

    /// Records sync states as if first sync had finished, so a profile opens straight into delta sync.
    package func seedFinish(states: [String: String]) throws {
        try write { db in
            for (type, state) in states { try db.setMeta(MetaKey.state(type), state) }
        }
        _ = try pool.writeWithoutTransaction { try $0.checkpoint(.truncate) }
    }
}

extension EmailDTO {
    /// A synthetic message's metadata, for benchmark profiles.
    package static func seed(id: String, threadId: String, mailboxIds: [String], keywords: [String], receivedAt: Date,
                            from: EmailAddress, to: [EmailAddress], cc: [EmailAddress] = [], subject: String, preview: String,
                            hasAttachment: Bool = false, messageId: String, inReplyTo: String? = nil, size: Int,
                            listId: String? = nil, listUnsubscribe: String? = nil) -> EmailDTO {
        var e = EmailDTO(id: id)
        e.blobId = "b-\(id)"
        e.threadId = threadId
        e.mailboxIds = Dictionary(uniqueKeysWithValues: mailboxIds.map { ($0, true) })
        e.keywords = Dictionary(uniqueKeysWithValues: keywords.map { ($0, true) })
        e.receivedAt = receivedAt
        e.sentAt = receivedAt
        e.from = [from]
        e.to = to
        e.cc = cc.isEmpty ? nil : cc
        e.subject = subject
        e.preview = preview
        e.hasAttachment = hasAttachment
        e.messageId = [messageId]
        e.inReplyTo = inReplyTo.map { [$0] }
        e.size = size
        e.listId = listId
        e.listUnsubscribe = listUnsubscribe
        return e
    }
}

extension MailboxDTO {
    package static func seed(id: String, name: String, role: String?, sortOrder: Int) -> MailboxDTO {
        MailboxDTO(id: id, name: name, parentId: nil, role: role, sortOrder: sortOrder, totalEmails: nil, unreadEmails: nil)
    }
}

extension IdentityDTO {
    package static func seed(id: String, name: String, email: String) -> IdentityDTO {
        IdentityDTO(id: id, name: name, email: email, textSignature: nil)
    }
}
