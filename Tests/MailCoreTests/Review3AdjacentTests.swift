import Foundation
import Testing
@testable import MailCore
@testable import MailUI

@Suite struct Review3AdjacentTests {
    @Test @MainActor func aLoadedThreadMovingBelowThePageMustNotSkipUnloadedMail() async throws {
        let server = FakeJMAPServer()
        let dir = URL.temporaryDirectory.appending(path: "courier-review3-page-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "review3", directory: dir,
            client: JMAPClient(sessionURL: server.sessionURL, token: "synthetic", transport: server))
        let t0 = Date(timeIntervalSince1970: 1780000000)
        for i in 1...250 { server.deliver(subject: "message \(i)", at: t0.addingTimeInterval(Double(i)), thread: "t\(i)") }
        server.deliver(subject: "old message of thread 51", at: t0, thread: "t51")
        await ctx.requestSync(); await ctx.waitForSync()
        let model = AccountModel(record: AccountRecord(id: "review3", sessionURL: server.sessionURL, username: "u", name: "n"), context: ctx)
        model.selectedMailbox = .role("inbox")
        #expect(model.rows.count == 200)
        #expect(model.rows.last?.id == "t51")
        server.destroy("e51")
        await ctx.requestSync(); await ctx.waitForSync()
        model.handle(.threadsChanged(["t51"]))
        model.loadMore()
        #expect(model.rows.count == 250)
        #expect(model.rows.contains(where: { $0.id == "t1" }))
        #expect(model.hasMore == false)
        try await ctx.close()
    }

    @Test @MainActor func aSameTimeUpdateBeyondThePageMustNotSkipUnloadedMail() async throws {
        let server = FakeJMAPServer()
        let dir = URL.temporaryDirectory.appending(path: "courier-review3-tie-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "review3", directory: dir,
            client: JMAPClient(sessionURL: server.sessionURL, token: "synthetic", transport: server))
        let t0 = Date(timeIntervalSince1970: 1780000000)
        for i in 0...250 { server.deliver(subject: "message \(i)", at: t0, thread: String(format: "t%03d", i)) }
        await ctx.requestSync(); await ctx.waitForSync()
        let model = AccountModel(record: AccountRecord(id: "review3", sessionURL: server.sessionURL, username: "u", name: "n"), context: ctx)
        model.selectedMailbox = .role("inbox")
        #expect(model.rows.count == 200)
        #expect(model.rows.last?.id == "t051")
        server.setKeyword("e1", "$seen", true)
        await ctx.requestSync(); await ctx.waitForSync()
        model.handle(.threadsChanged(["t000"]))
        model.loadMore()
        #expect(model.rows.count == 251)
        #expect(model.rows.contains(where: { $0.id == "t001" }))
        #expect(model.hasMore == false)
        try await ctx.close()
    }
}
