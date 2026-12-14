import Foundation
import GRDB
import Testing
@testable import MailCore

/// Review round 10: sending and the outbox (design.md "Drafts", "Sending", "Optimistic actions"), and the
/// cf-mail-server contract changes of its PRs 32 and 33.
@Suite struct Review10SendingTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-r10s-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    let dana = [EmailAddress(email: "dana@example.test")]

    func context() async throws -> AccountContext {
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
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

    /// Another client's submission of the Email, whose filing failed: it is still a `$draft` in Drafts.
    func submittedElsewhere(_ emailId: String) {
        server.with { s in
            s.submissions["s-other"] = (emailId, "id-me")
            FakeJMAPServer.log(&s, "EmailSubmission", "s-other")
        }
    }

    // MARK: A1: drafts another client sent

    /// A newer save never destroys an older version another client submitted, though it still looks like a draft.
    @Test func anOlderVersionAnotherClientSubmittedIsNotDestroyed() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let first = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        submittedElsewhere(first)
        var edited = d
        edited.body = "Hello again"
        try await ctx.saveDraftLocally(edited)
        let second = try #require(try await ctx.syncDraft(d.id))
        #expect(second.serverEmailId != first)
        #expect(server.with { $0.emails[first] } != nil, "it is the delivered message")
        #expect(second.staleEmailIds.isEmpty, "let go, not kept to destroy later")
        // A canceled submission sent nothing: that version still goes.
        server.with { $0.canceled.insert("s-other"); $0.submissions["s-other"] = (second.serverEmailId!, "id-me") }
        edited.body = "Hello a third time"
        try await ctx.saveDraftLocally(edited)
        _ = try await ctx.syncDraft(d.id)
        #expect(server.with { $0.emails[second.serverEmailId!] } == nil)
        await ctx.stop()
    }

    /// A waiting send whose draft another client submitted is held for review, never sent again.
    @Test func aWaitingSendWhoseDraftAnotherClientSubmittedIsHeld() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let emailId = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        server.with { $0.offline = true }
        let waiting = try await ctx.send(draftId: d.id)
        #expect(waiting.state == .queued)
        submittedElsewhere(emailId)
        server.with { $0.offline = false }
        await sync(ctx)
        #expect(server.with { $0.submissions.count } == 1, "only the other client's")
        let held = try #require(try ctx.work.intents().first)
        #expect(held.state == .held && held.id == waiting.id)
        await ctx.stop()
    }

    // MARK: A2: a retried flush

    /// The first flush drops a stale undo and its answer is lost: the retry can't find the undo holding on what that
    /// update did, so the mailbox the first attempt kept stays.
    @Test func aRetriedFlushDoesNotReviveAStaleUndo() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with { $0.mailboxes["mb-project"] = ("Project", nil) }
        let ctx = try await context()
        let done = try #require(try await ctx.archive(threadIds: ["t1"]))
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-archive"])
        // A phone puts it back in the Inbox; this Mac, offline, doesn't hear of it.
        server.with { $0.emails[a]?.mailboxIds.insert("mb-inbox"); $0.offline = true }
        try await ctx.undo(done)
        await ctx.waitForSync()
        _ = try #require(try await ctx.move(threadIds: ["t1"], toMailbox: "mb-project"))
        await ctx.waitForSync()
        // The first flush's update lands, its answer doesn't.
        server.with { $0.offline = false; $0.dropAfter = ["Email/set"] }
        await sync(ctx)
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-archive", "mb-project"])
        server.with { $0.dropAfter = [] }
        await sync(ctx)
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-archive", "mb-project"])
        #expect(try ctx.mail.read { try $0.mailboxes(a) } == ["mb-archive", "mb-project"])
        await ctx.stop()
    }

    // MARK: A3: an unsent move and its undo

    /// A move and its Undo that never left this device send nothing, so a mailbox another device added stays.
    @Test func anUnsentMoveAndItsUndoLeaveAnotherDevicesFiling() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with { $0.mailboxes["mb-project"] = ("Project", nil) }
        let ctx = try await context()
        server.with { $0.offline = true }
        let moved = try #require(try await ctx.move(threadIds: ["t1"], toMailbox: "mb-project"))
        await ctx.waitForSync()
        // A read queued between them stays.
        _ = try await ctx.setSeen(threadIds: ["t1"], true)
        await ctx.waitForSync()
        try await ctx.undo(moved)
        await ctx.waitForSync()
        #expect(try ctx.mail.read { try $0.mailboxes(a) } == ["mb-inbox"])
        server.with { $0.emails[a]?.mailboxIds.insert("mb-project"); $0.offline = false }
        await sync(ctx)
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox", "mb-project"])
        #expect(server.with { $0.emails[a]?.keywords } == ["$seen"])
        #expect(try ctx.mail.read { try $0.mailboxes(a) } == ["mb-inbox", "mb-project"])
        await ctx.stop()
    }

    // MARK: B: cf-mail-server contract

    /// With `outbound`, a send carries its intent id as the idempotency key, and Send Again after a lost answer names
    /// the lost send as an alias: the server answers with the submission already made and sends nothing more.
    @Test func sendAgainAfterALostAnswerIsAnsweredWithTheFirstSubmission() async throws {
        server.with { $0.outbound = true }
        let ctx = try await context()
        let d = try await saved(ctx)
        server.with { $0.dropAfter = ["EmailSubmission/set"] }
        let lost = try await ctx.send(draftId: d.id)
        server.with { $0.dropAfter = [] }
        #expect(lost.state == .unknown)
        let again = try await ctx.resend(intentId: lost.id)
        #expect(again.state == .submitted)
        #expect(server.with { $0.submissions.count } == 1)
        let creates = server.with { $0.submissionCreates }
        #expect(creates.first?["idempotencyKey"]?.string == lost.id)
        #expect(creates.last?["idempotencyKey"]?.string == again.id)
        #expect(creates.last?["idempotencyAliases"] == .strings([lost.id]))
        #expect(again.submissionId == server.with { $0.submissions.keys.first })
        #expect(try ctx.work.draft(d.id)?.lostSendKeys == nil)
        await ctx.stop()
    }

    /// A 503 while the server hands the account over refused the request before any method ran: the send waits and
    /// goes once, never "May or may not have been sent".
    @Test func a503OnTheSubmissionWaitsAndSendsOnce() async throws {
        server.with { $0.outbound = true }
        let ctx = try await context()
        let d = try await saved(ctx)
        _ = try await ctx.syncDraft(d.id)
        server.with { $0.unavailable["EmailSubmission/set"] = 1 }
        let waiting = try await ctx.send(draftId: d.id)
        #expect(waiting.state == .queued)
        #expect(server.with { $0.submissions.isEmpty })
        await sync(ctx)
        #expect(server.with { $0.submissions.count } == 1)
        #expect(try ctx.work.intents().map(\.state) == [.submitted])
        await ctx.stop()
    }

    /// Keywords the server changed beyond the patch come back in `updated` and are written at once: a message moved
    /// out of Junk to Trash keeps `$junk` (cf-mail-server `docs/extensions/spam.md`).
    @Test func keywordsTheServerChangedAreApplied() async throws {
        server.with { $0.mailboxes["mb-junk"] = ("Junk", "junk"); $0.mailboxes["mb-trash"] = ("Trash", "trash"); $0.junkRules = true }
        let a = server.deliver(subject: "a", at: t0, thread: "t1", mailbox: "mb-junk")
        let ctx = try await context()
        server.with { $0.offline = true }
        _ = try #require(try await ctx.move(threadIds: ["t1"], toRole: "trash"))
        await ctx.waitForSync()
        server.with { $0.offline = false }
        try await ctx.flushOutbox()
        #expect(server.with { $0.emails[a]?.keywords } == ["$junk"])
        #expect(try ctx.mail.read { try $0.keywords(a) } == ["$junk"])
        await ctx.stop()
    }
}
