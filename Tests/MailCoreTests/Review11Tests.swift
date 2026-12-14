import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Mac pass review round 11.
@Suite struct Review11Tests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-r11-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    func context() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    @Test func aDeletedLabelStillRowedDoesNotStopUndoingTrash() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with { $0.mailboxes["mb-house"] = ("House", nil); $0.mailboxes["mb-trash"] = ("Trash", "trash"); $0.emails[a]?.mailboxIds.insert("mb-house") }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        // Mailbox sync dropped the label before email sync cleared its membership row.
        try ctx.mail.write { db in
            try db.execute(sql: "DELETE FROM mailbox WHERE id = 'mb-house'")
        }
        // Deleted on the server too, which took it off the message.
        server.with { $0.mailboxes["mb-house"] = nil; $0.emails[a]?.mailboxIds.remove("mb-house") }
        let trashed = try #require(try await ctx.move(threadIds: ["t1"], toRole: "trash"))
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-trash"])
        try await ctx.undo(trashed)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox"])
    }

    @Test @MainActor func clearAllIsOnlyForBulkSplits() async throws {
        server.deliver(subject: "news", from: "news@example.test", at: t0, listId: "<n.example.test>")
        let other = server.deliver(subject: "hello", from: "stranger@example.test", at: t0 + 10)
        let ctx = try context()
        try await ctx.setLanes(SampleMail.configuredLanes, sync: false)
        await ctx.requestSync()
        await ctx.waitForSync()
        let model = AccountModel(record: AccountRecord(id: "test", sessionURL: server.sessionURL, username: "u", name: "n"), context: ctx)
        #expect(model.clears(.lane("marketing")))
        #expect(!model.clears(.lane("important")))
        #expect(!model.clears(.lane(Lane.other.id)))
        #expect(!model.clears(.role("inbox")))
        model.clearList(.lane(Lane.other.id))
        await ctx.waitForSync()
        #expect(server.with { $0.emails[other]?.mailboxIds } == ["mb-inbox"])
    }
}
