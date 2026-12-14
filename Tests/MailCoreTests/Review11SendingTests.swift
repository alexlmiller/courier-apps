import Foundation
import GRDB
import Testing
@testable import MailCore

/// Review round 11: sending, drafts, the outbox, sync and server limits (design.md "Drafts", "Sending", "Optimistic
/// actions", "First sync", "Staying current").
@Suite struct Review11SendingTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-r11s-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    let dana = [EmailAddress(email: "dana@example.test")]

    func open() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    func context() async throws -> AccountContext {
        let ctx = try open()
        await sync(ctx)
        return ctx
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    func saved(_ ctx: AccountContext) async throws -> Draft {
        let d = Draft(to: dana, subject: "Hi", body: "Hello")
        try await ctx.saveDraftLocally(d)
        return d
    }

    /// A send whose request was lost before it reached the server, then Send Again while offline (waiting) and taken
    /// back for editing: the draft carries the lost send's key.
    func lostThenWithdrawn(_ ctx: AccountContext) async throws -> (draft: Draft, lost: SendIntent) {
        let d = try await saved(ctx)
        _ = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        server.with { $0.failBefore = ["EmailSubmission/set"] }
        let lost = try await ctx.send(draftId: d.id)
        #expect(lost.state == .unknown)
        server.with { $0.failBefore = []; $0.offline = true }
        let waiting = try await ctx.resend(intentId: lost.id)
        #expect(waiting.state == .queued)
        #expect(try await ctx.withdraw(intentId: waiting.id))
        #expect(try ctx.work.draft(d.id)?.lostSendKeys == [lost.id])
        return (d, lost)
    }

    // MARK: Idempotency aliases (AGY P1 1, Codex P1 3)

    /// A save from the composer, whose draft knows nothing of the lost sends, keeps their keys: the same message sent
    /// again still names them, so a lost send that landed is not delivered twice.
    @Test func aComposerSaveKeepsTheLostSendKeys() async throws {
        server.with { $0.outbound = true }
        let ctx = try await context()
        let (d, lost) = try await lostThenWithdrawn(ctx)
        var edited = d
        edited.body = "Hello, edited"
        try await ctx.saveDraftLocally(edited)
        try await ctx.saveDraftLocally(d)
        server.with { $0.offline = false }
        let sent = try await ctx.send(draftId: d.id)
        #expect(sent.state == .submitted)
        #expect(server.with { $0.submissionCreates.last?["idempotencyAliases"] } == .strings([lost.id]))
        await ctx.stop()
    }

    /// An edited draft is another message: the lost send's key is not named, so the server can't answer the edit with
    /// the lost send's submission and drop it.
    @Test func anEditedRetryDoesNotNameTheLostSend() async throws {
        server.with { $0.outbound = true }
        let ctx = try await context()
        let (d, _) = try await lostThenWithdrawn(ctx)
        var edited = d
        edited.to = [EmailAddress(email: "bob@example.test")]
        try await ctx.saveDraftLocally(edited)
        server.with { $0.offline = false }
        let sent = try await ctx.send(draftId: d.id)
        #expect(sent.state == .submitted)
        #expect(server.with { $0.submissionCreates.last?["idempotencyAliases"] } == nil)
        #expect(server.with { $0.submissions.count } == 1)
        await ctx.stop()
    }

    // MARK: Sent elsewhere (Codex P1 2)

    /// Send on a draft another device sent meanwhile holds it for review: it is not delivered twice.
    @Test func sendingADraftAnotherDeviceSentHoldsIt() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let emailId = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        server.with { s in
            s.submissions["s-other"] = (emailId, "id-me")
            FakeJMAPServer.log(&s, "EmailSubmission", "s-other")
            s.emails[emailId]?.mailboxIds = ["mb-sent"]
            s.emails[emailId]?.keywords.remove("$draft")
            FakeJMAPServer.log(&s, "Email", emailId)
        }
        let held = try await ctx.send(draftId: d.id)
        #expect(held.state == .held)
        #expect(server.with { $0.submissions.count } == 1)
        await ctx.stop()
    }

    /// A submission another device makes between the check and the send refuses the conditioned submission, and the
    /// look again holds it.
    @Test func aSubmissionMadeAfterTheCheckHoldsTheSend() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let emailId = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        server.with { $0.submitAfterCheck = emailId }
        let held = try await ctx.send(draftId: d.id)
        #expect(held.state == .held)
        #expect(server.with { Array($0.submissions.keys) } == ["s-late"])
        await ctx.stop()
    }

    // MARK: Incomplete lookup (Codex P1 4)

    /// A submission the query lists but the get can't return may be the one that sent the older version: it is not
    /// destroyed.
    @Test func aListedSubmissionTheServerCantReturnKeepsTheVersion() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let first = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        server.with { $0.ghostSubmissions["s-ghost"] = first }
        var edited = d
        edited.body = "Hello again"
        try await ctx.saveDraftLocally(edited)
        let second = try #require(try await ctx.syncDraft(d.id))
        #expect(second.serverEmailId != first)
        #expect(server.with { $0.emails[first] } != nil)
        #expect(second.staleEmailIds == [first])
        await ctx.stop()
    }

    // MARK: First sync (Codex P1 6)

    /// First sync lists the submissions the server keeps, so mail this account sent and filed elsewhere is known as sent.
    @Test func firstSyncListsRetainedSubmissions() async throws {
        let e = server.deliver(subject: "Plan", from: "me@example.test", to: ["dana@example.test"], at: t0, mailbox: "mb-archive")
        server.with { s in
            s.submissions["s-old"] = (e, "id-me")
            FakeJMAPServer.log(&s, "EmailSubmission", "s-old")
        }
        let ctx = try await context()
        #expect(try ctx.mail.read { try $0.submission("s-old") }?.emailId == e)
        // And /changes carries on from there.
        server.with { s in
            s.submissions["s-new"] = (e, "id-me")
            FakeJMAPServer.log(&s, "EmailSubmission", "s-new")
        }
        await sync(ctx)
        #expect(try ctx.mail.read { try $0.submission("s-new") } != nil)
        await ctx.stop()
    }

    // MARK: Removing an account (AGY P1 3)

    /// A composer that closes as its account is removed saves and uploads nothing.
    @Test func aClosingComposerOfARemovedAccountSavesNothing() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        await ctx.stopWork()
        var edited = d
        edited.body = "Typed as it closed"
        await #expect(throws: CancellationError.self) { try await ctx.saveDraftLocally(edited) }
        #expect(try ctx.work.draft(d.id)?.body == "Hello")
        await #expect(throws: CancellationError.self) { try await ctx.syncDraft(d.id) }
        #expect(server.with { $0.createArgs.isEmpty })
        try await ctx.close()
    }

    // MARK: Server limits (Codex P2, AGY P2 11 and 12)

    /// Older versions are destroyed in batches the server's `maxObjectsInSet` allows.
    @Test func draftCleanupStaysWithinTheSetLimit() async throws {
        server.with { $0.maxObjectsInSet = 1 }
        let ctx = try await context()
        let d = try await saved(ctx)
        _ = try await ctx.syncDraft(d.id)
        let old = ["one", "two"].map { server.deliver(subject: $0, from: "me@example.test", at: t0, mailbox: "mb-drafts") }
        for id in old { server.setKeyword(id, "$draft", true) }
        try ctx.work.mutate(d.id) { $0.staleEmailIds = old }
        _ = try await ctx.syncDraft(d.id)
        #expect(old.allSatisfy { id in server.with { $0.emails[id] } == nil })
        #expect(try ctx.work.draft(d.id)?.staleEmailIds == [])
        await ctx.stop()
    }

    /// A server that says when to come back is not asked sooner by another trigger.
    @Test func aBusyServerIsNotAskedSoonerThanItSaid() async throws {
        server.with { $0.busyRequests = 1; $0.busyRetryAfter = 30 }
        let ctx = try open()
        await sync(ctx)
        #expect(await ctx.status == .syncing("Waiting for the server"))
        let asked = server.with { $0.requests.count }
        await sync(ctx)
        await ctx.reconnect()
        await ctx.waitForSync()
        #expect(server.with { $0.requests.count } == asked)
        try await ctx.close()
    }

    /// A waiting send the server asks to wait (503 with `outbound`) keeps waiting, and the account waits for the
    /// server rather than showing offline.
    @Test func aWaitingSendTheServerHoldsOffKeepsTheAccountWaiting() async throws {
        server.with { $0.outbound = true }
        let ctx = try await context()
        let d = try await saved(ctx)
        _ = try await ctx.syncDraft(d.id)
        server.with { $0.offline = true }
        #expect(try await ctx.send(draftId: d.id).state == .queued)
        server.with { $0.offline = false; $0.unavailable["EmailSubmission/set"] = 1 }
        await sync(ctx)
        #expect(await ctx.status == .syncing("Waiting for the server"))
        #expect(try ctx.work.intents().map(\.state) == [.queued])
        await ctx.stop()
    }

    /// A mail account whose submissions are another account's has none to look for: its older drafts are destroyed
    /// without a submission call the account would refuse.
    @Test func cleanupOnAnAccountWithoutSubmissionSkipsTheLook() async throws {
        let first = try await context()
        let d = try await saved(first)
        let old = try #require(try await first.syncDraft(d.id)?.serverEmailId)
        var edited = d
        edited.body = "Hello again"
        try await first.saveDraftLocally(edited)
        try await first.close()
        server.with { $0.submissionAccount = "acct-send" }
        let ctx = try open()
        let now = try #require(try await ctx.syncDraft(d.id))
        #expect(now.serverEmailId != old)
        #expect(server.with { $0.emails[old] } == nil)
        try await ctx.close()
    }

    /// Extensions the session advertises only for another account are not asked of the mail account: first sync works,
    /// and a send goes as on a standard server.
    @Test func extensionsOnlyAnotherAccountHasAreNotUsed() async throws {
        server.with { $0.triage = true; $0.outbound = true; $0.extensionsOnOtherAccount = true }
        server.deliver(subject: "Hello", at: t0)
        let ctx = try await context()
        #expect(await ctx.status == .idle)
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM email") } == 1)
        let d = try await saved(ctx)
        let sent = try await ctx.send(draftId: d.id)
        #expect(sent.state == .submitted)
        #expect(server.with { $0.submissionCreates.last?["idempotencyKey"] } == nil)
        #expect(try ctx.work.draft(d.id) == nil)
        await ctx.stop()
    }

    // MARK: Outbox (Codex P2)

    /// Undo's check and its update are one decision: a move another device makes between them refuses the update,
    /// and the check again leaves the move alone.
    @Test func anUndoIsConditionedOnWhatItsCheckRead() async throws {
        server.with { $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        let ctx = try await context()
        let done = try #require(try await ctx.archive(threadIds: ["t1"]))
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-archive"])
        server.with { $0.fileAfterGet = (a, ["mb-trash"]) }
        try await ctx.undo(done)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-trash"])
        #expect(try ctx.mail.read { try $0.mailboxes(a) } == ["mb-trash"])
        await ctx.stop()
    }

    /// A batch the server answered leaves the outbox at once: when a later batch fails, the answered ones are not sent
    /// again over a change made elsewhere since.
    @Test func aLaterBatchFailureResendsOnlyWhatWasNotAnswered() async throws {
        let ids = (1...3).map { server.deliver(subject: "m\($0)", at: t0.addingTimeInterval(Double($0)), thread: "t\($0)") }
        server.with { $0.maxObjectsInSet = 2 }
        let ctx = try await context()
        server.with { $0.offline = true }
        _ = try await ctx.setSeen(threadIds: ["t1", "t2", "t3"], true)
        await ctx.waitForSync()
        server.with { $0.offline = false; $0.offlineAfterEmailSets = 1 }
        await #expect(throws: JMAPError.self) { try await ctx.flushOutbox() }
        #expect(server.with { s in ids.filter { s.emails[$0]!.keywords.contains("$seen") } } == [ids[0], ids[1]])
        // Another device marks the first unread again.
        server.with { $0.offline = false }
        server.setKeyword(ids[0], "$seen", false)
        try await ctx.flushOutbox()
        #expect(server.with { s in ids.filter { s.emails[$0]!.keywords.contains("$seen") } } == [ids[1], ids[2]])
        await ctx.stop()
    }

    /// Undoing a large action that never went out reads the later commands once, not once per message.
    @Test func undoingALargeUnsentActionIsLinear() async throws {
        let n = 1500
        for i in 0..<n { server.deliver(subject: "m\(i)", at: t0.addingTimeInterval(Double(i)), thread: "t\(i)") }
        let ctx = try await context()
        server.with { $0.offline = true }
        let done = try #require(try await ctx.archive(threadIds: (0..<n).map { "t\($0)" }))
        await ctx.waitForSync()
        let start = ContinuousClock.now
        try await ctx.undo(done)
        let took = ContinuousClock.now - start
        #expect(took < .seconds(1), "took \(took)")
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM outbox WHERE kind = 'patch'") } == 0)
        await ctx.stop()
    }
}
