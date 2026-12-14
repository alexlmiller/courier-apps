import Foundation
import Testing
@testable import MailCore
@testable import MailUI

@Suite struct Review2UITests {
    /// Review round 5: closing the composer while its send was out saved and pushed the draft again.
    @Test @MainActor func closingTheComposerMidSendLeavesTheDraftAlone() async throws {
        let server = FakeJMAPServer()
        server.with { $0.slow["EmailSubmission/set"] = .milliseconds(300) }
        let dir = URL.temporaryDirectory.appending(path: "courier-ui-review-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.requestSync()
        await ctx.waitForSync()
        let model = AccountModel(record: AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test"), context: ctx)
        model.start()
        let d = model.newDraft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello")
        let s = ComposerSession(model: model, draft: d, chips: false, foldQuote: false)
        let sent = Task { await s.send() }
        for _ in 0..<400 where !s.sending { try await Task.sleep(for: .milliseconds(2)) }
        #expect(s.sending)
        // Closed while the send is out: nothing is saved or pushed again.
        s.close()
        #expect(await sent.value)
        await model.settle()
        await ctx.waitForSync()
        #expect(model.lastError == nil)
        #expect(try ctx.work.draft(d.id) == nil)
        #expect(server.with { $0.submissions.count } == 1)
        #expect(server.with { s in s.emails.values.filter { $0.mailboxIds.contains("mb-drafts") }.count } == 0)
        // The rule close() follows: no flush while a send is out or after one finished.
        #expect(ComposerSession.flushesOnClose(finished: false, sending: false))
        #expect(!ComposerSession.flushesOnClose(finished: false, sending: true))
        #expect(!ComposerSession.flushesOnClose(finished: true, sending: false))
        await ctx.stop()
    }

    @Test @MainActor func removingVisiblePageMustRevealRemainingThreads() async throws {
        let server = FakeJMAPServer()
        let dir = URL.temporaryDirectory.appending(path: "courier-ui-review-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        let t0 = Date(timeIntervalSince1970: 1780000000)
        for i in 0..<250 { server.deliver(subject: "m\(i)", at: t0.addingTimeInterval(Double(i))) }
        await ctx.requestSync()
        await ctx.waitForSync()
        let record = AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test")
        let model = AccountModel(record: record, context: ctx)
        model.selectedMailbox = .role("inbox")
        #expect(model.rows.count == 200)
        #expect(model.hasMore)
        let ids = Set(model.rows.map(\.id))
        for threadId in ids {
            let emails = try ctx.mail.read { try $0.messages(inThread: threadId) }
            for email in emails { server.destroy(email.id) }
        }
        await ctx.requestSync()
        await ctx.waitForSync()
        model.handle(.threadsChanged(ids))
        #expect(model.rows.count == 50)
        model.loadMore()
        #expect(model.rows.count == 50)
        await ctx.stop()
    }
    @Test @MainActor func replyAfterSwitchMustNotUsePreviousThread() async throws {
        let server = FakeJMAPServer()
        let dir = URL.temporaryDirectory.appending(path: "courier-reply-review-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        server.deliver(subject: "A", at: Date(timeIntervalSince1970: 1780000000))
        server.deliver(subject: "B", at: Date(timeIntervalSince1970: 1780000001))
        await ctx.requestSync(); await ctx.waitForSync()
        let record = AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test")
        let model = AccountModel(record: record, context: ctx)
        model.selectedMailbox = .role("inbox")
        let a = try #require(model.rows.first { $0.subject == "A" })
        let b = try #require(model.rows.first { $0.subject == "B" })
        model.selection = a.id
        for _ in 0..<100 {
            if model.messages.first?.threadId == a.id { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.messages.first?.threadId == a.id)
        model.selection = b.id
        let reply = model.replyDraft()
        #expect(reply == nil || reply?.subject == "Re: B")
        await ctx.stop()
    }
}
