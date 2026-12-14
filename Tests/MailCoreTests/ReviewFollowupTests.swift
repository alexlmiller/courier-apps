import Foundation
import GRDB
import Testing
@testable import MailCore

actor FollowupGate: HTTPTransport {
    let base: FakeJMAPServer
    var method: String?
    var captured = false
    var waiter: CheckedContinuation<Void, Never>?
    init(_ base: FakeJMAPServer) { self.base = base }
    func arm(_ method: String) { self.method = method; captured = false }
    func release() { waiter?.resume(); waiter = nil }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let body = request.httpBody.flatMap { try? JSONDecoder.jmap.decode(JSONValue.self, from: $0) }
        let names = body?["methodCalls"]?.array?.compactMap { $0.array?[0].string } ?? []
        let answer = try await base.send(request)
        if let method, names.contains(method) {
            self.method = nil
            captured = true
            await withCheckedContinuation { waiter = $0 }
        }
        return answer
    }
}

@Suite struct ReviewFollowupTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-followup-\(UUID().uuidString)")
    func context(_ transport: (any HTTPTransport)? = nil) throws -> AccountContext {
        try AccountContext(id: "followup", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "synthetic", transport: transport ?? server))
    }
    func sync(_ ctx: AccountContext) async { await ctx.requestSync(); await ctx.waitForSync() }

    @Test func mailboxPagingMustUseMailboxTimestamp() async throws {
        let t0 = Date(timeIntervalSince1970: 1_780_000_000)
        server.deliver(subject: "first inbox thread", at: t0.addingTimeInterval(10), thread: "thread-a")
        server.deliver(subject: "newer sent reply", at: t0.addingTimeInterval(100), thread: "thread-a", mailbox: "mb-sent")
        server.deliver(subject: "second inbox thread", at: t0.addingTimeInterval(9), thread: "thread-b")
        let ctx = try context()
        await sync(ctx)
        let first = try #require(try ctx.mail.read { try $0.threads(in: "mb-inbox", limit: 1) }.first)
        let second = try #require(try ctx.mail.read { try $0.threads(in: "mb-inbox", after: first, limit: 1) }.first)
        #expect(first.id == "thread-a")
        #expect(second.id == "thread-b")
    }

    @Test func identityChangeDuringLostDraftLookupMustSurvive() async throws {
        let gate = FollowupGate(server)
        let ctx = try context(gate)
        await sync(ctx)
        try ctx.mail.write { try $0.upsertIdentity(IdentityDTO(id: "id-other", name: "Other", email: "other@example.test", textSignature: nil)) }
        var draft = Draft(identityId: "id-me", to: [EmailAddress(email: "dana@example.test")], body: "text")
        try await ctx.saveDraftLocally(draft)
        server.with { $0.dropAfter = ["Email/set"] }
        await #expect(throws: (any Error).self) { try await ctx.syncDraft(draft.id) }
        server.with { $0.dropAfter = [] }
        #expect(try ctx.work.draft(draft.id)?.pendingMessageId != nil)
        await gate.arm("Email/query")
        let draftId = draft.id
        let uploading = Task { try await ctx.syncDraft(draftId) }
        while !(await gate.captured) { try await Task.sleep(for: .milliseconds(5)) }
        draft.identityId = "id-other"
        try await ctx.saveDraftLocally(draft)
        await gate.release()
        let result = try await uploading.value
        let current = try #require(try ctx.work.draft(draftId))
        #expect(current.identityId == "id-other")
        let emailId = try #require(result?.serverEmailId)
        #expect(server.with { $0.emails[emailId]?.from } == "other@example.test")
    }

    @Test func editingWhileSendWaitsMustNotLoseTheNewDraftText() async throws {
        let gate = FollowupGate(server)
        let ctx = try context(gate)
        await sync(ctx)
        var draft = Draft(to: [EmailAddress(email: "dana@example.test")], body: "submitted text")
        try await ctx.saveDraftLocally(draft)
        _ = try await ctx.syncDraft(draft.id)
        await ctx.waitForSync()
        await gate.arm("EmailSubmission/set")
        let draftId = draft.id
        let sending = Task { try await ctx.send(draftId: draftId) }
        while !(await gate.captured) { try await Task.sleep(for: .milliseconds(5)) }
        draft.body = "additional text typed while waiting"
        try await ctx.saveDraftLocally(draft)
        await gate.release()
        #expect(try await sending.value.state == .submitted)
        #expect(try ctx.work.drafts().contains(where: { $0.body == "additional text typed while waiting" }))
    }
}
