import Foundation
import Testing
@testable import MailCore

@Suite struct BodyBackfillTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-backfill-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    func context() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    @Test func backfillsRecentInboxBodiesInBatchesIndexesSearchAndSkipsCached() async throws {
        let e1 = server.deliver(subject: "First", from: "a@example.test", at: t0, body: "alpha secret phrase")
        let e2 = server.deliver(subject: "Second", from: "b@example.test", at: t0.addingTimeInterval(60), body: "beta second body")
        let e3 = server.deliver(subject: "Third", from: "c@example.test", at: t0.addingTimeInterval(120), body: "gamma third body")
        let archived = server.deliver(subject: "Old", from: "d@example.test", at: t0.addingTimeInterval(180), mailbox: "mb-archive", body: "archived only body")

        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()

        // Pre-fetch e3 so backfill must skip it and only fetch e2, e1.
        try await ctx.fetchBody(e3)
        let beforeCount = server.with { $0.requests.count }

        let fetched = await ctx.backfillRecentInboxBodies(limit: 10, batchSize: 1)
        #expect(fetched == 2)
        // Two missing Inbox emails with batchSize 1 => exactly 2 Email/get calls.
        #expect(server.with { $0.requests.count } - beforeCount == 2)
        #expect(try ctx.mail.read { try $0.body(e1)?.isCurrent } == true)
        #expect(try ctx.mail.read { try $0.body(e2)?.isCurrent } == true)
        #expect(try ctx.mail.read { try $0.body(archived) } == nil)

        // Body text is immediately searchable in local FTS5.
        let hits = try ctx.mail.read { try $0.search(SearchQuery("alpha secret")).map(\.emailId) }
        #expect(hits == [e1])

        // Second pass makes zero requests.
        let afterFirst = server.with { $0.requests.count }
        let secondPass = await ctx.backfillRecentInboxBodies(limit: 10, batchSize: 10)
        #expect(secondPass == 0)
        #expect(server.with { $0.requests.count } == afterFirst)
    }
}
