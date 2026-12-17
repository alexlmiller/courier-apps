import Foundation
import GRDB
import Testing
@testable import MailCore

/// Open tracking (design.md "Send and open tracking") against the fake server's tracking extension.
@Suite struct TrackingTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-tests-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    func context() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    /// Sends a draft, lets the server accept it, and returns its submission and the Sent copy.
    func sendAccepted(_ ctx: AccountContext, to: [String], track: Bool? = true) async throws -> (submission: String, sent: String) {
        var d = Draft(to: to.map { EmailAddress(name: "Dana Whitlock", email: $0) }, subject: "Lease", body: "Hello")
        d.track = track
        try await ctx.saveDraftLocally(d)
        let intent = try await ctx.send(draftId: d.id)
        await ctx.waitForSync()
        let submission = try #require(intent.submissionId)
        let sent = try #require(server.finishSend(submission, "accepted"))
        await sync(ctx)
        return (submission, sent)
    }

    @Test func aTrackedSendShowsItsOpensWithTheRecipientsName() async throws {
        server.with { $0.outbound = true; $0.tracking = true }
        let ctx = try context()
        await sync(ctx)
        let (submission, sent) = try await sendAccepted(ctx, to: ["dana@example.test"])
        #expect(server.with { $0.submissionCreates.last?["track"] } == true)
        #expect(server.with { $0.tracked } == [submission])

        server.recordOpen(submission, source: "apple-privacy", at: t0)
        await sync(ctx)
        #expect(try ctx.mail.read { try $0.readStatus([sent]) }.isEmpty)

        server.recordOpen(submission, source: "client", at: t0.addingTimeInterval(60))
        server.recordOpen(submission, source: "proxy", at: t0.addingTimeInterval(120))
        await sync(ctx)
        let status = try #require(try ctx.mail.read { try $0.readStatus([sent]) }[sent])
        #expect(status.opener?.email == "dana@example.test")
        #expect(status.opens.map(\.at) == [t0.addingTimeInterval(120), t0.addingTimeInterval(60)])

        let recent = try ctx.mail.read { try $0.recentOpens() }
        #expect(recent.map(\.emailId) == [sent, sent])
        #expect(recent.first?.subject == "Lease")
    }

    /// The Mac's Recent opens panel lists tracked sends, opened or not, newest activity first, with their counts.
    @Test func recentTrackedSendsCountOpensAndListUnopenedSends() async throws {
        server.with { $0.outbound = true; $0.tracking = true }
        let ctx = try context()
        await sync(ctx)
        let (opened, openedSent) = try await sendAccepted(ctx, to: ["dana@example.test"])
        let (_, quietSent) = try await sendAccepted(ctx, to: ["sam@example.test"])
        server.recordOpen(opened, source: "apple-privacy", at: Date().addingTimeInterval(3_600))
        server.recordOpen(opened, source: "client", at: Date().addingTimeInterval(7_200))
        server.recordOpen(opened, source: "proxy", at: Date().addingTimeInterval(7_260))
        await sync(ctx)
        let sends = try ctx.mail.read { try $0.recentTrackedSends() }
        #expect(sends.map(\.emailId) == [openedSent, quietSent])
        #expect(sends.map(\.opens) == [2, 0])
        #expect(sends.first?.recipients.map(\.email) == ["dana@example.test"])
        #expect(sends.last?.lastOpen == nil)
        // Stopping tracking keeps a send's earlier opens listed, but an unopened one is no longer "Unopened".
        try ctx.mail.write { try $0.execute(sql: "UPDATE tracked_send SET stopped = 1") }
        #expect(try ctx.mail.read { try $0.recentTrackedSends() }.map(\.emailId) == [openedSent])
    }

    @Test func aGroupSendsOpensNameNobody() async throws {
        server.with { $0.outbound = true; $0.tracking = true }
        let ctx = try context()
        await sync(ctx)
        let (submission, sent) = try await sendAccepted(ctx, to: ["dana@example.test", "sam@example.test"])
        server.recordOpen(submission, at: t0)
        await sync(ctx)
        let status = try #require(try ctx.mail.read { try $0.readStatus([sent]) }[sent])
        #expect(status.opener == nil)
        #expect(status.opens.count == 1)
    }

    @Test func trackingOffSendsNoTrackAndAServerWithoutItIsNeverAsked() async throws {
        server.with { $0.outbound = true; $0.tracking = true }
        let ctx = try context()
        await sync(ctx)
        _ = try await sendAccepted(ctx, to: ["dana@example.test"], track: nil)
        #expect(server.with { $0.submissionCreates.last?["track"] } == nil)

        let plain = FakeJMAPServer()
        plain.with { $0.outbound = true }
        let other = try AccountContext(id: "plain", directory: dir.appending(path: "plain"),
                                       client: JMAPClient(sessionURL: plain.sessionURL, token: "t", transport: plain))
        await other.requestSync()
        await other.waitForSync()
        let d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello")
        try await other.saveDraftLocally(d)
        _ = try await other.send(draftId: d.id)
        await other.waitForSync()
        #expect(plain.with { $0.submissionCreates.last?["track"] } == nil)
        #expect(!plain.with { $0.requests.joined() }.contains { $0.hasPrefix("TrackingEvent/") })
    }

    /// Opens outlive the server's submission record, which it retires before the events.
    @Test func opensSurviveTheSubmissionsRetirement() async throws {
        server.with { $0.outbound = true; $0.tracking = true }
        let ctx = try context()
        await sync(ctx)
        let (submission, sent) = try await sendAccepted(ctx, to: ["dana@example.test"])
        server.recordOpen(submission, at: t0)
        await sync(ctx)
        server.with { s in
            s.submissions[submission] = nil
            FakeJMAPServer.log(&s, "EmailSubmission", submission)
        }
        await sync(ctx)
        #expect(try ctx.mail.read { try $0.submission(submission) } == nil)
        #expect(try ctx.mail.read { try $0.readStatus([sent]) }[sent]?.opens.count == 1)
    }

    /// A compacted change log lists every event again.
    @Test func aCompactedLogListsEventsAgain() async throws {
        server.with { $0.outbound = true; $0.tracking = true }
        let ctx = try context()
        await sync(ctx)
        let (submission, sent) = try await sendAccepted(ctx, to: ["dana@example.test"])
        server.recordOpen(submission, at: t0)
        server.compactLog()
        server.recordOpen(submission, at: t0.addingTimeInterval(60))
        await sync(ctx)
        #expect(try ctx.mail.read { try $0.readStatus([sent]) }[sent]?.opens.count == 2)
    }

    @Test func anOpenKeepsItsDeviceAndAProxyHasNone() async throws {
        server.with { $0.outbound = true; $0.tracking = true }
        let ctx = try context()
        await sync(ctx)
        let (submission, sent) = try await sendAccepted(ctx, to: ["dana@example.test"])
        server.recordOpen(submission, at: t0, device: "phone")
        server.recordOpen(submission, source: "proxy", at: t0.addingTimeInterval(60))
        await sync(ctx)
        let status = try #require(try ctx.mail.read { try $0.readStatus([sent]) }[sent])
        #expect(status.opens == [ReadStatus.Open(at: t0.addingTimeInterval(60)), ReadStatus.Open(at: t0, device: "phone")])
    }

    @Test func stopTrackingSendsTrackFalseAloneAndStaysStopped() async throws {
        server.with { $0.outbound = true; $0.tracking = true }
        let ctx = try context()
        await sync(ctx)
        let (submission, sent) = try await sendAccepted(ctx, to: ["dana@example.test"])
        #expect(try ctx.mail.read { try $0.trackedSends([sent]) } == [sent: submission])

        try await ctx.stopTracking(submissionId: submission)
        #expect(try ctx.mail.read { try $0.trackedSends([sent]) }.isEmpty)
        await ctx.waitForSync()
        #expect(server.with { $0.untracked } == [submission])
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
        await sync(ctx)
        #expect(try ctx.mail.read { try $0.trackedSends([sent]) }.isEmpty)
    }

    @Test func aRefusedStopShowsTheSendTrackedAgain() async throws {
        server.with { $0.outbound = true; $0.tracking = true }
        let ctx = try context()
        await sync(ctx)
        let (submission, sent) = try await sendAccepted(ctx, to: ["dana@example.test"])
        server.with { $0.tracking = false }
        try await ctx.stopTracking(submissionId: submission)
        await ctx.waitForSync()
        #expect(server.with { $0.untracked }.isEmpty)
        #expect(try ctx.mail.read { try $0.trackedSends([sent]) } == [sent: submission])
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
    }

    @Test func remindIfNoReplyCreatesAReminderSnooze() async throws {
        server.with { $0.outbound = true; $0.snooze = true }
        let ctx = try context()
        await sync(ctx)
        let sent = try await sendAccepted(ctx, to: ["dana@example.test"]).sent
        let thread = try #require(server.with { $0.emails[sent]?.threadId })
        let until = t0.addingTimeInterval(86_400 * 400)
        try await ctx.remindIfNoReply(threadId: thread, until: until)
        await ctx.waitForSync()
        let made = try #require(server.with { Array($0.snoozes.values) }.first)
        #expect(made.threadId == thread)
        #expect(made.until == JMAPDate.format(until))
        #expect(made.returnOnReply)
        #expect(made.reminder)
        #expect(made.followUp)
        #expect(server.with { $0.requests.joined() }.contains("Snooze/set"))
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)

        // A second remind updates the existing snooze's time rather than silently keeping the old time.
        let later = until.addingTimeInterval(86_400 * 3)
        try await ctx.remindIfNoReply(threadId: thread, until: later)
        await ctx.waitForSync()
        #expect(server.with { $0.snoozes.count } == 1)
        #expect(server.with { Array($0.snoozes.values).first?.until } == JMAPDate.format(later))
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
    }

    @Test func snoozeLeavesTheInboxAtOnceAndUndoEndsIt() async throws {
        server.with { $0.snooze = true }
        let id = server.deliver(subject: "Later", at: t0)
        let ctx = try context()
        await sync(ctx)
        let thread = try #require(server.with { $0.emails[id]?.threadId })
        let inbox = { try ctx.mail.read { db in try db.emailIds(inThread: thread, mailbox: "mb-inbox") } }
        let until = t0.addingTimeInterval(86_400 * 400)

        let record = try #require(try await ctx.snooze(threadIds: [thread], until: until))
        #expect(try inbox().isEmpty)
        await ctx.waitForSync()
        let made = try #require(server.with { Array($0.snoozes.values) }.first)
        #expect(made.threadId == thread && made.until == JMAPDate.format(until) && made.returnOnReply && !made.followUp)
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)

        // Sent already: Undo ends it on the server and shows the thread in the Inbox again at once.
        try await ctx.undo(record)
        #expect(try inbox() == [id])
        await ctx.waitForSync()
        #expect(server.with { $0.snoozes.isEmpty })
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
    }

    @Test(arguments: [false, true])
    func bulkSnoozeAndUndoRespectTheSetLimit(existing: Bool) async throws {
        server.with { $0.snooze = true; $0.maxObjectsInSet = 2 }
        let ids = (0..<5).map { server.deliver(subject: "Later \($0)", at: t0) }
        let threads = try ids.map { id in try #require(server.with { $0.emails[id]?.threadId }) }
        let ctx = try context()
        await sync(ctx)
        if existing {
            server.with { state in
                for t in threads { state.snoozes[t] = (t, JMAPDate.format(t0), true, false, false) }
            }
        }
        let until = t0.addingTimeInterval(86_400 * 400)
        let record = try #require(try await ctx.snooze(threadIds: threads, until: until))
        await ctx.waitForSync()
        let made = server.with { Array($0.snoozes.values) }
        #expect(Set(made.map(\.threadId)) == Set(threads))
        #expect(made.allSatisfy { $0.until == JMAPDate.format(until) })
        // The fake server accepts oversized Snooze/set calls, so check the wire batches too.
        let sets = { server.with { $0.requests.joined().filter { $0 == "Snooze/set" }.count } }
        let writes = existing ? 6 : 3
        #expect(sets() == writes)
        try await ctx.undo(record)
        await ctx.waitForSync()
        #expect(sets() == writes + 3)
        #expect(server.with { $0.snoozes.isEmpty })
        #expect(ctx.snoozable(threadIds: threads) == threads)
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
    }

    /// Undo while the first batch is on its way must also end every later batch.
    @Test func undoWhileTheSnoozeIsBeingSentEndsItOnTheServer() async throws {
        server.with { $0.snooze = true; $0.maxObjectsInSet = 1 }
        let ids = (0..<2).map { server.deliver(subject: "Later \($0)", at: t0) }
        let ctx = try context()
        await sync(ctx)
        let threads = try ids.map { id in try #require(server.with { $0.emails[id]?.threadId }) }
        server.with { $0.holdMethod = "Snooze/set" }
        let record = try #require(try await ctx.snooze(threadIds: threads, until: t0.addingTimeInterval(86_400 * 400)))
        await server.methodGate.arrived()
        try await ctx.undo(record)
        server.methodGate.open()
        await ctx.waitForSync()
        await ctx.waitForSync()
        #expect(server.with { $0.snoozes.isEmpty })
        #expect(ctx.snoozable(threadIds: threads) == threads)
    }

    /// Snooze is for Inbox mail: a thread with nothing in the Inbox isn't snoozed.
    @Test func aThreadOutOfTheInboxIsNotSnoozed() async throws {
        server.with { $0.snooze = true }
        let id = server.deliver(subject: "Done already", at: t0, mailbox: "mb-archive")
        let ctx = try context()
        await sync(ctx)
        let thread = try #require(server.with { $0.emails[id]?.threadId })
        #expect(try await ctx.snooze(threadIds: [thread], until: t0.addingTimeInterval(86_400)) == nil)
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
    }

    @Test func aSnoozeTheServerCantHoldPutsTheThreadBack() async throws {
        let id = server.deliver(subject: "Later", at: t0)
        let ctx = try context()
        await sync(ctx)
        let thread = try #require(server.with { $0.emails[id]?.threadId })
        try await ctx.snooze(threadIds: [thread], until: t0.addingTimeInterval(86_400 * 400))
        await ctx.waitForSync()
        #expect(try ctx.mail.read { db in try db.emailIds(inThread: thread, mailbox: "mb-inbox") } == [id])
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
    }

    @Test func draftTrackToggleCountsAsContentChangeAndPlainTextTrackedEmitsHTML() throws {
        let a = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello <world> & friends")
        var b = a
        #expect(a.sameContent(as: b))
        b.track = false
        #expect(!a.sameContent(as: b))
        #expect(a.contentFingerprint != b.contentFingerprint)

        let trackedParts = MessageParts.make(body: a.body, format: nil, links: nil, includeHTML: a.track != false)
        #expect(trackedParts.html?.contains("Hello &lt;world&gt; &amp; friends") == true)
        let untrackedParts = MessageParts.make(body: b.body, format: nil, links: nil, includeHTML: b.track != false)
        #expect(untrackedParts.html == nil)
    }
}

@Suite struct ContactCardTests {
    let store: MailStore
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    init() throws {
        let dir = URL.temporaryDirectory.appending(path: "courier-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = try MailStore(path: dir.appending(path: "mail.sqlite").path)
    }

    func email(_ id: String, thread: String, from: String, fromName: String? = nil, to: [String], at offset: TimeInterval,
               box: String = "mb-inbox", dmarc: String? = nil) -> EmailDTO {
        EmailDTO(id: id, threadId: thread, mailboxIds: [box: true], keywords: [:], receivedAt: t0.addingTimeInterval(offset),
                 from: [EmailAddress(name: fromName, email: from)], to: to.map { EmailAddress(email: $0) },
                 subject: "Subject \(thread)", preview: "")
    }

    @Test func aCardCountsConversationsReplyTimeAndWaiting() throws {
        try store.write { db in
            try db.upsertMailbox(MailboxDTO(id: "mb-inbox", name: "Inbox", parentId: nil, role: "inbox", sortOrder: 0, totalEmails: 0, unreadEmails: 0))
            try db.upsertMailbox(MailboxDTO(id: "mb-sent", name: "Sent", parentId: nil, role: "sent", sortOrder: 0, totalEmails: 0, unreadEmails: 0))
            try db.upsertIdentity(IdentityDTO(id: "id-me", name: "Me", email: "me@example.test", textSignature: nil))
            var threads = Set<String>()
            for e in [
                email("a1", thread: "ta", from: "me@example.test", to: ["Dana@Example.test"], at: 0, box: "mb-sent"),
                email("a2", thread: "ta", from: "dana@example.test", fromName: "Dana Whitlock", to: ["me@example.test"], at: 3_600),
                email("b1", thread: "tb", from: "me@example.test", to: ["dana@example.test"], at: 10_000, box: "mb-sent"),
                email("b2", thread: "tb", from: "dana@example.test", fromName: "Dana Whitlock", to: ["me@example.test"], at: 17_200),
                email("c1", thread: "tc", from: "sam@example.test", to: ["me@example.test"], at: 20_000),
            ] { threads.insert(try db.upsertEmail(e)) }
            try db.rebuildThreads(threads)
        }
        let card = try #require(try store.read { try $0.contactCard("dana@example.test", now: t0) })
        #expect(card.address.name == "Dana Whitlock")
        #expect(card.conversations == 2)
        #expect(card.since == t0)
        #expect(card.replyTime == 7_200)
        #expect(card.recent.map(\.id) == ["tb", "ta"])
        #expect(card.waiting.map(\.id) == ["tb", "ta"])
        #expect(try store.read { try $0.contactCard("nobody@example.test", now: t0) } == nil)
    }
}
