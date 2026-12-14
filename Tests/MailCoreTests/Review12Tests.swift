import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Mac pass review round 12.
@Suite struct Review12Tests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-r12-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    func context() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    @Test func undoingTheSecondOfTwoQueuedMovesKeepsTheFirst() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with {
            $0.mailboxes["mb-project"] = ("Project", nil); $0.mailboxes["mb-a"] = ("A", nil); $0.mailboxes["mb-b"] = ("B", nil)
            $0.emails[a]?.mailboxIds.insert("mb-project")
        }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        server.with { $0.offline = true }
        _ = try #require(try await ctx.move(threadIds: ["t1"], toMailbox: "mb-a"))
        let second = try #require(try await ctx.move(threadIds: ["t1"], toMailbox: "mb-b", from: "mb-a"))
        try await ctx.undo(second)
        server.with { $0.offline = false }
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-a", "mb-project"])
    }

    @Test func aRestoredLabelDeletedBeforeUndoStillRestoresTheInbox() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with {
            $0.mailboxes["mb-project"] = ("Project", nil); $0.mailboxes["mb-trash"] = ("Trash", "trash")
            $0.emails[a]?.mailboxIds.insert("mb-project")
        }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let trashed = try #require(try await ctx.move(threadIds: ["t1"], toRole: "trash"))
        await ctx.waitForSync()
        // Project was deleted on another device and that synced here.
        try ctx.mail.write { db in try db.execute(sql: "DELETE FROM mailbox WHERE id = 'mb-project'") }
        server.with { $0.mailboxes["mb-project"] = nil }
        try await ctx.undo(trashed)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox"])
    }

    @Test func aPushNamingARegistrationNeverFallsBackToAnotherRegisteredAccount() {
        let url = URL(string: "https://jmap.example.test/session")!
        let dir = PushDirectory(accounts: [
            .init(serverAccountId: "acc", sessionURL: url, id: "b", name: "B", deviceId: "dev-b"),
            .init(serverAccountId: "acc", sessionURL: url, id: "c", name: "C"),
        ])
        let late = AlertPayload(accountId: "acc", emailId: "e", threadId: "t", kind: .important, deviceId: "dev-a")
        #expect(dir.entries(for: late).isEmpty)
        let named = AlertPayload(accountId: "acc", emailId: "e", threadId: "t", kind: .important, deviceId: "dev-b")
        #expect(dir.entries(for: named).map(\.id) == ["b"])
    }

    @Test @MainActor func addressesRunTogetherNeverBecomeOneChip() async throws {
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let model = AccountModel(record: AccountRecord(id: "test", sessionURL: server.sessionURL, username: "u", name: "n"), context: ctx)
        let s = ComposerSession(model: model, draft: Draft(body: "Hi"), chips: true, foldQuote: true)
        s.toText = "Ada <ada@example.test> Bo <bo@example.test>"
        s.commit(.to)
        #expect(s.toChips.isEmpty)
        #expect(s.toText == "Ada <ada@example.test> Bo <bo@example.test>")
        s.collect()
        // Saved whole, so reopening still refuses to send it.
        let reopened = ComposerSession(model: model, draft: s.draft, chips: true, foldQuote: true)
        #expect(await reopened.send() == false)
        #expect(server.with { $0.submissions.isEmpty })
    }

    @Test func aFailedUndoIsNotCountedOnByTheNextQueuedUndo() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with { $0.mailboxes["mb-a"] = ("A", nil); $0.mailboxes["mb-b"] = ("B", nil); $0.mailboxes["mb-c"] = ("C", nil) }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let first = try #require(try await ctx.move(threadIds: ["t1"], toMailbox: "mb-a"))
        await ctx.waitForSync()
        let second = try #require(try await ctx.move(threadIds: ["t1"], toMailbox: "mb-b", from: "mb-a"))
        await ctx.waitForSync()
        server.with { $0.offline = true }
        try await ctx.undo(second)
        try await ctx.undo(first)
        // Another device moved it from B to C meanwhile.
        server.with { $0.emails[a]?.mailboxIds = ["mb-c"]; $0.offline = false }
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-c"])
    }

    @Test func textAfterTheBracketIsAnotherAddress() {
        #expect(!AddressList.ambiguous("\"alice@example.test\" <alice@example.test> bob@example.test").isEmpty)
        #expect(AddressList.ambiguous("\"alice@example.test\" <alice@example.test>").isEmpty)
        #expect(AddressList.ambiguous("alice@Example.test <alice@example.test>").isEmpty)
        #expect(!AddressList.ambiguous("Ops@example.test <ops@example.test>").isEmpty)
        #expect(!AddressList.ambiguous("\"billing@example.test\" <outside@example.test>").isEmpty)
        #expect(EmailAddress(name: "billing@example.test", email: "outside@example.test").displayName == "outside@example.test")
        #expect(EmailAddress(name: "Billing", email: "outside@example.test").displayName == "Billing")
        #expect(EmailAddress(name: "Pat Example <pat@example.test>", email: "other@example.test").displayName == "other@example.test")
        #expect(!EmailAddress(name: "Pat Example <pat@example.test>", email: "other@example.test").namesItsAddress)
        #expect(EmailAddress(name: "\"Sales Team\"@example.test", email: "relay@example.test").displayName == "relay@example.test")
        #expect(EmailAddress(name: "billing@vendor.test via Support", email: "relay@support.test").displayName == "relay@support.test")
        #expect(!EmailAddress(name: "alice@example.test Bob", email: "bob@example.test").namesItsAddress)
        #expect(EmailAddress(name: "accounts@client.test via <relay@service.test>", email: "relay@service.test").displayName == "relay@service.test")
        #expect(EmailAddress(name: "Pat <pat@example.test>", email: "pat@Example.test").displayName == "Pat <pat@example.test>")
        #expect(!AddressList.ambiguous("\"Pat Example <pat@example.test>\" <other@example.test>").isEmpty)
        #expect(Lane.ruleProblem("not identity:@example.test") != nil)
        #expect(Lane.ruleProblem("identity:example.test or identity:me@example.test") == nil)
        #expect((try? LaneRule.parse("not from:known"))?.negatesOperand() == true)
        #expect((try? LaneRule.parse("category:bulk or (not is:triaged and fact:list)"))?.negatesOperand() == false)
        #expect(AddressList.ambiguous("Ada <ada@example.test>  ").isEmpty)
        #expect(!AddressList.ambiguous("\"Dana O\\\"Neil\" <dana@example.test> Bob <bob@example.test>").isEmpty)
        #expect(AddressList.ambiguous("\"Dana O\\\"Neil\" <dana@example.test>").isEmpty)
        #expect(AddressList.parse("\"desk<alice@example.test>\"@relay.example.test").map(\.email) == ["\"desk<alice@example.test>\"@relay.example.test"])
        #expect(AddressList.parse("Dana <dana@example.test>").map(\.email) == ["dana@example.test"])
        // A comment is one entry, and refused rather than read as one or two addresses.
        let commented = "Casey (previously <old@example.test>, now retired) <casey@example.test>"
        #expect(AddressList.parseKeepingAmbiguous(commented).count == 1)
        #expect(!AddressList.ambiguous(commented).isEmpty)
        #expect(AddressList.ambiguous("\"Casey (work)\" <casey@example.test>").isEmpty)
        #expect(!AddressList.ambiguous("Ada <ada@example.test> \"Bo <bo@example.test>").isEmpty)
    }

    @Test func aSplitRuleWithAnUnknownTermIsRefused() {
        #expect(Lane.ruleProblem("not is:stared") != nil)
        #expect(Lane.ruleProblem("fact:bulkk") != nil)
        #expect(Lane.ruleProblem("not category:bad!slug") != nil)
        #expect(Lane.ruleProblem("category:travel") == nil)
        #expect(Lane.ruleProblem("not from:@") != nil)
        #expect(Lane.ruleProblem("not cc:@@example.test") != nil)
        #expect(Lane.ruleProblem("not cc:@example.test") == nil)
        #expect(Lane.ruleProblem("not to:team@@example.test") != nil)
        #expect(Lane.ruleProblem("not from:@-example.test") != nil)
        #expect(Lane.ruleProblem("to:team@example.test or from:@mail.example-co.test") == nil)
        #expect(Lane.ruleProblem("not is:starred and from:@example.test") == nil)
        for lane in Lane.defaults { #expect(Lane.ruleProblem(lane.rule) == nil, "\(lane.id)") }
    }
}
