import Foundation
import GRDB
import Testing
@testable import MailCore

/// `Z` (design.md "Optimistic actions"): a new command with the inverse patch, applied only to properties
/// still at the value the action set.
@Suite struct UndoTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-undo-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    func context() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir,
                           client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    func inbox(_ ctx: AccountContext) throws -> [ThreadSummary] {
        try ctx.mail.read { db in try db.threads(in: "mb-inbox") }
    }

    @Test func undoneDoneComesBackHereAndOnTheServer() async throws {
        let a = server.deliver(subject: "a", at: t0)
        let ctx = try context()
        await sync(ctx)
        let thread = try #require(try inbox(ctx).first)
        let record = try #require(try await ctx.archive(threadIds: [thread.id]))
        #expect(record.label == "Done")
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-archive"])

        try await ctx.undo(record)
        #expect(try inbox(ctx).map(\.id) == [thread.id]) // before any network
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox"])
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
    }

    /// Review round 5: archived here, moved on to another mailbox elsewhere. Undo must not put it back in the
    /// inbox while it stays where it was moved.
    @Test func undoLeavesAMessageMovedOnSince() async throws {
        let a = server.deliver(subject: "a", at: t0)
        let ctx = try context()
        await sync(ctx)
        let thread = try #require(try inbox(ctx).first)
        let record = try #require(try await ctx.archive(threadIds: [thread.id]))
        await ctx.waitForSync()
        server.setMailboxes(a, ["mb-sent"])
        await sync(ctx)
        try await ctx.undo(record)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-sent"])
        #expect(try inbox(ctx).isEmpty)
    }

    /// Read on this device, then marked unread on another: the undo has nothing left to take back, so it
    /// sends nothing.
    @Test func undoLeavesWhatChangedSince() async throws {
        let a = server.deliver(subject: "a", at: t0)
        let ctx = try context()
        await sync(ctx)
        let thread = try #require(try inbox(ctx).first)
        let record = try #require(try await ctx.setSeen(threadId: thread.id, true))
        await ctx.waitForSync()
        server.setKeyword(a, "$seen", false)
        await sync(ctx)
        server.with { $0.requests = [] }
        try await ctx.undo(record)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.keywords.contains("$seen") } == false)
        #expect(server.with { $0.requests.filter { $0.contains("Email/set") } }.isEmpty)
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
    }

    @Test func nothingToDoIsNoUndo() async throws {
        server.deliver(subject: "a", at: t0, thread: "t1", mailbox: "mb-archive")
        let ctx = try context()
        await sync(ctx)
        // Already archived: nothing to do, and nothing to undo.
        #expect(try await ctx.archive(threadIds: ["t1"]) == nil)
        #expect(try await ctx.archive(threadIds: ["no-such-thread"]) == nil)
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
    }
}
