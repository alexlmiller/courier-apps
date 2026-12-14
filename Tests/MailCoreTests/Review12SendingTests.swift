import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Review round 11 findings on sending, drafts, the outbox, sync and the context's lifecycle (design.md "Drafts",
/// "Sending", "Optimistic actions", "Staying current", "Accounts").
@Suite struct Review12SendingTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-r12s-\(UUID().uuidString)")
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

    /// Another device sends the server Email `id`, filing it in Sent (or, `filed: false`, its filing fails and it
    /// stays a draft).
    func sendElsewhere(_ id: String, filed: Bool = true) {
        server.with { s in
            s.submissions["s-other"] = (id, "id-me")
            FakeJMAPServer.log(&s, "EmailSubmission", "s-other")
            if filed {
                s.emails[id]?.mailboxIds = ["mb-sent"]
                s.emails[id]?.keywords.remove("$draft")
                FakeJMAPServer.log(&s, "Email", id)
            }
        }
    }

    func waitFor(_ method: String) async throws {
        for _ in 0..<400 where !server.with({ $0.requests.contains { $0.contains(method) } }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(server.with { $0.requests.contains { $0.contains(method) } })
    }

    // MARK: Codex P1 1: the submission state is read before the query

    /// A submission another device makes between the check's query and its get is caught: the create is conditioned
    /// on the state from before the query, so it is refused, and the look again holds the send.
    @Test func aSubmissionBetweenTheQueryAndTheGetHoldsTheSend() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let emailId = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        server.with { $0.submitAfterQuery = emailId }
        let held = try await ctx.send(draftId: d.id)
        #expect(held.state == .held)
        #expect(server.with { Array($0.submissions.keys) } == ["s-between"])
        await ctx.stop()
    }

    // MARK: Codex P1 2: the version a save replaces

    /// A draft edited here whose earlier server copy another device sent and the server removed (as a server that
    /// replaces the sent copy with its own does) is held: its new copy has never been sent, but the message has.
    @Test func anEditedDraftWhosePriorCopyVanishedIsHeld() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let first = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        await ctx.waitForSync()
        var edited = d
        edited.body = "Hello, edited"
        try await ctx.saveDraftLocally(edited)
        server.destroy(first)
        let held = try await ctx.send(draftId: d.id)
        #expect(held.state == .held)
        #expect(server.with { $0.submissions.isEmpty })
        await ctx.stop()
    }

    /// The same when a save in the background (the composer closing, a sync) replaced the vanished copy before Send:
    /// the cleanup that found it gone keeps that for the send, which holds.
    @Test func aVanishedCopyABackgroundSaveFoundHoldsTheSend() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let first = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        await ctx.waitForSync()
        var edited = d
        edited.body = "Hello, edited"
        try await ctx.saveDraftLocally(edited)
        server.destroy(first)
        _ = try await ctx.syncDraft(d.id)
        #expect(try ctx.work.draft(d.id)?.versionsGone == [first])
        let held = try await ctx.send(draftId: d.id)
        #expect(held.state == .held)
        #expect(server.with { $0.submissions.isEmpty })
        // Send Now is the user's decision: it goes, and the next send of the draft is not held for it.
        let sent = try await ctx.resend(intentId: held.id)
        #expect(sent.state == .submitted)
        await ctx.stop()
    }

    /// An older copy is checked again with the new one: another device that sends it after the save's cleanup checked
    /// it (its filing failing, so it still looks like a draft, and the destroy refused) holds the send at the last check.
    @Test func thePriorCopySentDuringTheSaveHoldsTheSend() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let first = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        var edited = d
        edited.body = "Hello, edited"
        try await ctx.saveDraftLocally(edited)
        server.with { $0.refuseDestroy = [first] }
        let second = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        await ctx.waitForSync()
        #expect(try ctx.work.draft(d.id)?.staleEmailIds == [first])
        // Sent after the send's own cleanup looked at it, as the last check reads the new copy.
        server.with { $0.submitAfterGetOf = (second, first) }
        let held = try await ctx.send(draftId: d.id)
        #expect(held.state == .held)
        #expect(held.error == "Another device sent an earlier copy of it. Review it before sending.")
        #expect(server.with { Array($0.submissions.keys) } == ["s-late"])
        await ctx.stop()
    }

    // MARK: AGY P1 2: a create whose answer was lost

    /// A create whose answer was lost landed, and another device sent that copy and filed it in Sent: the send looks
    /// for it through the whole account and holds, rather than uploading a fresh copy and sending it again.
    @Test func aLostCreateAnotherDeviceSentHoldsTheSend() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        server.with { $0.dropAfter = ["Email/set"] }
        await #expect(throws: (any Error).self) { try await ctx.syncDraft(d.id) }
        server.with { $0.dropAfter = [] }
        #expect(try ctx.work.draft(d.id)?.pendingMessageId != nil)
        let landed = try #require(server.with { s in s.emails.values.first { $0.subject == "Hi" }?.id })
        sendElsewhere(landed)
        let held = try await ctx.send(draftId: d.id)
        #expect(held.state == .held)
        #expect(held.emailId == landed)
        #expect(server.with { Array($0.submissions.keys) } == ["s-other"])
        await ctx.stop()
    }

    /// The same, with the sent copy still a draft in Drafts (its filing failed): the save lets it go, and the send
    /// still holds.
    @Test func aLostCreateSentWithAFailedFilingHoldsTheSend() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        server.with { $0.dropAfter = ["Email/set"] }
        await #expect(throws: (any Error).self) { try await ctx.syncDraft(d.id) }
        server.with { $0.dropAfter = [] }
        let landed = try #require(server.with { s in s.emails.values.first { $0.subject == "Hi" }?.id })
        sendElsewhere(landed, filed: false)
        let held = try await ctx.send(draftId: d.id)
        #expect(held.state == .held)
        #expect(server.with { Array($0.submissions.keys) } == ["s-other"])
        #expect(server.with { $0.emails[landed] } != nil)
        await ctx.stop()
    }

    /// A lost create that landed and no one sent is a stale version as before: the send goes, once.
    @Test func aLostCreateNoOneSentDoesNotStopTheSend() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        server.with { $0.dropAfter = ["Email/set"] }
        await #expect(throws: (any Error).self) { try await ctx.syncDraft(d.id) }
        server.with { $0.dropAfter = [] }
        let sent = try await ctx.send(draftId: d.id)
        #expect(sent.state == .submitted)
        #expect(server.with { $0.submissions.count } == 1)
        #expect(server.with { s in s.emails.values.filter { $0.subject == "Hi" }.count } == 1)
        await ctx.stop()
    }

    // MARK: Codex P1 4: a restored offline send

    /// A send queued offline before its draft ever reached the server, restored onto another device while the original
    /// sent it: Send Now on the restored copy names the queued send's key, so the server answers with the send already
    /// made.
    @Test func aRestoredOfflineSendKeepsItsKey() async throws {
        server.with { $0.outbound = true }
        let ctx = try await context()
        let d = try await saved(ctx)
        server.with { $0.offline = true }
        let queued = try await ctx.send(draftId: d.id)
        #expect(queued.state == .queued)
        // The original device sent it under that key.
        server.with { s in
            s.offline = false
            s.submissions["s-orig"] = ("e-orig", "id-me")
            s.sendStates["s-orig"] = ("accepted", nil, nil)
            s.idempotency[queued.id] = "s-orig"
        }
        #expect(try ctx.work.recover(restored: true) == 1)
        let again = try await ctx.resend(intentId: queued.id)
        #expect(server.with { $0.submissionCreates.last?["idempotencyAliases"] } == .strings([queued.id]))
        #expect(again.submissionId == "s-orig")
        #expect(server.with { Array($0.submissions.keys) } == ["s-orig"])
        await ctx.stop()
    }

    // MARK: Codex P1 6, AGY P1 3: a send in its checks when the account's removal starts

    /// The account's removal starting while a send waits on its checks stops it, and `stopWork` returns only once it
    /// has: nothing is submitted.
    @Test func aSendInItsChecksWhenRemovalStartsNeverGoes() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        _ = try await ctx.syncDraft(d.id)
        await ctx.waitForSync()
        server.with { $0.slow["EmailSubmission/query"] = .seconds(3); $0.requests = [] }
        let send = Task { try await ctx.send(draftId: d.id) }
        try await waitFor("EmailSubmission/query")
        await ctx.stopWork()
        #expect(await ctx.directSends.isEmpty)
        let outcome = await send.result
        #expect((try? outcome.get()) == nil)
        #expect(server.with { $0.submissions.isEmpty })
        #expect(!server.with { $0.requests.contains { $0.contains("EmailSubmission/set") } })
        try await ctx.close()
    }

    // MARK: Codex P2: Undo after a batch that never left

    /// A bulk action whose second batch never connected: Undo takes that patch back out of the outbox, so the inverse
    /// can't clear a star another device set on the same message.
    @Test func undoCancelsAPatchWhoseBatchNeverLeft() async throws {
        let a = server.deliver(subject: "a", at: t0)
        let b = server.deliver(subject: "b", at: t0.addingTimeInterval(60))
        server.with { $0.maxObjectsInSet = 1 }
        let ctx = try await context()
        let threads = try ctx.mail.read { try $0.threads(in: "mb-inbox") }.map(\.id).sorted()
        #expect(threads.count == 2)
        server.with { $0.offlineAfterEmailSets = 1 }
        // Another device stars b on its own; this one hasn't synced it.
        server.setKeyword(b, "$flagged", true)
        let record = try #require(try await ctx.setFlagged(threadIds: threads, true))
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.keywords.contains("$flagged") } == true)
        try await ctx.undo(record)
        server.with { $0.offline = false }
        await sync(ctx)
        #expect(server.with { $0.emails[a]?.keywords.contains("$flagged") } == false)
        #expect(server.with { $0.emails[b]?.keywords.contains("$flagged") } == true)
        await ctx.stop()
    }

    // MARK: Codex P2: Send and Done

    /// Send and Done archives the inbox messages there were when the user sent: a reply that arrives while the send is
    /// out stays in the inbox.
    @Test @MainActor func sendAndDoneLeavesAReplyThatArrivedDuringTheSend() async throws {
        let first = server.deliver(subject: "Lease", at: t0)
        let thread = try #require(server.with { $0.emails[first]?.threadId })
        let ctx = try await context()
        let model = AccountModel(record: AccountRecord(id: "test", sessionURL: server.sessionURL, username: "u", name: "n"), context: ctx)
        model.start()
        model.selectedMailbox = .role("inbox")
        for _ in 0..<200 where !model.rows.contains(where: { $0.id == thread }) { try await Task.sleep(for: .milliseconds(5)) }
        model.selection = thread
        for _ in 0..<200 where model.messages.first?.threadId != thread { try await Task.sleep(for: .milliseconds(5)) }
        var reply = try #require(model.replyDraft())
        reply.body = "Yes." + reply.body
        server.with { $0.slow["EmailSubmission/set"] = .milliseconds(300) }
        let send = Task { await model.sendAndDone(reply) }
        try await waitFor("EmailSubmission/set")
        let late = server.deliver(subject: "Re: Lease", at: t0.addingTimeInterval(60), thread: thread)
        await sync(ctx)
        #expect(try ctx.mail.read { try $0.emailIds(inThread: thread, mailbox: "mb-inbox") }.contains(late))
        #expect(await send.value)
        await model.settle()
        await ctx.waitForSync()
        #expect(server.with { $0.emails[first]?.mailboxIds } == ["mb-archive"])
        #expect(server.with { $0.emails[late]?.mailboxIds } == ["mb-inbox"])
        await ctx.stop()
    }

    // MARK: Codex P2: a send the server holds

    /// A send the server holds after a restore shows as held with the reason, and Send Now cancels the held submission
    /// before it sends again, so the held one can't also go out later.
    @Test func sendNowOnAServerHeldSendCancelsItFirst() async throws {
        server.with { $0.outbound = true }
        let ctx = try await context()
        let d = try await saved(ctx)
        let sent = try await ctx.send(draftId: d.id)
        let sub = try #require(sent.submissionId)
        server.with { s in s.sendStates[sub] = ("held", nil, nil); FakeJMAPServer.log(&s, "EmailSubmission", sub) }
        await sync(ctx)
        let held = try #require(try ctx.work.intents().first)
        #expect(held.state == .held)
        #expect(held.error == AccountContext.serverHeld)
        let again = try await ctx.resend(intentId: held.id)
        #expect(again.state == .submitted)
        #expect(server.with { $0.canceled } == [sub])
        #expect(server.with { $0.submissions.count } == 2)
        #expect(again.submissionId != sub)
        await ctx.stop()
    }

    /// Keep as Draft on a send the server holds cancels it there, then keeps the draft.
    @Test func keepAsDraftOnAServerHeldSendCancelsIt() async throws {
        server.with { $0.outbound = true }
        let ctx = try await context()
        let d = try await saved(ctx)
        let sub = try #require(try await ctx.send(draftId: d.id).submissionId)
        server.with { s in s.sendStates[sub] = ("held", nil, nil); FakeJMAPServer.log(&s, "EmailSubmission", sub) }
        await sync(ctx)
        let held = try #require(try ctx.work.intents().first)
        #expect(try await ctx.dismiss(intentId: held.id) != nil)
        #expect(server.with { $0.canceled } == [sub])
        #expect(try ctx.work.intents().isEmpty)
        await ctx.stop()
    }

    /// One the server has moved on since (`cannotUnsend`) is followed again, and nothing more is sent.
    @Test func sendNowOnAHeldSendTheServerMovedOnSendsNothing() async throws {
        server.with { $0.outbound = true }
        let ctx = try await context()
        let d = try await saved(ctx)
        let sub = try #require(try await ctx.send(draftId: d.id).submissionId)
        server.with { s in s.sendStates[sub] = ("held", nil, nil); FakeJMAPServer.log(&s, "EmailSubmission", sub) }
        await sync(ctx)
        let held = try #require(try ctx.work.intents().first)
        server.with { $0.sendStates[sub] = ("sending", nil, nil) }
        let after = try await ctx.resend(intentId: held.id)
        #expect(after.state == .submitted)
        #expect(server.with { $0.submissions.count } == 1)
        await ctx.stop()
    }

    // MARK: Codex P2: maxCallsInRequest

    /// Delta sync packs its calls within the server's `maxCallsInRequest`, down to one call a request.
    @Test(arguments: [8, 2]) func deltaSyncKeepsWithinMaxCallsInRequest(limit: Int) async throws {
        server.deliver(subject: "one", at: t0)
        let first = try await context()
        try await first.close()
        server.with { $0.maxCallsInRequest = limit; $0.requests = [] }
        server.deliver(subject: "two", at: t0.addingTimeInterval(60))
        let ctx = try open()
        try await ctx.deltaSync()
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM email") } == 2)
        #expect(server.with { $0.requests.allSatisfy { $0.count <= limit } })
        try await ctx.close()
    }

    // MARK: Codex P2, AGY P2 11: suspension and the lifecycle

    /// Suspended, a reconnect (the network coming back) starts nothing: the resume syncs.
    @Test func aReconnectWhileSuspendedSyncsNothing() async throws {
        let ctx = try await context()
        await ctx.suspend()
        let asked = server.with { $0.requests.count }
        await ctx.reconnect()
        await ctx.waitForSync()
        #expect(server.with { $0.requests.count } == asked)
        await ctx.resume()
        await ctx.waitForSync()
        #expect(server.with { $0.requests.count } > asked)
        await ctx.stop()
    }

    /// The suspension's flush waits for `Retry-After` like any other request.
    @Test func theSuspensionFlushWaitsForRetryAfter() async throws {
        server.deliver(subject: "a", at: t0)
        let ctx = try await context()
        let thread = try #require(try ctx.mail.read { try $0.threads(in: "mb-inbox") }.first?.id)
        server.with { $0.busyRequests = 1; $0.busyRetryAfter = 60 }
        _ = try await ctx.archive(threadIds: [thread])
        await ctx.waitForSync()
        #expect(await ctx.status == .syncing("Waiting for the server"))
        let asked = server.with { $0.requests.count }
        await ctx.suspend()
        #expect(server.with { $0.requests.count } == asked)
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 1)
        try await ctx.close()
    }

    /// A sync the account's removal cuts off schedules no retry and shows no failure.
    @Test func aSyncStoppedByRemovalSchedulesNoRetry() async throws {
        let ctx = try await context()
        server.with { $0.slow["Email/changes"] = .milliseconds(400); $0.requests = [] }
        await ctx.requestSync()
        try await waitFor("Email/changes")
        await ctx.stopWork()
        #expect(await ctx.retryTask == nil)
        #expect(await ctx.status == .syncing("Syncing"))
        try await ctx.close()
    }

    /// A suspend overtaken by a resume and then another suspend leaves the sync to the last resume: nothing syncs while
    /// suspended.
    @Test func suspendResumeSuspendStartsNoSync() async throws {
        server.deliver(subject: "a", at: t0)
        let ctx = try await context()
        let thread = try #require(try ctx.mail.read { try $0.threads(in: "mb-inbox") }.first?.id)
        await ctx.stop()
        // Queued offline, so the suspend's own flush sends it.
        server.with { $0.offline = true }
        _ = try await ctx.setFlagged(threadIds: [thread], true)
        await ctx.waitForSync()
        server.with { $0.offline = false; $0.slow["Email/set"] = .milliseconds(300); $0.requests = [] }
        let first = Task { await ctx.suspend(step: 1) }
        try await Task.sleep(for: .milliseconds(50))
        await ctx.resume(step: 2)
        await ctx.suspend(step: 3)
        await first.value
        await ctx.waitForSync()
        #expect(server.with { $0.requests.contains { $0.contains("Email/set") } })
        #expect(server.with { $0.emails.values.first?.keywords.contains("$flagged") } == true)
        let asked = server.with { $0.requests.count }
        try await Task.sleep(for: .milliseconds(100))
        await ctx.waitForSync()
        #expect(server.with { $0.requests.count } == asked)
        #expect(await ctx.suspended)
        await ctx.stop()
    }

    // MARK: Codex P2: Retry-After as an HTTP-date

    @Test func retryAfterIsReadAsSecondsOrAnHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_445_412_360) // Wed, 21 Oct 2015 07:26:00 GMT
        #expect(RetryAfter.seconds("120", now: now) == 120)
        #expect(RetryAfter.seconds("Wed, 21 Oct 2015 07:28:00 GMT", now: now) == 120)
        #expect(RetryAfter.seconds("Wednesday, 21-Oct-15 07:28:00 GMT", now: now) == 120)
        #expect(RetryAfter.seconds("Wed Oct 21 07:28:00 2015", now: now) == 120)
        #expect(RetryAfter.seconds("Wed, 21 Oct 2015 07:00:00 GMT", now: now) == 0)
        #expect(RetryAfter.seconds("soon", now: now) == nil)
        #expect(RetryAfter.seconds(nil, now: now) == nil)
    }

    /// A busy answer whose `Retry-After` is a date keeps every trigger off until then.
    @Test func aRetryAfterDateIsHonored() async throws {
        let date = Date().addingTimeInterval(120)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        server.with { $0.busyRequests = 1; $0.busyRetryAfterHeader = f.string(from: date) }
        let ctx = try open()
        await sync(ctx)
        #expect(await ctx.status == .syncing("Waiting for the server"))
        let asked = server.with { $0.requests.count }
        await sync(ctx)
        await ctx.reconnect()
        await ctx.waitForSync()
        #expect(server.with { $0.requests.count } == asked)
        let wait = try #require(await ctx.notBefore)
        #expect(wait - ContinuousClock.now > .seconds(60))
        try await ctx.close()
    }

    // MARK: AGY P2 10, P3 2: extensions only another account has

    /// The outbound extension the session advertises only for another account is not named in `using`, and neither are
    /// settings or push registration asked of the mail account.
    @Test func extensionsOnlyAnotherAccountHasAreNeverNamed() async throws {
        server.with { $0.outbound = true; $0.settingsCapability = true; $0.apnsCapability = true; $0.extensionsOnOtherAccount = true }
        let ctx = try await context()
        let d = try await saved(ctx)
        #expect(try await ctx.send(draftId: d.id).state == .submitted)
        #expect(server.with { $0.usings.allSatisfy { !$0.contains(Capability.outbound) } })
        await #expect(throws: ServerSettingsError.unsupported) { try await ctx.serverSettings() }
        #expect(await ctx.pushAvailability()?.supported == false)
        await ctx.stop()
    }

    // MARK: AGY P3 3, 4

    /// A closed account's credentials give no token, of any kind.
    @Test func closedCredentialsGiveNoToken() async throws {
        let pasted = Credentials(Credential(accessToken: "pasted"), transport: server)
        let fresh = Credentials(Credential(accessToken: "a", refreshToken: "r", expiresAt: Date().addingTimeInterval(3600), clientId: "c",
                                           tokenEndpoint: URL(string: "https://jmap.example.test/token")), transport: server)
        for c in [pasted, fresh] {
            #expect(try await c.bearer() != "")
            await c.close()
            await #expect(throws: CancellationError.self) { try await c.bearer() }
        }
    }

    /// A lost send that did reach the server, then an edited Send Again: the lost key is not named, and the edit is
    /// a second message.
    @Test func anEditedRetryOfALandedLostSendIsANewMessage() async throws {
        server.with { $0.outbound = true }
        let ctx = try await context()
        let d = try await saved(ctx)
        _ = try await ctx.syncDraft(d.id)
        server.with { $0.dropAfter = ["EmailSubmission/set"] }
        let lost = try await ctx.send(draftId: d.id)
        #expect(lost.state == .unknown)
        server.with { $0.dropAfter = [] }
        #expect(server.with { $0.submissions.count } == 1)
        var edited = try #require(try ctx.work.draft(d.id))
        edited.to = [EmailAddress(email: "bob@example.test")]
        try await ctx.saveDraftLocally(edited)
        let again = try await ctx.resend(intentId: lost.id)
        #expect(again.state == .submitted)
        #expect(server.with { $0.submissionCreates.last?["idempotencyAliases"] } == nil)
        #expect(server.with { $0.submissions.count } == 2)
        await ctx.stop()
    }
}
