import Foundation
import GRDB
import Synchronization
import Testing
@testable import MailCore

/// Review round 13 findings on sending, the outbox, sync, sign-in, calendar sync and the context's lifecycle
/// (design.md "Drafts", "Sending", "Optimistic actions", "Staying current", "Calendar").
@Suite struct Review14SendingTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-r14s-\(UUID().uuidString)")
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

    func saved(_ ctx: AccountContext, body: String = "Hello") async throws -> Draft {
        let d = Draft(to: dana, subject: "Hi", body: body)
        try await ctx.saveDraftLocally(d)
        return d
    }

    /// A draft saved to the server, with the sync its save asked for finished.
    func uploaded(_ ctx: AccountContext) async throws -> Draft {
        let d = try await saved(ctx)
        _ = try await ctx.syncDraft(d.id)
        await ctx.waitForSync()
        return d
    }

    func waitFor(_ method: String) async throws {
        for _ in 0..<400 where !server.with({ $0.requests.contains { $0.contains(method) } }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(server.with { $0.requests.contains { $0.contains(method) } })
    }

    func pending(_ ctx: AccountContext) throws -> [String] {
        try ctx.mail.read { try $0.pendingPatches() }.flatMap { $0.patches.keys }.sorted()
    }

    /// A sent message the server then holds (`sendState: held`), synced here as held.
    func heldSend(_ ctx: AccountContext) async throws -> (intent: SendIntent, submission: String) {
        let d = try await saved(ctx)
        let sub = try #require(try await ctx.send(draftId: d.id).submissionId)
        server.with { s in s.sendStates[sub] = ("held", nil, nil); FakeJMAPServer.log(&s, "EmailSubmission", sub) }
        await sync(ctx)
        let held = try #require(try ctx.work.intents().first)
        #expect(held.state == .held)
        return (held, sub)
    }

    // MARK: Codex P1 1: a refused cancel of a held send

    /// The server refuses to cancel the held submission: the send stays held with it, Send Now asks again rather than
    /// sending a second message, and only a confirmed cancel lets the new one go.
    @Test(arguments: ["rateLimit", "forbidden"]) func aRefusedCancelKeepsTheSendHeldWithItsSubmission(type: String) async throws {
        server.with { $0.outbound = true }
        let ctx = try await context()
        let (held, sub) = try await heldSend(ctx)
        server.with { $0.refuseCancel = type }
        let refused = try await ctx.resend(intentId: held.id)
        #expect(refused.state == .held)
        #expect(refused.submissionId == sub)
        let again = try await ctx.resend(intentId: held.id)
        #expect(again.state == .held)
        #expect(try await ctx.dismiss(intentId: held.id) == nil)
        #expect(server.with { $0.submissions.count } == 1)
        #expect(server.with { s in s.requests.filter { $0.contains("EmailSubmission/set") }.count } == 4)
        server.with { $0.refuseCancel = nil }
        let sent = try await ctx.resend(intentId: held.id)
        #expect(sent.state == .submitted)
        #expect(server.with { $0.canceled } == [sub])
        #expect(server.with { $0.submissions.count } == 2)
        await ctx.stop()
    }

    // MARK: AGY 1: per-object errors on the submission

    /// A create answered `serverFail`, `serverPartialFail` or `serverUnavailable` may have been made: unknown, and its
    /// Email is kept as one a send may have delivered.
    @Test(arguments: ["serverFail", "serverPartialFail", "serverUnavailable"]) func aSubmissionThatMayHaveBeenMadeIsUnknown(type: String) async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        server.with { $0.notCreatedOnce = type }
        let i = try await ctx.send(draftId: d.id)
        #expect(i.state == .unknown)
        #expect(try ctx.work.deliveredMaybe(d.id).contains(i.emailId))
        await ctx.stop()
    }

    /// A create answered `rateLimit` was not made: the send waits, and the next sync sends it once.
    @Test func aRateLimitedSubmissionWaits() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        server.with { $0.notCreatedOnce = "rateLimit" }
        let i = try await ctx.send(draftId: d.id)
        #expect(i.state == .queued)
        await sync(ctx)
        #expect(server.with { $0.submissions.count } == 1)
        #expect(try ctx.work.intents().isEmpty)
        await ctx.stop()
    }

    // MARK: AGY 9: what a waiting send keeps

    /// Send Again on an unknown send whose submission can't connect waits with the user's decision for that revision,
    /// and goes out at the next sync without the checks it overrode.
    @Test func sendAgainThatCantConnectKeepsTheDecision() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        server.with { $0.dropAfter = ["EmailSubmission/set"] }
        let lost = try await ctx.send(draftId: d.id)
        #expect(lost.state == .unknown)
        server.with { $0.dropAfter = []; $0.cutBefore = ["EmailSubmission/set"] }
        let waiting = try await ctx.resend(intentId: lost.id)
        #expect(waiting.state == .queued)
        let draft = try #require(try ctx.work.draft(d.id))
        #expect(draft.overrideRevision == draft.revision)
        server.with { $0.cutBefore = [] }
        await sync(ctx)
        // Sent as decided: not held for the copy the lost send filed in Sent.
        #expect(server.with { $0.submissions.count } == 2)
        #expect(try ctx.work.intents().isEmpty)
        await ctx.stop()
    }

    /// A send that waits keeps its lost creates to look for: only an answer to the submission clears them.
    @Test func aSendThatWaitsKeepsItsLostCreates() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        server.with { $0.dropAfter = ["Email/set"] }
        await #expect(throws: (any Error).self) { try await ctx.syncDraft(d.id) }
        server.with { $0.dropAfter = []; $0.cutBefore = ["EmailSubmission/set"] }
        await ctx.waitForSync()
        let i = try await ctx.send(draftId: d.id)
        #expect(i.state == .queued)
        #expect(try ctx.work.draft(d.id)?.lostCreates?.isEmpty == false)
        server.with { $0.cutBefore = [] }
        await sync(ctx)
        #expect(server.with { $0.submissions.count } == 1)
        await ctx.stop()
    }

    // MARK: AGY 10: a refused token on the submission

    /// 401 on `EmailSubmission/set` is refused before any method ran: the send waits and the account is signed out,
    /// with nothing shown as maybe sent.
    @Test func aRefusedTokenOnTheSubmissionLeavesTheSendWaiting() async throws {
        let ctx = try await context()
        let d = try await uploaded(ctx)
        server.with { $0.unauthorizedFor = ["EmailSubmission/set"] }
        let i = try await ctx.send(draftId: d.id)
        #expect(i.state == .queued)
        #expect(await ctx.status == .signedOut)
        #expect(server.with { $0.submissions.isEmpty })
        await ctx.stop()
    }

    // MARK: Codex P2: a read that fails before the submission

    /// With `maxCallsInRequest = 1` the Email check goes in a request of its own: one that times out sent nothing, so
    /// the send waits and the next sync sends it.
    @Test func aTimedOutReadBeforeTheSubmissionLeavesTheSendWaiting() async throws {
        server.with { $0.maxCallsInRequest = 1 }
        let ctx = try await context()
        let d = try await uploaded(ctx)
        server.with { $0.timeOutIdOnlyGet = true }
        let i = try await ctx.send(draftId: d.id)
        #expect(i.state == .queued)
        #expect(server.with { $0.submissions.isEmpty })
        await sync(ctx)
        #expect(server.with { $0.submissions.count } == 1)
        await ctx.stop()
    }

    // MARK: Codex P2: an incomplete lost-create search on Discard

    /// A discarded draft whose create's answer was lost keeps its pending Message-ID while Drafts keeps changing under
    /// the search, and leaves only once a search completes.
    @Test func discardKeepsALostCreateUntilASearchCompletes() async throws {
        server.deliver(subject: "Another draft", at: t0, mailbox: "mb-drafts")
        let ctx = try await context()
        let d = try await saved(ctx)
        server.with { $0.failBefore = ["Email/set"] }
        await #expect(throws: (any Error).self) { try await ctx.syncDraft(d.id) }
        server.with { $0.failBefore = [] }
        await ctx.waitForSync()
        #expect(try ctx.work.draft(d.id)?.pendingMessageId != nil)
        #expect(try await ctx.discardDraftLocally(d.id))
        server.with { $0.mailboxQueriesMove = true }
        await sync(ctx)
        #expect(try ctx.work.draft(d.id)?.pendingMessageId != nil)
        server.with { $0.mailboxQueriesMove = false }
        await sync(ctx)
        #expect(try ctx.work.draft(d.id) == nil)
        await ctx.stop()
    }

    // MARK: Codex P1 3, P2: the repair of a patch refused for a deleted mailbox

    /// Two trashed messages restored by one Undo, one of them to a label deleted elsewhere: the first answer is recorded
    /// before the repair goes out, so a repair cut off leaves only the repaired message queued.
    @Test func aRepairCutOffLeavesTheFirstAnswerRecorded() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        let b = server.deliver(subject: "b", at: t0 + 60, thread: "t2")
        server.with {
            $0.mailboxes["mb-project"] = ("Project", nil); $0.mailboxes["mb-trash"] = ("Trash", "trash")
            $0.emails[b]?.mailboxIds.insert("mb-project")
        }
        let ctx = try await context()
        let trashed = try #require(try await ctx.move(threadIds: ["t1", "t2"], toRole: "trash"))
        await ctx.waitForSync()
        server.with { $0.mailboxes["mb-project"] = nil; $0.offlineAfterEmailSets = 1 }
        try await ctx.undo(trashed)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox"])
        #expect(try pending(ctx) == [b])
        server.with { $0.offline = false }
        await sync(ctx)
        #expect(server.with { $0.emails[b]?.mailboxIds } == ["mb-inbox"])
        #expect(try pending(ctx).isEmpty)
        await ctx.stop()
    }

    /// New mail between the `Mailbox/get` and the repair makes the guarded repair mismatch: the undo is checked again
    /// and restored, not rolled back as refused.
    @Test func newMailDuringTheRepairChecksTheUndoAgain() async throws {
        let b = server.deliver(subject: "b", at: t0, thread: "t2")
        server.with {
            $0.mailboxes["mb-project"] = ("Project", nil); $0.mailboxes["mb-trash"] = ("Trash", "trash")
            $0.emails[b]?.mailboxIds.insert("mb-project")
        }
        let ctx = try await context()
        let trashed = try #require(try await ctx.move(threadIds: ["t2"], toRole: "trash"))
        await ctx.waitForSync()
        server.with { $0.mailboxes["mb-project"] = nil; $0.emailChangeAfterMailboxGet = true }
        try await ctx.undo(trashed)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[b]?.mailboxIds } == ["mb-inbox"])
        #expect(server.with { s in s.requests.filter { $0.contains("Mailbox/get") }.count } >= 2)
        await ctx.stop()
    }

    // MARK: Codex P2: attempts per email

    /// A two-message Done split across batches: the first batch's answer is lost, the second never leaves. Another
    /// device archives the second. Undo sends the inverse for the first only, and the second stays archived.
    @Test func undoCancelsLocallyThePatchOfABatchThatNeverLeft() async throws {
        server.with { $0.maxObjectsInSet = 1 }
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        let b = server.deliver(subject: "b", at: t0 + 60, thread: "t2")
        let ctx = try await context()
        server.with { $0.dropAfter = ["Email/set"] }
        let done = try #require(try await ctx.archive(threadIds: ["t1", "t2"]))
        await ctx.waitForSync()
        server.with { $0.dropAfter = [] }
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-archive"])
        #expect(server.with { $0.emails[b]?.mailboxIds } == ["mb-inbox"])
        server.setMailboxes(b, ["mb-archive"])
        try await ctx.undo(done)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox"])
        #expect(server.with { $0.emails[b]?.mailboxIds } == ["mb-archive"])
        await ctx.stop()
    }

    /// AGY 11: a patch answered `serverPartialFail` may have been applied in part, so it stays attempted (Undo sends an
    /// inverse); one answered `rateLimit` was not applied, and does not.
    @Test(arguments: zip(["serverPartialFail", "rateLimit"], [1, 0])) func aPatchThatMayHaveLandedInPartStaysAttempted(type: String, kept: Int) async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        let ctx = try await context()
        server.with { $0.notUpdatedOnce = [a: type] }
        _ = try #require(try await ctx.archive(threadIds: ["t1"]))
        await ctx.waitForSync()
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM outbox_attempt") } == kept)
        await ctx.stop()
    }

    // MARK: Codex P2: maxSizeRequest

    /// Outbox batches stay within the server's `maxSizeRequest`.
    @Test func outboxBatchesStayWithinTheRequestSize() async throws {
        for i in 0..<30 { server.deliver(subject: "m\(i)", at: t0 + Double(i), thread: "t\(i)") }
        server.with { $0.maxSizeRequest = 4096 + 700 }
        let ctx = try await context()
        _ = try #require(try await ctx.archive(threadIds: (0..<30).map { "t\($0)" }))
        await ctx.waitForSync()
        #expect(server.with { s in s.emails.values.allSatisfy { $0.mailboxIds == ["mb-archive"] } })
        #expect(server.with { s in s.requests.filter { $0.contains("Email/set") }.count } >= 3)
        #expect(await ctx.status == .idle)
        await ctx.stop()
    }

    /// A patch too large for the server on its own is refused (413) and rolled back: it doesn't block the next syncs.
    @Test func aPatchTooLargeAloneIsRolledBack() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with { $0.maxSizeRequest = 50 }
        let ctx = try await context()
        _ = try #require(try await ctx.archive(threadIds: ["t1"]))
        await ctx.waitForSync()
        #expect(try pending(ctx).isEmpty)
        #expect(await ctx.status == .idle)
        #expect(try ctx.mail.read { try String.fetchAll($0, sql: "SELECT mailbox_id FROM email_mailbox WHERE email_id = ?", arguments: [a]) } == ["mb-inbox"])
        await ctx.stop()
    }

    // MARK: AGY 2: a canceled move cancels whole

    /// An archive whose answer was lost, then a move elsewhere to Trash, then Undo: the undo cancels out with the
    /// archive, and none of the archive is left to replay later.
    @Test func anUndoCancelingALandedMoveCancelsAllOfIt() async throws {
        let e = server.deliver(subject: "e", at: t0, thread: "t1")
        server.with { $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        let ctx = try await context()
        server.with { $0.dropAfter = ["Email/set"] }
        let done = try #require(try await ctx.archive(threadIds: ["t1"]))
        await ctx.waitForSync()
        server.with { $0.dropAfter = [] }
        server.setMailboxes(e, ["mb-trash"])
        server.with { $0.offlineAfterEmailSets = 0 }
        try await ctx.undo(done)
        await ctx.waitForSync()
        #expect(try pending(ctx).isEmpty)
        #expect(server.with { $0.emails[e]?.mailboxIds } == ["mb-trash"])
        await ctx.stop()
    }

    // MARK: AGY 14: a sync asked for during the suspend's flush

    /// A notification's Done while the suspend's flush is out asks for a sync and waits for it: the sync runs after the
    /// flush, and the new message is there.
    @Test func aSyncAskedForDuringTheSuspendFlushRuns() async throws {
        server.deliver(subject: "a", at: t0, thread: "t1")
        let ctx = try await context()
        server.with { $0.offline = true }
        _ = try #require(try await ctx.archive(threadIds: ["t1"]))
        await ctx.waitForSync()
        server.with { $0.offline = false; $0.slow["Email/set"] = .milliseconds(300) }
        let suspending = Task { await ctx.suspend() }
        try await waitFor("Email/set")
        let n = server.deliver(subject: "new", at: t0 + 60, thread: "t2")
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(try ctx.mail.read { try String.fetchOne($0, sql: "SELECT id FROM email WHERE id = ?", arguments: [n]) } == n)
        await suspending.value
        await ctx.stop()
    }

    // MARK: Codex P2: draft uploads and lifecycle

    /// A 429 on the suspend's draft pass is waited for: the resume doesn't upload before `Retry-After`.
    @Test func aBusyAnswerToTheSuspendsDraftPassIsWaitedFor() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        server.with { $0.busyRequests = 1; $0.busyRetryAfter = 60 }
        await ctx.suspend()
        await ctx.resume()
        #expect(await ctx.holdsAutomaticUploads)
        #expect(try ctx.work.draft(d.id)?.isSynced == false)
        await ctx.stop()
    }

    /// A caller canceled while it waits for a running upload of the same draft starts no upload of its own.
    @Test func aCanceledWaiterStartsNoUpload() async throws {
        let ctx = try await context()
        var d = try await saved(ctx)
        server.with { $0.slow["Email/set"] = .milliseconds(300) }
        let id = d.id
        let first = Task { try await ctx.syncDraft(id) }
        try await waitFor("Email/set")
        d.body = "Edited"
        try await ctx.saveDraftLocally(d)
        let second = Task { try await ctx.syncDraft(id) }
        try await Task.sleep(for: .milliseconds(50))
        second.cancel()
        _ = try await first.value
        await #expect(throws: CancellationError.self) { try await second.value }
        await ctx.waitForSync()
        await ctx.stop()
    }

    // MARK: Codex P2: a rotated pair whose save failed

    /// The Keychain refused the rotated pair: it is saved on the next use, once the Keychain takes it.
    @Test func aRotatedPairWhoseSaveFailedIsSavedOnTheNextUse() async throws {
        let auth = SignInTests()
        let (_, c) = try await auth.signIn()
        let failing = Mutex(true)
        let saved = Mutex<[String]>([])
        let creds = Credentials(c, transport: auth.server) { next in
            if failing.withLock({ $0 }) { throw CocoaError(.fileWriteUnknown) }
            saved.withLock { $0.append(next.accessToken) }
        }
        await #expect(throws: (any Error).self) { try await creds.afterUnauthorized(c.accessToken) }
        let rotated = await creds.current
        #expect(rotated.accessToken != c.accessToken)
        failing.withLock { $0 = false }
        #expect(try await creds.bearer() == rotated.accessToken)
        #expect(saved.withLock { $0 } == [rotated.accessToken])
        _ = try await creds.bearer()
        #expect(saved.withLock { $0 }.count == 1)
    }

    // MARK: Calendar

    /// Codex P2: a listing of more than 50 pages is followed while each page's token is new.
    @Test func aListingOfMoreThanFiftyPagesIsFollowed() async throws {
        let cal = CalendarTests()
        for i in 0..<60 {
            cal.dav.put("e\(i).ics", CalendarTests.vevent("e\(i)", "20261202T150000Z", "20261202T160000Z", summary: "E\(i)"))
        }
        cal.dav.state.withLock { $0.pageSize = 1 }
        let ctx = try cal.context()
        try await ctx.syncCalendars(now: cal.now)
        #expect(try cal.items(ctx).count == 60)
        #expect(cal.dav.state.withLock { $0.listings } == 60)
    }

    /// AGY 26: a recurring event deleted on the server as the window moves is not asked for again.
    @Test func aDeletedRecurringEventIsNotFetchedAgain() async throws {
        let cal = CalendarTests()
        cal.dav.put("daily.ics", CalendarTests.vevent("daily", "20261201T170000Z", "20261201T173000Z", summary: "Standup",
                                                      extra: "RRULE:FREQ=DAILY;COUNT=2\r\n"))
        let ctx = try cal.context()
        try await ctx.syncCalendars(now: cal.now)
        cal.dav.delete("daily.ics")
        let before = cal.dav.state.withLock { $0.multigets.count }
        try await ctx.syncCalendars(now: cal.now.addingTimeInterval(40 * 86_400))
        #expect(cal.dav.state.withLock { Array($0.multigets.dropFirst(before)) }.flatMap { $0 }.isEmpty)
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM event") } == 0)
    }
}
