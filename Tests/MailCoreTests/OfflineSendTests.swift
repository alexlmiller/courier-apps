import Foundation
import Testing
@testable import MailCore
@testable import MailUI

/// Send while offline (design.md "Sending"): a send made while the server is out of reach waits on this device and
/// goes out once, at the first sync that reaches the server. Nothing that may have reached the server waits.
@Suite struct OfflineSendTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-offline-\(UUID().uuidString)")

    func context() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir,
                           client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    var submissionRequests: Int { server.with { $0.requests.filter { $0.contains("EmailSubmission/set") }.count } }

    /// An online first sync, then a draft written with the network down.
    func offlineDraft() async throws -> (AccountContext, Draft) {
        let ctx = try context()
        await sync(ctx)
        server.with { $0.offline = true }
        let d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello")
        try await ctx.saveDraftLocally(d)
        return (ctx, d)
    }

    @Test func aSendWhileOfflineWaitsAndGoesOutOnceAfterARelaunch() async throws {
        do {
            let (ctx, d) = try await offlineDraft()
            let intent = try await ctx.send(draftId: d.id)
            #expect(intent.state == .queued)
            #expect(submissionRequests == 0)
            #expect(try ctx.work.intents().map(\.state) == [.queued])
            await sync(ctx)
            #expect(try ctx.work.intents().map(\.state) == [.queued], "still out of reach, it keeps waiting")
            if case .offline = await ctx.status {} else { Issue.record("expected offline") }
        }
        // It survives a relaunch as it was, and the first sync that reaches the server sends it.
        server.with { $0.offline = false }
        let ctx = try context()
        #expect(try ctx.work.intents().map(\.state) == [.queued])
        await sync(ctx)
        #expect(server.with { $0.submissions.count } == 1)
        #expect(try ctx.work.intents().isEmpty)
        #expect(try ctx.work.drafts().isEmpty)
        await sync(ctx)
        #expect(submissionRequests == 1)
    }

    /// A draft already saved to the server needs no request before the submission, so the submission is the one
    /// that can't connect. It never left the device: the send waits rather than becoming unknown.
    @Test func aSavedDraftSentWhileOfflineWaitsToo() async throws {
        let ctx = try context()
        await sync(ctx)
        let d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello")
        try await ctx.saveDraftLocally(d)
        #expect(try await ctx.syncDraft(d.id)?.isSynced == true)
        server.with { $0.offline = true }
        let intent = try await ctx.send(draftId: d.id)
        #expect(intent.state == .queued)
        #expect(server.with { $0.submissions.isEmpty })

        server.with { $0.offline = false }
        await sync(ctx)
        #expect(server.with { $0.submissions.count } == 1)
        #expect(try ctx.work.intents().isEmpty)
    }

    /// A submission that may have reached the server is still unknown and never sent again.
    @Test func aSubmissionThatTimesOutIsStillUnknown() async throws {
        let ctx = try context()
        await sync(ctx)
        let d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello")
        try await ctx.saveDraftLocally(d)
        server.with { $0.failBefore = ["EmailSubmission/set"] }
        #expect(try await ctx.send(draftId: d.id).state == .unknown)
        server.with { $0.failBefore = [] }
        await sync(ctx)
        #expect(try ctx.work.intents().map(\.state) == [.unknown])
        #expect(submissionRequests == 1)
    }

    @Test func takingBackAWaitingSendKeepsItsDraftAndSendsNothing() async throws {
        let (ctx, d) = try await offlineDraft()
        let intent = try await ctx.send(draftId: d.id)
        let taken = try await ctx.withdraw(intentId: intent.id)
        #expect(taken)
        #expect(try ctx.work.intents().isEmpty)
        #expect(try ctx.work.draft(d.id) != nil)
        let again = try await ctx.withdraw(intentId: intent.id)
        #expect(!again, "a second take-back finds nothing")

        server.with { $0.offline = false }
        await sync(ctx)
        #expect(submissionRequests == 0)
        #expect(server.with { $0.emails.values.contains { $0.subject == "Hi" && $0.mailboxIds.contains("mb-drafts") } })
    }

    /// The send that replaces a waiting one is recorded only if the waiting one is still there: one taken back while
    /// its draft was being saved does not go out.
    @Test func aWaitingSendTakenBackMeanwhileIsNotReplaced() throws {
        let ctx = try context()
        try ctx.work.save(Draft(id: "d1", body: "x"))
        let waiting = SendIntent(id: "q1", draftId: "d1", emailId: "", state: .queued, createdAt: Date())
        try ctx.work.insert(waiting)
        #expect(try ctx.work.withdraw("q1"))
        let sending = SendIntent(id: "s1", draftId: "d1", emailId: "e1", state: .sending, createdAt: Date())
        #expect(try !ctx.work.insert(sending, replacing: "q1"))
        #expect(try ctx.work.intents().isEmpty)
    }

    /// Only a waiting send can be taken back: one already going out stays.
    @Test func aSendAlreadyGoingOutCannotBeTakenBack() async throws {
        let ctx = try context()
        try ctx.work.save(Draft(id: "d1", body: "x"))
        try ctx.work.insert(SendIntent(id: "s1", draftId: "d1", emailId: "e1", state: .sending, createdAt: Date()))
        let taken = try await ctx.withdraw(intentId: "s1")
        #expect(!taken)
        #expect(try ctx.work.intents().map(\.id) == ["s1"])
    }

    @Test func aWaitingSendTheServerRefusesIsNotSentAndKeepsItsDraft() async throws {
        let (ctx, d) = try await offlineDraft()
        _ = try await ctx.send(draftId: d.id)
        server.with {
            $0.offline = false
            $0.methodErrors["EmailSubmission/set"] = "forbiddenFrom"
        }
        await sync(ctx)
        let failed = try #require(try ctx.work.intents().first)
        #expect(failed.state == .failed)
        #expect(try ctx.work.draft(d.id) != nil)
        await sync(ctx)
        #expect(submissionRequests == 1, "a refused send is not tried again on its own")
    }

    @Test func aWaitingSendThatLostItsRecipientsIsNotSent() async throws {
        let (ctx, d) = try await offlineDraft()
        let intent = try await ctx.send(draftId: d.id)
        var edited = try #require(try ctx.work.draft(d.id))
        edited.to = []
        try await ctx.saveDraftLocally(edited)
        server.with { $0.offline = false }
        await sync(ctx)
        #expect(try ctx.work.intents().map(\.state) == [.failed])
        #expect(try ctx.work.intents().first?.error == "No recipients")
        #expect(try ctx.work.intents().first?.id == intent.id)
        #expect(submissionRequests == 0)
    }

    /// The device the backup came from may have sent it since: a restored waiting send is held, never sent.
    @Test func aRestoredDeviceHoldsWaitingSends() async throws {
        do {
            let ctx = try context()
            await sync(ctx)
            try ctx.work.save(Draft(id: "d1", to: [EmailAddress(email: "dana@example.test")], body: "x"))
            try ctx.work.insert(SendIntent(id: "q1", draftId: "d1", emailId: "", state: .queued, createdAt: Date()))
        }
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: dir.appending(path: "cache/mail.sqlite\(suffix)"))
        }
        let ctx = try context()
        #expect(try ctx.work.intents().map(\.state) == [.held])
        #expect(await ctx.heldAfterRestore == 1)
        await sync(ctx)
        #expect(server.with { $0.submissions.isEmpty })
    }

    /// The composer closes on a waiting send, and the waiting row lists it.
    @Test @MainActor func theComposerClosesOnAWaitingSend() async throws {
        let ctx = try context()
        await sync(ctx)
        let model = AccountModel(record: AccountRecord(id: "offline-send-test", sessionURL: server.sessionURL,
                                                       username: "u", name: "n"), context: ctx)
        model.start()
        server.with { $0.offline = true }
        let d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello")
        #expect(await model.send(d))
        #expect(model.waiting.map(\.draftId) == [d.id])
        #expect(model.notice == "Will send when you're online")
        #expect(model.lastError == nil)

        let waiting = try #require(model.waiting.first)
        let back = try #require(await model.withdraw(waiting))
        #expect(back.id == d.id)
        #expect(model.waiting.isEmpty)
        #expect(model.drafts.map(\.id) == [d.id])
    }
}
