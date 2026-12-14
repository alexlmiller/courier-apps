import Foundation
import GRDB
import Synchronization
import Testing
@testable import MailCore

/// The phase 1 loop (PLAN.md "Build order"): receive, read, archive, draft, send, kill and restart,
/// reconnect, against an in-memory JMAP server.
@Suite struct CoreLoopTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-tests-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    func context(_ transport: (any HTTPTransport)? = nil) throws -> AccountContext {
        try AccountContext(id: "test", directory: dir,
                           client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: transport ?? server))
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    func inbox(_ ctx: AccountContext) throws -> [ThreadSummary] {
        try ctx.mail.read { db in try db.threads(in: "mb-inbox") }
    }

    func count(_ ctx: AccountContext, _ sql: String) throws -> Int {
        try ctx.mail.read { try Int.fetchOne($0, sql: sql) ?? 0 }
    }

    // MARK: Receive

    @Test func firstSyncPagesThroughEverything() async throws {
        for i in 0..<450 { server.deliver(subject: "m\(i)", at: t0.addingTimeInterval(Double(i))) }
        server.deliver(subject: "old", at: t0.addingTimeInterval(-100_000), mailbox: "mb-archive")
        let ctx = try context()
        await sync(ctx)
        #expect(try count(ctx, "SELECT COUNT(*) FROM email") == 451)
        #expect(try inbox(ctx).count == 200) // the first keyset page of the list
        #expect(try inbox(ctx).first?.subject == "m449")
        #expect(try ctx.mail.read { try $0.meta(MetaKey.firstSyncCursor) } == nil)
        #expect(await ctx.status == .idle)
    }

    /// Mail that arrives while the keyed pages are read, newer than any page, is caught by the `/changes` from the
    /// states recorded before the first page (design.md "First sync", step 4).
    @Test func firstSyncSeesMailThatArrivesDuringIt() async throws {
        for i in 0..<250 { server.deliver(subject: "m\(i)", at: t0.addingTimeInterval(Double(i))) }
        let during = DeliverDuringKeyedPages(server: server, at: t0.addingTimeInterval(10_000))
        let ctx = try context(during)
        await sync(ctx)
        let late = try #require(during.delivered.withLock { $0 })
        #expect(try count(ctx, "SELECT COUNT(*) FROM email WHERE id = '\(late)'") == 1)
    }

    @Test func killDuringFirstSyncResumesWhereItStopped() async throws {
        for i in 0..<650 { server.deliver(subject: "m\(i)", at: t0.addingTimeInterval(Double(i))) }
        do {
            let ctx = try context()
            // Let the state snapshot, the inbox page and one keyed page through, then cut the network: the
            // fourth API request fails, whatever the timing.
            server.with { $0.offlineAfter = 3 }
            await ctx.requestSync()
            await ctx.waitForSync()
            #expect(server.with { $0.requests.count } == 3)
            await ctx.stop()
            #expect(try ctx.mail.read { try $0.meta(MetaKey.emailState) } == nil)
        }
        server.with { $0.offline = false }
        let reopened = try context()
        await sync(reopened)
        #expect(try count(reopened, "SELECT COUNT(*) FROM email") == 650)
        #expect(try reopened.mail.read { try $0.meta(MetaKey.emailState) } != nil)
    }

    /// Review round 5: a full first-sync page whose messages were all deleted before the get must not end
    /// the listing.
    @Test func aPageDeletedBetweenQueryAndGetDoesNotEndFirstSync() async throws {
        for i in 0..<301 { server.deliver(subject: "m\(i)", at: t0.addingTimeInterval(Double(i)), mailbox: "mb-archive") }
        server.with { $0.destroyAfterKeyedQuery = 200 }
        let ctx = try context()
        await sync(ctx)
        #expect(await ctx.status == .idle)
        #expect(try count(ctx, "SELECT COUNT(*) FROM email") == 101)
        #expect(server.with { $0.emails.count } == 101)
    }

    @Test func deltaSyncAppliesArrivalsChangesAndDeletes() async throws {
        let a = server.deliver(subject: "a", at: t0)
        let b = server.deliver(subject: "b", at: t0.addingTimeInterval(1))
        let ctx = try context()
        await sync(ctx)
        server.setKeyword(a, "$seen", true)
        server.destroy(b)
        let c = server.deliver(subject: "c", at: t0.addingTimeInterval(2))
        await sync(ctx)
        let rows = try inbox(ctx)
        #expect(rows.map(\.subject) == ["c", "a"])
        #expect(rows.last?.unreadCount == 0)
        #expect(try count(ctx, "SELECT COUNT(*) FROM email WHERE id = '\(c)'") == 1)
    }

    @Test func cannotCalculateChangesReconciles() async throws {
        let a = server.deliver(subject: "a", at: t0)
        let b = server.deliver(subject: "b", at: t0.addingTimeInterval(1))
        let ctx = try context()
        await sync(ctx)
        server.destroy(a)
        server.setKeyword(b, "$flagged", true)
        server.deliver(subject: "c", at: t0.addingTimeInterval(2))
        server.compactLog()
        await sync(ctx)
        #expect(try inbox(ctx).map(\.subject) == ["c", "b"])
        #expect(try inbox(ctx).last?.flagged == true)
    }

    /// Review round 7: a reconcile asked for every submission in one `/get`, over the server's 500 limit.
    @Test func moreSubmissionsThanOneGetHoldsReconcileInPages() async throws {
        let a = server.deliver(subject: "a", at: t0)
        let ctx = try context()
        await sync(ctx)
        server.with { s in
            for i in 0..<501 { s.submissions["s-\(i)"] = (a, "id-me") }
            FakeJMAPServer.log(&s, "EmailSubmission", "s-500")
        }
        server.compactLog()
        await sync(ctx)
        #expect(try count(ctx, "SELECT COUNT(*) FROM submission") == 501)
        #expect(await ctx.status == .idle)
    }

    // MARK: Read and archive

    @Test func readAndArchiveApplyAtOnceAndReachTheServer() async throws {
        let a = server.deliver(subject: "a", at: t0, body: "Lunch on Friday?")
        let ctx = try context()
        await sync(ctx)
        let thread = try #require(try inbox(ctx).first)

        try await ctx.fetchBody(a)
        #expect(try ctx.mail.read { try $0.bodyText(a) } == "Lunch on Friday?")

        try await ctx.setSeen(threadId: thread.id, true)
        try await ctx.archive(threadIds: [thread.id])
        #expect(try inbox(ctx).isEmpty) // before any network
        await ctx.waitForSync()
        let onServer = try #require(server.with { $0.emails[a] })
        #expect(onServer.mailboxIds == ["mb-archive"])
        #expect(onServer.keywords.contains("$seen"))
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
    }

    @Test func offlineArchiveWaitsInTheOutboxAndNeverComesBack() async throws {
        let a = server.deliver(subject: "a", at: t0)
        let ctx = try context()
        await sync(ctx)
        let thread = try #require(try inbox(ctx).first)

        server.with { $0.failBefore = ["Email/set"] }
        try await ctx.archive(threadIds: [thread.id])
        await ctx.waitForSync()
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 1)
        if case .offline = await ctx.status {} else { Issue.record("expected offline") }

        // A server change to the same message arrives while the command is pending.
        server.setKeyword(a, "$flagged", true)
        try await ctx.deltaSync()
        #expect(try inbox(ctx).isEmpty)

        server.with { $0.failBefore = [] }
        await ctx.reconnect()
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-archive"])
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
        #expect(try ctx.mail.read { try $0.threads(in: "mb-archive") }.first?.flagged == true)
    }

    @Test func archiveSurvivesARestartBeforeItIsSent() async throws {
        let a = server.deliver(subject: "a", at: t0)
        do {
            let ctx = try context()
            await sync(ctx)
            server.with { $0.offline = true }
            try await ctx.archive(threadIds: [try #require(try inbox(ctx).first).id])
            await ctx.waitForSync()
            await ctx.stop()
        }
        server.with { $0.offline = false }
        let ctx = try context()
        #expect(try inbox(ctx).isEmpty)
        await sync(ctx)
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-archive"])
    }

    // MARK: Drafts

    @Test func draftReplacementDestroysTheOldVersionOnlyAfterTheNewOneIsConfirmed() async throws {
        let ctx = try context()
        await sync(ctx)
        var d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "v1")
        try await ctx.saveDraftLocally(d)
        let v1 = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)

        d.body = "v2"
        try await ctx.saveDraftLocally(d)
        server.with { $0.failBefore = ["Email/set"] }
        await #expect(throws: JMAPError.self) { try await ctx.syncDraft(d.id) }
        #expect(server.with { $0.emails[v1] } != nil) // the old version is still there

        server.with { $0.failBefore = [] }
        let synced = try #require(try await ctx.syncDraft(d.id))
        let v2 = try #require(synced.serverEmailId)
        #expect(v2 != v1)
        #expect(server.with { $0.emails[v1] } == nil)
        #expect(server.with { $0.emails[v2]?.body } == "v2")
        #expect(synced.staleEmailIds.isEmpty)
    }

    @Test func aLostDraftCreateIsFoundBeforeCreatingAgain() async throws {
        let ctx = try context()
        await sync(ctx)
        let d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "v1")
        try await ctx.saveDraftLocally(d)
        server.with { $0.dropAfter = ["Email/set"] }
        await #expect(throws: JMAPError.self) { try await ctx.syncDraft(d.id) }
        server.with { $0.dropAfter = [] }
        let synced = try #require(try await ctx.syncDraft(d.id))
        let drafts = server.with { $0.emails.values.filter { $0.mailboxIds.contains("mb-drafts") } }
        #expect(drafts.map(\.id) == [synced.serverEmailId])
    }

    // MARK: Send

    @Test func sendMovesTheDraftToSentAndClearsLocalWork() async throws {
        let ctx = try context()
        await sync(ctx)
        let d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello")
        try await ctx.saveDraftLocally(d)
        let intent = try await ctx.send(draftId: d.id)
        #expect(intent.state == .submitted)
        let emailId = intent.emailId
        #expect(server.with { $0.emails[emailId]?.mailboxIds } == ["mb-sent"])
        #expect(server.with { $0.submissions.count } == 1)
        #expect(try ctx.work.drafts().isEmpty)
        #expect(try ctx.work.intents().isEmpty)
        await ctx.waitForSync()
        #expect(try ctx.mail.read { try $0.threads(in: "mb-sent") }.count == 1)
    }

    /// Blind copies go in the Email as `bcc`, from which the server takes them into the envelope; a draft with only
    /// blind copies has recipients.
    @Test func blindCopiesGoToTheServerAndCountAsRecipients() async throws {
        let ctx = try context()
        await sync(ctx)
        var d = Draft(subject: "Receipt", body: "Attached")
        d.bcc = [EmailAddress(email: "expenses@example.test")]
        try await ctx.saveDraftLocally(d)
        let intent = try await ctx.send(draftId: d.id)
        let sent = try #require(server.with { $0.createArgs[intent.emailId] })
        #expect(sent["bcc"] == [["email": "expenses@example.test"]] && sent["cc"] == nil)
        #expect(server.with { $0.submissions.count } == 1)

        var copy = d
        copy.bcc = [EmailAddress(email: "lee@example.test")]
        #expect(!copy.sameContent(as: d), "changing a blind copy is a change to save")
        copy.bcc = []
        d.bcc = nil
        #expect(copy.sameContent(as: d) && !copy.hasRecipients, "no blind copies, however stored, is the same")
    }

    /// Review round 7: with the outbound extension a send is finished only when the server accepts it. The server's
    /// own Sent copy replaces the submitted Email, so Sent holds one copy.
    @Test func anAcceptedSendLeavesOneSentCopyAndClearsLocalWork() async throws {
        server.with { $0.outbound = true }
        let ctx = try context()
        await sync(ctx)
        let d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello")
        try await ctx.saveDraftLocally(d)
        let intent = try await ctx.send(draftId: d.id)
        #expect(intent.state == .submitted)
        await ctx.waitForSync()
        #expect(try ctx.work.intents().map(\.state) == [.submitted])
        #expect(try ctx.work.drafts().map(\.id) == [d.id])
        let submission = try #require(intent.submissionId)
        let sentCopy = try #require(server.finishSend(submission, "accepted"))
        await sync(ctx)
        #expect(try ctx.work.intents().isEmpty)
        #expect(try ctx.work.drafts().isEmpty)
        let sent = try ctx.mail.read { try String.fetchAll($0, sql: "SELECT email_id FROM email_mailbox WHERE mailbox_id = 'mb-sent'") }
        #expect(sent == [sentCopy])
    }

    /// Review round 7: a rejection reached after the submission was created showed nothing and left the message
    /// in Sent. It comes back as a failed send, with its draft, and sending again is a new submission.
    @Test func aRejectedSendShowsAsFailedAndKeepsItsDraft() async throws {
        server.with { $0.outbound = true }
        let ctx = try context()
        await sync(ctx)
        let d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello")
        try await ctx.saveDraftLocally(d)
        let intent = try await ctx.send(draftId: d.id)
        await ctx.waitForSync()
        server.finishSend(try #require(intent.submissionId), "failed", error: "Recipient suppressed")
        await sync(ctx)
        let failed = try #require(try ctx.work.intents().first)
        #expect(failed.state == .failed)
        #expect(failed.error == "Recipient suppressed")
        #expect(try ctx.work.drafts().map(\.id) == [d.id])
        #expect(try ctx.mail.read { try $0.threads(in: "mb-sent") }.isEmpty)
        #expect(try ctx.mail.read { try $0.threads(in: "mb-drafts") }.count == 1)

        let again = try await ctx.resend(intentId: failed.id)
        #expect(again.state == .submitted)
        #expect(server.with { $0.submissions.count } == 2)
        #expect(try ctx.work.intents().map(\.id) == [again.id])
    }

    /// An outcome the server can't establish is shown, and nothing sends it again.
    @Test func aSendTheServerCallsUnknownIsShownAndNotResent() async throws {
        server.with { $0.outbound = true }
        let ctx = try context()
        await sync(ctx)
        let d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello")
        try await ctx.saveDraftLocally(d)
        let intent = try await ctx.send(draftId: d.id)
        await ctx.waitForSync()
        server.finishSend(try #require(intent.submissionId), "unknown", error: "Lease expired")
        await sync(ctx)
        await sync(ctx)
        #expect(try ctx.work.intents().map(\.state) == [.unknown])
        #expect(server.with { $0.submissions.count } == 1)
    }

    @Test func aTimedOutSendIsUnknownAndNeverRetried() async throws {
        let ctx = try context()
        await sync(ctx)
        let d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello")
        try await ctx.saveDraftLocally(d)
        server.with { $0.dropAfter = ["EmailSubmission/set"] }
        let intent = try await ctx.send(draftId: d.id)
        #expect(intent.state == .unknown)
        server.with { $0.dropAfter = [] }

        await sync(ctx)
        await sync(ctx)
        #expect(server.with { $0.submissions.count } == 1) // the server committed it once, and only once
        #expect(server.with { $0.requests.filter { $0.contains("EmailSubmission/set") }.count } == 1)
        #expect(try ctx.work.intents().map(\.state) == [.unknown])
        #expect(try ctx.work.draft(d.id) != nil) // the draft stays until the user decides
    }

    /// Review round 5: a resend that fails before its request must leave the unknown send on screen.
    @Test func aResendThatFailsBeforeSendingKeepsTheUnknownSend() async throws {
        let ctx = try context()
        await sync(ctx)
        let d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello")
        try await ctx.saveDraftLocally(d)
        server.with { $0.dropAfter = ["EmailSubmission/set"] }
        let first = try await ctx.send(draftId: d.id)
        #expect(first.state == .unknown)
        server.with { $0.dropAfter = [] }
        // The draft lost its recipients meanwhile, so the resend stops before any request.
        var edited = try #require(try ctx.work.draft(d.id))
        edited.to = []
        try await ctx.saveDraftLocally(edited)
        await #expect(throws: SendError.self) { try await ctx.resend(intentId: first.id) }
        #expect(try ctx.work.intents().map(\.id) == [first.id])
        #expect(try ctx.work.intents().map(\.state) == [.unknown])

        // Back online, the resend replaces it with one new submission.
        edited.to = d.to
        try await ctx.saveDraftLocally(edited)
        let second = try await ctx.resend(intentId: first.id)
        #expect(second.state == .submitted)
        #expect(try ctx.work.intents().isEmpty)
        #expect(server.with { $0.submissions.count } == 2)
    }

    /// Review round 5: going to the background held a blind 5 s task. Suspending now sends pending commands
    /// and drafts before it returns.
    @Test func suspendSendsPendingWorkFirst() async throws {
        server.deliver(subject: "a", at: t0)
        let ctx = try context()
        await sync(ctx)
        let thread = try #require(try ctx.mail.read { try $0.threads(in: "mb-inbox") }.first)
        // Queued while offline, so the suspend's own flush is what sends them.
        server.with { $0.offline = true }
        _ = try await ctx.archive(threadIds: [thread.id])
        try await ctx.saveDraftLocally(Draft(subject: "later", body: "x"))
        await ctx.waitForSync()
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 1)
        server.with { $0.offline = false }
        await ctx.suspend()
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
        #expect(try ctx.work.drafts().allSatisfy(\.isSynced))
        #expect(server.with { $0.emails.values.contains { $0.subject == "later" } })
    }

    @Test func aKillMidSendIsUnknownAfterRestart() async throws {
        do {
            let ctx = try context()
            await sync(ctx)
            try ctx.work.save(Draft(id: "d1", body: "x"))
            try ctx.work.insert(SendIntent(id: "i1", draftId: "d1", emailId: "e1", state: .sending, createdAt: Date()))
        }
        let ctx = try context()
        #expect(try ctx.work.intents().map(\.state) == [.unknown])
        #expect(await ctx.heldAfterRestore == 0)
    }

    @Test func aRestoredDeviceHoldsOpenSends() async throws {
        do {
            let ctx = try context()
            await sync(ctx)
            try ctx.work.save(Draft(id: "d1", body: "x"))
            try ctx.work.insert(SendIntent(id: "i1", draftId: "d1", emailId: "e1", state: .unknown, createdAt: Date()))
        }
        // A restore brings back work.sqlite (backed up) without mail.sqlite (excluded).
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: dir.appending(path: "cache/mail.sqlite\(suffix)"))
        }
        let ctx = try context()
        #expect(try ctx.work.intents().map(\.state) == [.held])
        #expect(await ctx.heldAfterRestore == 1)
        #expect(try ctx.work.draft("d1") != nil)
        await sync(ctx)
        #expect(server.with { $0.submissions.isEmpty })
    }

    @Test func mailFilesAreExcludedFromBackupAndWorkIsNot() throws {
        let ctx = try context()
        // The cache folder is excluded as a folder, so a WAL file SQLite recreates inside it is too.
        let cache = try dir.appending(path: "cache").resourceValues(forKeys: [.isExcludedFromBackupKey])
        let workDir = try dir.appending(path: "work").resourceValues(forKeys: [.isExcludedFromBackupKey])
        let work = try dir.appending(path: "work/work.sqlite").resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(cache.isExcludedFromBackup == true)
        #expect(workDir.isExcludedFromBackup != true)
        #expect(work.isExcludedFromBackup != true)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "work/work.sqlite-wal").path))
        _ = ctx
    }
}

extension SendIntent {
    init(id: String, draftId: String, emailId: String, state: SendState, createdAt: Date) {
        self.init(id: id, draftId: draftId, emailId: emailId, state: state, submissionId: nil, error: nil, createdAt: createdAt)
    }
}

/// Delivers one message into the fake server when the second keyed `Email/query` page goes out: the pages are past
/// its time by then, so only `/changes` can bring it.
final class DeliverDuringKeyedPages: HTTPTransport {
    let server: FakeJMAPServer
    let at: Date
    let delivered = Mutex<String?>(nil)
    let keyedPages = Mutex(0)

    init(server: FakeJMAPServer, at: Date) { self.server = server; self.at = at }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let body = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""
        if body.contains("Email/query"), !body.contains("inMailbox"), keyedPages.withLock({ $0 += 1; return $0 }) == 2 {
            let id = server.deliver(subject: "late", at: at)
            delivered.withLock { $0 = id }
        }
        return try await server.send(request)
    }
}
