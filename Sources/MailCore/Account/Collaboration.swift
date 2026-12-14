import Foundation
import GRDB

/// Internal notes are never Email body parts or drafts. Pending and failed are device-local states.
public struct CollaborationNote: Identifiable, Codable, Sendable, Equatable {
    public let id, body, author: String
    public let mentions: [String]
    public let at: Int64
    public internal(set) var pending = false
    public internal(set) var failed = false

    enum CodingKeys: String, CodingKey { case id, body, author, mentions, at }
}

public struct CollaborationThread: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let unseenByAnyone, needsYou: Bool
    public let latestMentionId: String?
    public internal(set) var notes: [CollaborationNote]
    public internal(set) var replyBy: String?
    public internal(set) var draftBy: String?
    public internal(set) var hasOlderNotes: Bool?

    /// Notes are append-only. Keep explicitly loaded pages while they overlap the new head.
    /// A gap (a whole page of arrivals while away) starts back at the latest page.
    fileprivate mutating func keepHistory(_ cached: CollaborationThread?, expanding: Bool) {
        guard hasOlderNotes == true, let cached, expanding || cached.notes.count > notes.count,
              let first = notes.first, let overlap = cached.notes.firstIndex(where: { $0.id == first.id }) else { return }
        notes.insert(contentsOf: cached.notes[..<overlap], at: 0)
        hasOlderNotes = cached.hasOlderNotes
    }
}

public struct CollaborationSnapshot: Sendable {
    public let threads: [String: CollaborationThread]
    public let members: [String]
}

private struct CollaborationPage: Decodable {
    let accountId, memberId: String
    let members: [String]
    let list: [CollaborationThread]
    let notFound: [String]
}

extension Database {
    /// Email/changes invalidates the thread even if only a note or another member's read state changed.
    func invalidateCollaboration(_ threads: Set<String>) throws {
        for id in threads {
            try cachedStatement(sql: "UPDATE collaboration SET dirty = 1 WHERE thread_id = ?")
                .execute(arguments: [id])
            try cachedStatement(sql: """
                DELETE FROM collaboration WHERE thread_id = ? AND NOT EXISTS (SELECT 1 FROM thread_row WHERE thread_id = ?)
                """).execute(arguments: [id, id])
        }
    }

    func collaborationThread(_ thread: String) throws -> CollaborationThread? {
        try Data.fetchOne(cachedStatement(sql: "SELECT json FROM collaboration WHERE thread_id = ?"), arguments: [thread])
            .map { try JSONDecoder.jmap.decode(CollaborationThread.self, from: $0) }
    }

    fileprivate func collaborationMembers() throws -> [String] {
        guard let json = try meta("collaboration.members") else { return [] }
        return try JSONDecoder.jmap.decode([String].self, from: Data(json.utf8))
    }

    fileprivate func missingCollaboration(_ ids: Set<String>) throws -> [String] {
        let clean = try cachedStatement(sql: "SELECT 1 FROM collaboration WHERE thread_id = ? AND dirty = 0")
        return try ids.filter { try Bool.fetchOne(clean, arguments: [$0]) != true }.sorted()
    }
}

private extension WorkStore {
    func pendingNotes(account: String, member: String) throws -> [(thread: String, note: CollaborationNote)] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT thread_id, json, failed FROM note_outbox WHERE account = ? AND member = ? ORDER BY rowid
                """, arguments: [account, member]).map { row in
                var note = try JSONDecoder.jmap.decode(CollaborationNote.self, from: row["json"])
                note.failed = row["failed"]
                note.pending = !note.failed
                return (row["thread_id"], note)
            }
        }
    }

    func setNoteFailed(_ failed: Bool, account: String, member: String, id: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE note_outbox SET failed = ? WHERE account = ? AND member = ? AND id = ?",
                           arguments: [failed, account, member, id])
        }
    }

    func removeNote(account: String, member: String, id: String, failed: Bool) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM note_outbox WHERE account = ? AND member = ? AND id = ? AND failed = ?",
                           arguments: [account, member, id, failed])
        }
    }
}

extension AccountContext {
    /// Local-only read. Subscribe the list and open reader to the next background refresh.
    public func collaborationSnapshot(threadIds: Set<String>) throws -> CollaborationSnapshot {
        guard !closed, !Task.isCancelled, let account = client.sharedAccountId,
              let member = mailboxAccess().collaborationMemberId else { throw SendError.permissionDenied }
        let added = threadIds.subtracting(collaborationThreads)
        collaborationThreads = threadIds
        let (members, missing, rows) = try mail.read { db in
            var rows = [String: CollaborationThread]()
            for id in threadIds { rows[id] = try db.collaborationThread(id) }
            return (try db.collaborationMembers(), try db.missingCollaboration(added), rows)
        }
        if !missing.isEmpty { requestSyncIfAwake() }
        var threads = rows
        for (id, note) in try work.pendingNotes(account: account, member: member) where threadIds.contains(id) {
            let empty = CollaborationThread(id: id, unseenByAnyone: false, needsYou: false, latestMentionId: nil, notes: [])
            threads[id, default: empty].notes.append(note)
        }
        return CollaborationSnapshot(threads: threads, members: members)
    }

    /// This UUID is also the server idempotency key. Never replace it after an interrupted response.
    public func postNote(threadId: String, body: String, mentions: [String]) throws {
        let access = mailboxAccess()
        guard !closed, access.canPostNote, let member = access.collaborationMemberId,
              let account = client.sharedAccountId, try work.serverAccountId() == account else {
            throw SendError.permissionDenied
        }
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let tags = Set(mentions)
        guard !text.isEmpty, text.utf8.count <= 4096, tags.count <= 16,
              try mail.read({ db in
                  try tags.isSubset(of: db.collaborationMembers()) &&
                      Bool.fetchOne(db, sql: "SELECT 1 FROM thread_row WHERE thread_id = ?", arguments: [threadId]) == true
              }) else { throw JMAPError.method(type: "invalidArguments", description: "Check the note and its mentions.") }
        let note = CollaborationNote(id: UUID().uuidString, body: text, author: "member:" + member,
                                     mentions: tags.sorted(), at: Int64(Date().timeIntervalSince1970 * 1000))
        try work.pool.write { db in
            try db.execute(sql: "INSERT INTO note_outbox (id, account, member, thread_id, json) VALUES (?, ?, ?, ?, ?)",
                           arguments: [note.id, account, member, threadId, try JSONEncoder.jmap.encode(note)])
        }
        emit(.collaborationChanged)
        requestSyncIfAwake()
    }

    public func retryNote(_ note: CollaborationNote) throws {
        let access = mailboxAccess()
        guard !closed, note.failed, access.canPostNote, let member = access.collaborationMemberId,
              let account = client.sharedAccountId else { throw SendError.permissionDenied }
        try work.setNoteFailed(false, account: account, member: member, id: note.id)
        emit(.collaborationChanged)
        requestSyncIfAwake()
    }

    public func discardNote(_ note: CollaborationNote) throws {
        guard !closed, note.failed, let member = mailboxAccess().collaborationMemberId,
              let account = client.sharedAccountId else { throw SendError.permissionDenied }
        try work.removeNote(account: account, member: member, id: note.id, failed: true)
        emit(.collaborationChanged)
    }

    /// The cursor always names the oldest server note, never a locally queued one.
    public func loadOlderNotes(threadId: String) async throws {
        guard !closed, let thread = try mail.read({ try $0.collaborationThread(threadId) }),
              thread.hasOlderNotes == true, let first = thread.notes.first, loadingNoteHistory.insert(threadId).inserted else { return }
        defer { loadingNoteHistory.remove(threadId) }
        _ = try await loadCollaboration([threadId], before: first.id)
        emit(.collaborationChanged)
    }

    /// Only the sync slot (or its suspend flush) sends notes. A permanent refusal leaves the original text
    /// available on this device. Nothing in this queue can be sent as external mail.
    func flushCollaborationNotes() async throws {
        let access = mailboxAccess()
        guard !closed, let account = client.sharedAccountId, let member = access.collaborationMemberId else { return }
        for (thread, note) in try work.pendingNotes(account: account, member: member) where note.pending {
            guard !closed, !Task.isCancelled else { return }
            do {
                guard access.canPostNote else { throw JMAPError.method(type: "forbidden", description: nil) }
                var b = RequestBuilder()
                b.requireCollaboration(member: member)
                let call = b.add("Collaboration/set", [
                    "accountId": .string(account), "create": ["note": [
                        "threadId": .string(thread), "body": .string(note.body),
                        "mentions": .strings(note.mentions), "clientId": .string(note.id)
                    ]]
                ])
                let reply = try await client.call(b).result(call)
                guard reply["accountId"]?.string == account else { throw JMAPError.badResponse("Wrong note account") }
                if let type = reply["notCreated"]?["note"]?["type"]?.string {
                    throw JMAPError.method(type: type, description: nil)
                }
                guard reply["created"]?["note"]?["id"]?.string != nil else { throw JMAPError.badResponse("Missing note ID") }
            } catch let JMAPError.method(type, _) {
                if Self.retryableSetErrors.contains(type) { throw JMAPError.busy(retryAfter: nil) }
                guard !closed else { return }
                try work.setNoteFailed(true, account: account, member: member, id: note.id)
                emit(.collaborationChanged)
                continue
            }
            guard !closed else { return }
            // Fetch before retiring the work record. A crash here can repeat the same clientId only.
            _ = try await loadCollaboration([thread])
            guard !closed else { return }
            try work.removeNote(account: account, member: member, id: note.id, failed: false)
            emit(.collaborationChanged)
        }
    }

    /// Fetch only missing or invalidated rows. The first page also feeds a pin before the user visits the share.
    func refreshCollaboration() async throws {
        guard !closed, mailboxAccess().collaborationMemberId != nil else { return }
        let ids = try mail.read { db in
            var wanted = collaborationThreads
            if let inbox = try db.mailboxId(role: "inbox") {
                wanted.formUnion(try String.fetchAll(db, sql: """
                    SELECT thread_id FROM thread_mailbox WHERE mailbox_id = ? ORDER BY latest_at DESC, thread_id DESC LIMIT 100
                    """, arguments: [inbox]))
            }
            return try db.missingCollaboration(wanted)
        }
        guard !ids.isEmpty else { return }
        _ = try await loadCollaboration(ids)
        emit(.collaborationChanged)
    }

    /// Used both by the cache refresh and by guarded dismissals. Validate the member as well as the mailbox.
    func loadCollaboration(_ ids: [String], before: String? = nil) async throws -> [String: CollaborationThread] {
        guard !ids.isEmpty else { return [:] }
        let session = try await client.sessionIfNeeded()
        guard !closed, let account = client.sharedAccountId, let member = mailboxAccess().collaborationMemberId else {
            throw SendError.permissionDenied
        }
        var result: [String: CollaborationThread] = [:]
        for chunk in ids.chunked(min(100, max(1, session.maxObjectsInGet))) {
            try Task.checkCancellation()
            var b = RequestBuilder()
            b.requireCollaboration(member: member)
            var args: [String: JSONValue] = ["accountId": .string(account), "ids": .strings(chunk)]
            if let before { args["before"] = .string(before) }
            let c = b.add("Collaboration/get", args)
            let page = try await client.call(b).result(c, as: CollaborationPage.self)
            let returned = page.list.map(\.id) + page.notFound
            guard !closed, page.accountId == account, page.memberId == member, mailboxAccess().collaborationMemberId == member,
                  returned.count == chunk.count, Set(returned) == Set(chunk) else {
                throw JMAPError.badResponse("Invalid collaboration page")
            }
            try mail.write { db in
                if let before {
                    // Merge into the current head, preserving its newer reply/mention state and dirty flag.
                    guard let older = page.list.first, var head = try db.collaborationThread(older.id),
                          head.notes.first?.id == before else { return }
                    head.notes.insert(contentsOf: older.notes, at: 0)
                    head.hasOlderNotes = older.hasOlderNotes
                    try db.execute(sql: "UPDATE collaboration SET json = ? WHERE thread_id = ?",
                                   arguments: [try JSONEncoder.jmap.encode(head), head.id])
                    return
                }
                let save = try db.cachedStatement(sql: "INSERT OR REPLACE INTO collaboration (thread_id, json) VALUES (?, ?)")
                for var row in page.list {
                    if row.hasOlderNotes == true {
                        row.keepHistory(try db.collaborationThread(row.id), expanding: loadingNoteHistory.contains(row.id))
                    }
                    try save.execute(arguments: [row.id, try JSONEncoder.jmap.encode(row)])
                    result[row.id] = row
                }
                for id in page.notFound { try save.execute(arguments: [id, nil]) }
                try db.setMeta("collaboration.members", String(decoding: try JSONEncoder.jmap.encode(page.members), as: UTF8.self))
            }
        }
        return result
    }
}
