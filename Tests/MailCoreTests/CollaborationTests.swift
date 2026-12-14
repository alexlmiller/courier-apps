import Foundation
import Testing
@testable import MailCore
@testable import MailUI

/// One synthetic login and a non-personal mailbox. Every request goes through the real shared client.
private actor FamilyServer: HTTPTransport {
    var enabled = true
    var readOnly = true
    var canPost = true
    var mention: String?
    var race = false
    var loseResponse = false
    var reject = false
    var sets: [JSONValue] = []
    var pages: [[String]] = []
    var clients: [String] = []
    var notes: [JSONValue] = [
        ["id": "n0", "body": "Saved the schedule", "author": "agent:sam:key:1", "at": 3, "mentions": []]
    ]

    func downgrade() { enabled = false; readOnly = false }
    func mentionOnNextDismissal() { race = true }
    func loseNextResponse() { loseResponse = true }
    func refuse(_ value: Bool) { reject = value }
    func disablePosting() { canPost = false }
    func addNotes(_ count: Int) {
        for _ in 0..<count {
            notes.append(["id": .string("n\(notes.count)"), "body": "Update", "author": "member:sam",
                          "at": .number(Double(notes.count + 3)), "mentions": []])
        }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        func reply(_ value: JSONValue) throws -> (Data, HTTPURLResponse) {
            (try JSONEncoder.jmap.encode(value), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        guard let data = request.httpBody else {
            var caps: [String: JSONValue] = [Capability.mail: [:]]
            if enabled { caps[Capability.collaboration] = ["memberId": "lee", "canPost": .bool(canPost)] }
            return try reply([
                "capabilities": [Capability.core: ["maxCallsInRequest": 1], Capability.mail: [:], Capability.collaboration: [:]],
                "primaryAccounts": [Capability.mail: "lee"], "accounts": [
                    "lee": ["name": "Lee", "isPersonal": true, "isReadOnly": false, "accountCapabilities": [Capability.mail: [:]]],
                    "family": ["name": "Family", "isPersonal": false, "isReadOnly": .bool(readOnly), "accountCapabilities": .object(caps)]
                ], "username": "lee", "apiUrl": "https://mail.example.test/api", "downloadUrl": "https://mail.example.test/d",
                "uploadUrl": "https://mail.example.test/u", "state": "s"
            ])
        }
        let body = try JSONDecoder.jmap.decode(JSONValue.self, from: data)
        let call = try #require(body["methodCalls"]?.array?.first?.array)
        let name = try #require(call[0].string)
        let args = call[1]
        #expect(args["accountId"]?.string == "family")
        if name.hasPrefix("Collaboration/") || name == "Email/set" {
            #expect(body["using"]?.array?.contains(.string(Capability.collaboration)) == true)
        }
        let state: JSONValue = mention == nil ? "0" : "1"
        let result: JSONValue
        switch name {
        case "Email/changes", "Mailbox/changes":
            result = ["accountId": "family", "oldState": "0", "newState": "1", "hasMoreChanges": false,
                      "created": [], "updated": name == "Email/changes" ? ["e"] : [], "destroyed": []]
        case "Mailbox/get" where args["ids"]?.array == [], "Email/get" where args["ids"]?.array == []:
            result = ["accountId": "family", "state": state, "list": []]
        case "Mailbox/get":
            result = ["accountId": "family", "state": "0", "list": [
                ["id": "in", "name": "Inbox", "myRights": [
                    "mayAddItems": .bool(!readOnly), "mayRemoveItems": .bool(!readOnly), "maySetKeywords": .bool(!readOnly),
                    "maySetSeen": true
                ]]
            ]]
        case "Email/get":
            result = ["accountId": "family", "state": state, "list": [
                ["id": "e", "threadId": "t", "mailboxIds": ["in": true], "keywords": [:]]
            ]]
        case "Email/set":
            sets.append(args)
            if race {
                race = false
                mention = "new"
                return try reply(["methodResponses": [["error", ["type": "stateMismatch"], call[2]]]])
            }
            result = ["accountId": "family", "newState": "2", "updated": ["e": nil]]
        case "Collaboration/get":
            let ids = try #require(args["ids"]?.array).compactMap(\.string)
            pages.append(ids)
            let before = args["before"]?.string
            let end = notes.firstIndex { $0["id"]?.string == before } ?? notes.count
            let thread: JSONValue = [
                "id": "t", "needsYou": .bool(mention != nil), "unseenByAnyone": false,
                "latestMentionId": mention.map(JSONValue.string) ?? .null, "notes": .array(Array(notes[..<end].suffix(20))),
                "hasOlderNotes": .bool(end > 20), "replyBy": "member:sam", "draftBy": "agent:lee:key:2"
            ]
            result = [
                "accountId": "family", "state": state, "memberId": "lee", "members": ["lee", "sam"], "canPost": .bool(canPost),
                "list": ids.contains("t") ? [thread] : [], "notFound": .strings(ids.filter { $0 != "t" })
            ]
        case "Collaboration/set":
            let note = try #require(args["create"]?["note"])
            let client = try #require(note["clientId"]?.string)
            #expect(note["threadId"]?.string == "t")
            #expect(note["author"] == nil)
            if reject {
                result = ["accountId": "family", "notCreated": ["note": ["type": "forbidden"]]]
                break
            }
            if !clients.contains(client) {
                notes.append(["id": "n1", "body": note["body"]!, "mentions": note["mentions"]!, "at": 4, "author": "member:lee"])
            }
            clients.append(client)
            if loseResponse { loseResponse = false; throw URLError(.timedOut) }
            result = ["accountId": "family", "created": ["note": ["id": "n1"]]]
        default:
            Issue.record("Unexpected call \(name)")
            throw URLError(.badServerResponse)
        }
        return try reply(["methodResponses": [[call[0], result, call[2]]]])
    }
}

@Suite struct CollaborationTests {
    private let server = FamilyServer()
    private let directory = URL.temporaryDirectory.appending(path: "courier-family-\(UUID().uuidString)")

    private func open() throws -> AccountContext {
        let login = JMAPClient(sessionURL: URL(string: "https://mail.example.test/.well-known/jmap")!, token: "t", transport: server)
        let shared = JMAPClient(login: login, sharedAccountId: "family", transport: server)
        // signedOut suppresses the automatic sync slot so tests control precisely when each flush runs.
        return try AccountContext(id: "family", directory: directory, client: shared, signedOut: true)
    }

    private func seeded() async throws -> AccountContext {
        let ctx = try open()
        try ctx.mail.write { db in
            try db.upsertMailbox(MailboxDTO(id: "in", name: "Inbox", role: "inbox"))
            try db.upsertMailbox(MailboxDTO(id: "out", name: "Archive", role: "archive"))
            try db.upsertMailbox(MailboxDTO(id: "bin", name: "Trash", role: "trash"))
            try db.upsertEmail(EmailDTO(id: "e", threadId: "t", mailboxIds: ["in": true], keywords: [:]))
            try db.rebuildThreads(["t"])
        }
        await #expect(throws: SendError.permissionDenied) { try await ctx.setSeen(threadId: "t", true) }
        try await ctx.recordServerAccount()
        try await ctx.refreshAccountAccess()
        return ctx
    }

    @Test func readOnlyPersonalActions() async throws {
        await server.disablePosting()
        let ctx = try await seeded()
        let access = ctx.mailboxAccess()
        #expect(!access.writable && access.mayMarkRead && access.canDismiss && !access.canPostNote)
        await #expect(throws: SendError.permissionDenied) { try await ctx.move(threadIds: ["t"], toRole: "trash") }
        await #expect(throws: SendError.permissionDenied) { try await ctx.postNote(threadId: "t", body: "Hello", mentions: []) }
        try await ctx.setSeen(threadId: "t", true)
        try await ctx.setFlagged(threadId: "t", true)
        try await ctx.archive(threadIds: ["t"])
        try await ctx.flushOutbox()
        let sets = await server.sets
        #expect(sets.count == 1)
        #expect(sets.first?["ifInState"]?.string == "0")
        let expected: JSONValue = ["keywords/$seen": true, "keywords/$flagged": true, "mailboxIds/in": nil, "mailboxIds/out": true]
        #expect(sets.first?["update"]?["e"] == expected)
        try await ctx.moveToInbox(threadIds: ["t"])
        try await ctx.flushOutbox()
        #expect(await server.sets.count == 2)
    }

    @Test @MainActor func coldStartRevalidatesRightsBeforeUsingCachedNotes() async throws {
        let ctx = try await seeded()
        try await ctx.refreshCollaboration()
        try await ctx.close()
        let reopened = try open()
        #expect(!reopened.mailboxAccess().canDismiss)
        try await reopened.refreshAccountAccess()
        let record = AccountRecord(sessionURL: URL(string: "https://mail.example.test/.well-known/jmap")!,
                                   username: "lee", name: "Family", loginId: "personal",
                                   serverAccountId: "family", primaryAccountId: "lee")
        let model = AccountModel(record: record, context: reopened)
        defer { model.stop() }
        model.rows = try reopened.mail.read { try $0.threads(in: "in") }
        for _ in 0..<200 where model.collaboration.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.collaboration["t"]?.notes.first?.author == "agent:sam:key:1")
        #expect(model.collaborationMembers == ["lee", "sam"])
        #expect(model.offers(.star) && model.offers(.read) && model.offers(.done))
        #expect(!model.offers(.trash))
        try await model.postNote(threadId: "t", body: "Hello", mentions: ["sam"])
        model.handle(.collaborationChanged)
        for _ in 0..<200 where model.collaboration["t"]?.notes.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.collaboration["t"]?.notes.last?.pending == true)
        #expect(await server.pages == [["t"]])
    }

    @Test func racingMentionSurvivesDismissal() async throws {
        let ctx = try await seeded()
        try await ctx.refreshCollaboration()
        try await ctx.archive(threadIds: ["t"])
        await server.mentionOnNextDismissal()
        try await ctx.flushOutbox()
        #expect(await server.sets.count == 1)
        #expect(try ctx.mail.read { try $0.mailboxes("e") } == ["in"])
        let thread = try await ctx.collaborationSnapshot(threadIds: ["t"]).threads["t"]
        #expect(thread?.needsYou == true)
        #expect(thread?.latestMentionId == "new")
        // Once the person has the new mention, a fresh dismissal can clear it.
        try await ctx.archive(threadIds: ["t"])
        try await ctx.flushOutbox()
        #expect(await server.sets.last?["ifInState"]?.string == "1")
    }

    @Test func olderWritableSharesCannotChangePersonalStateEvenOnRetry() async throws {
        let ctx = try await seeded()
        try await ctx.setSeen(threadId: "t", true)
        try await ctx.archive(threadIds: ["t"])
        await server.downgrade()
        try await ctx.refreshAccountAccess()
        #expect(ctx.mailboxAccess().writable)
        #expect(!ctx.mailboxAccess().mayMarkRead && !ctx.mailboxAccess().canDismiss)
        try await ctx.flushOutbox()
        #expect(await server.sets.isEmpty)
        await #expect(throws: SendError.permissionDenied) { try await ctx.setSeen(threadId: "t", true) }
        await #expect(throws: SendError.permissionDenied) { try await ctx.setFlagged(threadId: "t", true) }
        await #expect(throws: SendError.permissionDenied) { try await ctx.archive(threadIds: ["t"]) }
    }

    @Test func cachedAndQueuedNotesSurviveRestartAndLostResponse() async throws {
        let ctx = try await seeded()
        try await ctx.refreshCollaboration()
        try await ctx.refreshCollaboration()
        #expect(await server.pages == [["t"]])
        let first = try await ctx.collaborationSnapshot(threadIds: ["t"])
        #expect(first.members == ["lee", "sam"])
        #expect(first.threads["t"]?.notes.first?.author == "agent:sam:key:1")
        #expect(first.threads["t"]?.replyBy == "member:sam")
        #expect(first.threads["t"]?.draftBy == "agent:lee:key:2")
        try await ctx.postNote(threadId: "t", body: "  I can pick up. ", mentions: ["sam", "sam"])
        let queued = try await ctx.collaborationSnapshot(threadIds: ["t"]).threads["t"]?.notes.last
        #expect(queued?.pending == true)
        #expect(queued?.mentions == ["sam"])
        #expect(queued?.author == "member:lee")
        await server.loseNextResponse()
        await #expect(throws: JMAPError.self) { try await ctx.flushCollaborationNotes() }
        try await ctx.close()
        let reopened = try open()
        #expect(!reopened.mailboxAccess().canPostNote)
        try await reopened.refreshAccountAccess()
        #expect(reopened.mailboxAccess().canPostNote)
        try await reopened.flushCollaborationNotes()
        let clients = await server.clients
        #expect(clients.count == 2 && clients.first == queued?.id && clients.last == queued?.id)
        let received = try await reopened.collaborationSnapshot(threadIds: ["t"]).threads["t"]?.notes
        #expect(received?.map(\.body) == ["Saved the schedule", "I can pick up."])
        #expect(received?.last?.pending == false)
        #expect(await server.sets.isEmpty)
    }

    @Test func failedNotesAreRecoverableAndMentionValidationIsLocal() async throws {
        let ctx = try await seeded()
        try await ctx.refreshCollaboration()
        await #expect(throws: JMAPError.self) { try await ctx.postNote(threadId: "t", body: "Hi", mentions: ["unknown"]) }
        let text = String(repeating: "🙂", count: 1025)
        await #expect(throws: JMAPError.self) { try await ctx.postNote(threadId: "t", body: text, mentions: []) }
        try await ctx.postNote(threadId: "t", body: "Check the time", mentions: [])
        await server.refuse(true)
        try await ctx.flushCollaborationNotes()
        let thread = try await ctx.collaborationSnapshot(threadIds: ["t"]).threads["t"]
        let failed = try #require(thread?.notes.last)
        #expect(failed.failed && !failed.pending)
        try await ctx.retryNote(failed)
        await server.refuse(false)
        try await ctx.flushCollaborationNotes()
        #expect(await server.clients == [failed.id])
        try await ctx.postNote(threadId: "t", body: "Another", mentions: [])
        await server.refuse(true)
        try await ctx.flushCollaborationNotes()
        let failedAgain = try await ctx.collaborationSnapshot(threadIds: ["t"]).threads["t"]?.notes.last
        try await ctx.discardNote(#require(failedAgain))
        let after = try await ctx.collaborationSnapshot(threadIds: ["t"]).threads["t"]?.notes
        #expect(after?.count == 2)
    }

    @Test func refreshOnlyRequestsMissingOrDirtyThreadsInBoundedBatches() async throws {
        let ctx = try await seeded()
        let ids = Set((0..<210).map(String.init) + ["t"])
        _ = try await ctx.collaborationSnapshot(threadIds: ids)
        try await ctx.refreshCollaboration()
        try await ctx.refreshCollaboration()
        #expect(await server.pages.map(\.count) == [100, 100, 11])
        try ctx.mail.write { try $0.invalidateCollaboration(["t"]) }
        try await ctx.refreshCollaboration()
        #expect(await server.pages.last == ["t"])
    }

    @Test func expandedHistorySurvivesNewArrivalsWithoutDuplicatingNotes() async throws {
        let ctx = try await seeded()
        await server.addNotes(42)
        try await ctx.refreshCollaboration()
        let latest = try await ctx.collaborationSnapshot(threadIds: ["t"]).threads["t"]
        #expect(latest?.hasOlderNotes == true)
        #expect(latest?.notes.first?.id == "n23")
        try await ctx.loadOlderNotes(threadId: "t")
        await server.addNotes(1)
        // A comment alone advances Email state even though the projected flags are unchanged.
        try ctx.mail.write { db in
            try db.setMeta(MetaKey.state("Email"), "0")
            try db.setMeta(MetaKey.state("Mailbox"), "0")
        }
        try await ctx.deltaSync()
        try await ctx.refreshCollaboration()
        let expanded = try await ctx.collaborationSnapshot(threadIds: ["t"]).threads["t"]
        #expect(expanded?.notes.map(\.id) == (3..<44).map { "n\($0)" })
        #expect(expanded?.hasOlderNotes == true)
        try await ctx.loadOlderNotes(threadId: "t")
        let all = try await ctx.collaborationSnapshot(threadIds: ["t"]).threads["t"]
        #expect(all?.notes.map(\.id) == (0..<44).map { "n\($0)" })
        #expect(all?.hasOlderNotes == false)
    }
}
