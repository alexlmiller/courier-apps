import Foundation
import Synchronization
import GRDB
import Testing
@testable import MailCore

actor RejectDraftTransport: HTTPTransport {
    let base: FakeJMAPServer
    var rejecting = false
    var captured = false
    var continuation: CheckedContinuation<Void, Never>?
    init(_ base: FakeJMAPServer) { self.base = base }
    func arm() { rejecting = true }
    func release() { continuation?.resume(); continuation = nil }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if rejecting, let data = request.httpBody,
           let body = try? JSONDecoder.jmap.decode(JSONValue.self, from: data),
           let call = body["methodCalls"]?.array?.first(where: { $0.array?[0].string == "Email/set" && $0.array?[1]["create"] != nil }),
           let id = call.array?[2].string {
            captured = true
            await withCheckedContinuation { continuation = $0 }
            rejecting = false
            let result: JSONValue = ["methodResponses": [["Email/set", ["accountId": "acct", "notCreated": ["draft": ["type": "overQuota"]]], .string(id)]], "sessionState": "0"]
            return (try JSONEncoder.jmap.encode(result), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        return try await base.send(request)
    }
}

actor RejectPatchTransport: HTTPTransport {
    let base: FakeJMAPServer
    var armed = false
    var failGet = false
    init(_ base: FakeJMAPServer) { self.base = base }
    func arm() { armed = true }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if let data = request.httpBody, let body = try? JSONDecoder.jmap.decode(JSONValue.self, from: data) {
            let calls = body["methodCalls"]?.array ?? []
            if armed, let call = calls.first(where: { $0.array?[0].string == "Email/set" && $0.array?[1]["update"] != nil }),
               let id = call.array?[2].string, let update = call.array?[1]["update"]?.object {
                armed = false
                failGet = true
                let rejected = Dictionary(uniqueKeysWithValues: update.keys.map { ($0, JSONValue.object(["type": "forbidden"])) })
                let result: JSONValue = ["methodResponses": [["Email/set", ["accountId": "acct", "notUpdated": .object(rejected)], .string(id)]], "sessionState": "0"]
                return (try JSONEncoder.jmap.encode(result), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if failGet, calls.contains(where: { $0.array?[0].string == "Email/get" }) {
                failGet = false
                throw URLError(.timedOut)
            }
        }
        return try await base.send(request)
    }
}

@Suite struct ReviewRegressionTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-review-\(UUID().uuidString)")
    func context(_ transport: (any HTTPTransport)? = nil) throws -> AccountContext {
        try AccountContext(id: "review", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: transport ?? server))
    }
    func sync(_ ctx: AccountContext) async { await ctx.requestSync(); await ctx.waitForSync() }

    @Test func localFilesAreOwnerOnly() async throws {
        let ctx = try context()
        try await ctx.saveDraftLocally(Draft(body: "synthetic mode probe"))
        let mode = { (path: String) in (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue }
        #expect(mode(dir.path) == 0o700)
        #expect(mode(dir.appending(path: "cache").path) == 0o700)
        #expect(mode(dir.appending(path: "work").path) == 0o700)
        #expect(mode(dir.appending(path: "cache/mail.sqlite").path) == 0o600)
        #expect(mode(dir.appending(path: "work/work.sqlite").path) == 0o600)
    }

    @Test func aLateSaveAfterSendOrDiscardDoesNotBringTheDraftBack() async throws {
        let ctx = try context()
        await sync(ctx)
        let sent = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "sent")
        try await ctx.saveDraftLocally(sent)
        #expect(try await ctx.send(draftId: sent.id).state == .submitted)
        try await ctx.saveDraftLocally(sent) // the composer closing after Send
        let discarded = Draft(body: "discarded")
        try await ctx.saveDraftLocally(discarded)
        try await ctx.discardDraft(discarded.id)
        try await ctx.saveDraftLocally(discarded) // the composer closing after Discard
        await sync(ctx)
        #expect(try ctx.work.drafts().isEmpty)
        #expect(server.with { $0.emails.values.filter { $0.mailboxIds.contains("mb-drafts") } }.isEmpty)
    }

    /// Review round 8: a submitted send waits for the outbound extension's verdict. A server that no longer
    /// advertises the extension can't give one, so the send becomes unknown for the user to decide.
    @Test func aSubmittedSendOnAServerWithoutTheExtensionBecomesUnknown() async throws {
        let ctx = try context()
        let d = Draft(body: "x")
        try await ctx.saveDraftLocally(d)
        try ctx.work.insert(SendIntent(id: "i1", draftId: d.id, emailId: "e1", state: .submitted, submissionId: "s1", error: nil, createdAt: Date()))
        let relaunched = try context()
        await sync(relaunched)
        #expect(try relaunched.work.drafts().map(\.id) == [d.id])
        #expect(try relaunched.work.intents().map(\.state) == [.unknown])
    }

    @Test func sameSecondArchiveMustNotLoseMessages() async throws {
        for i in 0..<600 { server.deliver(subject: "same-\(i)", at: Date(timeIntervalSince1970: 1_780_000_000), mailbox: "mb-archive") }
        let ctx = try context()
        await sync(ctx)
        let count = try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM email") }
        #expect(count == 600)
        #expect(await ctx.status == .idle)
        await sync(ctx)
        let secondCount = try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM email") }
        #expect(secondCount == 600)
    }

    @Test func failedDraftUploadMustKeepEditsTypedDuringRequest() async throws {
        let transport = RejectDraftTransport(server)
        let ctx = try context(transport)
        await sync(ctx)
        var draft = Draft(to: [EmailAddress(email: "dana@example.test")], body: "old body")
        try await ctx.saveDraftLocally(draft)
        await transport.arm()
        let draftId = draft.id
        let uploading = Task { try await ctx.syncDraft(draftId) }
        while !(await transport.captured) { try await Task.sleep(for: .milliseconds(5)) }
        draft.body = "new body typed while upload waits"
        try await ctx.saveDraftLocally(draft)
        await transport.release()
        _ = try? await uploading.value
        #expect(try ctx.work.draft(draft.id)?.body == "new body typed while upload waits")
    }

    @Test func rejectedArchiveMustNotBeForgottenWhenRollbackFetchFails() async throws {
        let id = server.deliver(subject: "must stay in Inbox", at: Date(timeIntervalSince1970: 1_780_000_000))
        let transport = RejectPatchTransport(server)
        let ctx = try context(transport)
        await sync(ctx)
        let thread = try #require(try ctx.mail.read { try $0.threads(in: "mb-inbox") }.first)
        await transport.arm()
        try await ctx.archive(threadIds: [thread.id])
        await ctx.waitForSync()
        #expect(server.with { $0.emails[id]?.mailboxIds.contains("mb-inbox") } == true)
        #expect(try ctx.mail.read { try $0.threads(in: "mb-inbox") }.contains(where: { $0.id == thread.id }))
        // The rollback is a local guess; the obligation to fetch the server's copy is kept.
        func refetches() throws -> Int? { try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM outbox WHERE kind = 'refetch'") } }
        #expect(try refetches() == 1)
        // The server's copy differs in a way no change log reports: only the refetch can bring it.
        server.with { _ = $0.emails[id]?.keywords.insert("$flagged") }
        await sync(ctx)
        #expect(try ctx.mail.read { try $0.threads(in: "mb-inbox") }.contains(where: { $0.id == thread.id }))
        #expect(try ctx.mail.read { try Bool.fetchOne($0, sql: "SELECT flagged FROM email WHERE id = ?", arguments: [id]) } == true)
        #expect(try refetches() == 0)
    }

    @Test func discardedDraftMustNotBeRecreatedAfterOfflineDelete() async throws {
        let ctx = try context()
        await sync(ctx)
        let draft = Draft(to: [EmailAddress(email: "dana@example.test")], body: "discard me")
        try await ctx.saveDraftLocally(draft)
        _ = try await ctx.syncDraft(draft.id)
        await ctx.waitForSync()
        server.with { $0.offline = true }
        _ = try? await ctx.discardDraft(draft.id)
        server.with { $0.offline = false }
        await sync(ctx)
        let localDrafts = try ctx.work.drafts()
        let serverDrafts = server.with { $0.emails.values.filter { $0.mailboxIds.contains("mb-drafts") } }
        #expect(localDrafts.isEmpty)
        #expect(serverDrafts.isEmpty)
    }

    /// Review round 7: a backup restored onto a new device brings `work.sqlite` but not the device-only Keychain
    /// item. The account opened with zero accounts on screen, and adding it again made a new one. Now it opens
    /// signed out with its unsent work, asks the server nothing, and adding it again gives the same account the grant.
    @Test func aRestoredAccountOpensSignedOutAndAddingItAgainKeepsItsWork() async throws {
        let root = URL.temporaryDirectory.appending(path: "courier-restore-\(UUID().uuidString)")
        let registry = AccountRegistry(root: root, keychainService: "net.alexmiller.courier.tests")
        let record = AccountRecord(sessionURL: server.sessionURL, username: "me@example.test", name: "Me")
        try registry.save([record])
        let before = try AccountContext(id: record.id, directory: registry.directory(for: record.id),
                                        client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        let draft = Draft(to: [EmailAddress(email: "dana@example.test")], body: "written offline")
        try await before.saveDraftLocally(draft)
        await before.stop()

        let restored = try registry.makeContext(record, transport: server)
        #expect(await restored.status == .signedOut)
        await restored.start()
        await restored.requestSync()
        await restored.waitForSync()
        #expect(server.with { $0.requests.isEmpty })
        #expect(try restored.work.drafts().map(\.id) == [draft.id])

        let again = try await registry.add(sessionURL: server.sessionURL, token: "t2", transport: server)
        #expect(again.id == record.id)
        #expect(registry.load().map(\.id) == [record.id])
        #expect(registry.token(for: record.id) != nil)
        try await restored.signedInAgain(with: Credential(accessToken: "t2"))
        await restored.waitForSync()
        #expect(await restored.status == .idle)
        #expect(try restored.work.drafts().map(\.id) == [draft.id])
        await restored.stop()
        try await registry.remove(record.id, context: nil)
    }

    @Test func removingAnAccountDeletesItsFilesOrReportsThem() async throws {
        let root = URL.temporaryDirectory.appending(path: "courier-registry-\(UUID().uuidString)")
        let registry = AccountRegistry(root: root, keychainService: "net.alexmiller.courier.tests")
        let record = AccountRecord(sessionURL: server.sessionURL, username: "u", name: "n")
        try registry.save([record])
        let ctx = try AccountContext(id: record.id, directory: registry.directory(for: record.id),
                                     client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        try await ctx.saveDraftLocally(Draft(body: "private"))
        try await registry.remove(record.id, context: ctx)
        #expect(!FileManager.default.fileExists(atPath: registry.directory(for: record.id).path))
        #expect(registry.load().isEmpty)

        // A folder that cannot be deleted keeps the entry, marked for removal, and the error surfaces.
        let stuck = AccountRecord(sessionURL: server.sessionURL, username: "u", name: "n")
        try registry.save([stuck])
        let dir = registry.directory(for: stuck.id)
        try FileManager.default.createDirectory(at: dir.appending(path: "inner"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        await #expect(throws: RemovalError.self) { try await registry.remove(stuck.id, context: nil) }
        #expect(registry.load().first?.removing == true)
    }
}
