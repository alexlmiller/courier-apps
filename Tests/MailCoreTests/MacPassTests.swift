import Foundation
import Testing
@testable import MailCore
@testable import MailUI

/// The Mac pass: labels (`L`) and move (`V`) through the outbox, Reply All, ⌘K keywords, and the selected
/// message's keys in an open thread.
@Suite struct MacPassTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-mac-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    let record = AccountRecord(id: "test", sessionURL: URL(string: "https://jmap.example.test/session")!, username: "test", name: "test")

    func context() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    @Test func labelAddsAndRemovesWithUndo() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        let a2 = server.deliver(subject: "a2", at: t0.addingTimeInterval(1), thread: "t1", mailbox: "mb-archive")
        server.with { $0.mailboxes["mb-house"] = ("House", nil); $0.mailboxes["mb-archive"] = ("Archive", "archive") }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let on = try #require(try await ctx.setLabel(threadIds: ["t1"], mailboxId: "mb-house", on: true))
        #expect(!on.leavesList)
        #expect(on.label == "Labeled House")
        #expect(try await ctx.labels(ofThreads: ["t1"]).contains("mb-house"))
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox", "mb-house"])
        #expect(server.with { $0.emails[a2]?.mailboxIds } == ["mb-archive", "mb-house"])
        // Labeling again changes nothing.
        #expect(try await ctx.setLabel(threadIds: ["t1"], mailboxId: "mb-house", on: true) == nil)
        try await ctx.undo(on)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox"])
        #expect(!(try await ctx.labels(ofThreads: ["t1"]).contains("mb-house")))
    }

    @Test func removingALabelNeverLeavesAMessageInNoMailbox() async throws {
        let a = server.deliver(subject: "a", at: t0, mailbox: "mb-house")
        server.with { $0.mailboxes["mb-house"] = ("House", nil) }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let thread = try #require(server.with { $0.emails[a]?.threadId })
        #expect(try await ctx.setLabel(threadIds: [thread], mailboxId: "mb-house", on: false) == nil)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-house"])
    }

    @Test func moveTakesInboxMessagesToTheMailbox() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        let sent = server.deliver(subject: "re a", at: t0.addingTimeInterval(1), thread: "t1", mailbox: "mb-sent")
        server.with { $0.mailboxes["mb-house"] = ("House", nil); $0.mailboxes["mb-sent"] = ("Sent", "sent") }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let moved = try #require(try await ctx.move(threadIds: ["t1"], toMailbox: "mb-house"))
        #expect(moved.leavesList)
        #expect(moved.label == "Moved to House")
        #expect(try ctx.mail.read { try $0.threads(in: "mb-inbox") }.isEmpty)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-house"])
        #expect(server.with { $0.emails[sent]?.mailboxIds } == ["mb-sent"], "a message outside the inbox keeps its mailboxes")
        try await ctx.undo(moved)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox"])
        // From a label's own list, the threads leave that label.
        try await ctx.move(threadIds: ["t1"], toMailbox: "mb-house")
        server.with { $0.mailboxes["mb-other"] = ("Other", nil); FakeJMAPServer.log(&$0, "Mailbox", "mb-other") }
        await ctx.requestSync()
        await ctx.waitForSync()
        try #require(try await ctx.move(threadIds: ["t1"], toMailbox: "mb-other", from: "mb-house"))
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-other"])
    }

    @Test func undoingAMoveKeepsATargetTheMessageWasAlreadyIn() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with { $0.mailboxes["mb-house"] = ("House", nil) }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        try await ctx.setLabel(threadIds: ["t1"], mailboxId: "mb-house", on: true)
        let moved = try #require(try await ctx.move(threadIds: ["t1"], toMailbox: "mb-house"))
        try await ctx.undo(moved)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox", "mb-house"])
    }

    @Test func undoingABulkStarKeepsAStarThatWasThere() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        let b = server.deliver(subject: "b", at: t0, thread: "t2")
        server.setKeyword(a, "$flagged", true)
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let star = try #require(try await ctx.setFlagged(threadIds: ["t1", "t2"], true))
        try await ctx.undo(star)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.keywords.contains("$flagged") } == true)
        #expect(server.with { $0.emails[b]?.keywords.contains("$flagged") } == false)
    }

    @Test func undoingTrashKeepsATrashLabelThatWasThere() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1", mailbox: "mb-trash")
        server.with { $0.mailboxes["mb-trash"] = ("Trash", "trash"); $0.mailboxes["mb-proj"] = ("Projects", nil) }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        try await ctx.setLabel(threadIds: ["t1"], mailboxId: "mb-proj", on: true)
        let trashed = try #require(try await ctx.move(threadIds: ["t1"], toRole: "trash"))
        try await ctx.undo(trashed)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-trash", "mb-proj"])
    }

    @Test func undoingAMoveLeavesAMessageMovedOnElsewhere() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with { $0.mailboxes["mb-proj"] = ("Projects", nil); $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        try await ctx.setLabel(threadIds: ["t1"], mailboxId: "mb-proj", on: true)
        let moved = try #require(try await ctx.move(threadIds: ["t1"], toMailbox: "mb-proj"))
        await ctx.waitForSync()
        server.setMailboxes(a, ["mb-trash"])
        await ctx.requestSync()
        await ctx.waitForSync()
        try await ctx.undo(moved)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-trash"])
    }

    @Test func undoingDoneKeepsAnArchiveMembershipThatWasThere() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with { $0.mailboxes["mb-archive"] = ("Archive", "archive") }
        server.setMailboxes(a, ["mb-inbox", "mb-archive"])
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let done = try #require(try await ctx.archive(threadIds: ["t1"]))
        try await ctx.undo(done)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox", "mb-archive"])
    }

    @Test func sameNamedLabelsShowTheirParents() {
        let all = [MailboxInfo(id: "w", name: "Work", role: nil, unread: 0),
                   MailboxInfo(id: "p", name: "Personal", role: nil, unread: 0),
                   MailboxInfo(id: "wr", name: "Receipts", role: nil, unread: 0, parentId: "w"),
                   MailboxInfo(id: "pr", name: "Receipts", role: nil, unread: 0, parentId: "p")]
        #expect(all[2].displayName(among: all) == "Work/Receipts")
        #expect(all[0].displayName(among: all) == "Work")
    }

    @Test func undoingALabelNeverLeavesAMessageInNoMailbox() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with { $0.mailboxes["mb-house"] = ("House", nil) }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let on = try #require(try await ctx.setLabel(threadIds: ["t1"], mailboxId: "mb-house", on: true))
        await ctx.waitForSync()
        // Another device takes it out of the inbox, so House is all it has left.
        server.setMailboxes(a, ["mb-house"])
        await ctx.requestSync()
        await ctx.waitForSync()
        try await ctx.undo(on)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-house"])
    }

    @Test func undoingAMoveLeavesItWhenTheOldMailboxIsGone() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with { $0.mailboxes["mb-a"] = ("A", nil); $0.mailboxes["mb-b"] = ("B", nil) }
        server.setMailboxes(a, ["mb-a"])
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let moved = try #require(try await ctx.move(threadIds: ["t1"], toMailbox: "mb-b", from: "mb-a"))
        await ctx.waitForSync()
        // A is deleted, and sync has taken it out of the local mailbox table.
        try ctx.mail.write { try $0.execute(sql: "DELETE FROM mailbox WHERE id = 'mb-a'") }
        try await ctx.undo(moved)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-b"])
    }

    @Test func aMoveToADeletedMailboxLeavesTheMessageWhereItIs() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with { $0.mailboxes["mb-proj"] = ("Projects", nil) }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        try ctx.mail.write { try $0.execute(sql: "DELETE FROM mailbox WHERE id = 'mb-proj'") }
        await #expect(throws: (any Error).self) { try await ctx.move(threadIds: ["t1"], toMailbox: "mb-proj") }
        #expect(try ctx.mail.read { try $0.mailboxes(a) } == ["mb-inbox"])
    }

    @Test @MainActor func aReplyToMailFromASharedAddressNeverPromotesItsCc() async throws {
        // Someone else sent this from one of the account's addresses: it is not in Sent, so it is not the account's own, and its other recipients are not promoted.
        server.deliver(subject: "Ticket", from: "me@example.test", to: ["me@example.test", "customer@example.test"], at: t0)
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let model = AccountModel(record: record, context: ctx)
        model.start()
        model.selectedMailbox = .role("inbox")
        for _ in 0..<200 where model.rows.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        model.selection = try #require(model.rows.first).id
        for _ in 0..<200 where model.messages.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let d = try #require(model.replyDraft())
        #expect(!d.to.contains { $0.email == "customer@example.test" })
        await ctx.stop()
    }

    @Test @MainActor func replyAllToOnesOwnMessageLeavesOutOnesOwnAddresses() async throws {
        let m = server.deliver(subject: "Plans", from: "me@example.test", to: ["me@example.test", "dana@example.test"], at: t0)
        server.with { $0.mailboxes["mb-sent"] = ("Sent", "sent") }
        server.setMailboxes(m, ["mb-inbox", "mb-sent"])
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let model = AccountModel(record: record, context: ctx)
        model.start()
        model.selectedMailbox = .role("inbox")
        for _ in 0..<200 where model.rows.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        model.selection = try #require(model.rows.first).id
        for _ in 0..<200 where model.messages.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let all = try #require(model.replyDraft(all: true))
        #expect(all.to.map(\.email) == ["dana@example.test"])
        #expect(all.cc.isEmpty)
        await ctx.stop()
    }

    @Test @MainActor func aReplyIsReusedOnlyForTheSameMessageAndMode() async throws {
        server.deliver(subject: "Plans", from: "dana@example.test", to: ["me@example.test", "sam@example.test"], at: t0, thread: "t1")
        server.deliver(subject: "Re: Plans", from: "sam@example.test", to: ["me@example.test", "dana@example.test"], at: t0.addingTimeInterval(60), thread: "t1")
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        model.selectedMailbox = .role("inbox")
        for _ in 0..<200 where model.rows.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        model.selection = try #require(model.rows.first).id
        for _ in 0..<200 where model.messages.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let older = try #require(model.messages.first)
        app.compose(reply: true)
        let plain = try #require(app.composer?.draft)
        #expect(plain.to.map(\.email) == ["sam@example.test"])
        app.compose(reply: true)
        #expect(app.composer?.draft.id == plain.id, "the same reply comes back")
        app.compose(reply: true, all: true)
        #expect(app.composer?.draft.id != plain.id, "Reply All is another draft")
        // A reply with no record of how it was started (one from the server) is never reused.
        var bare = plain
        bare.replyOf = nil
        bare.replyAll = nil
        #expect(!model.reuses(bare, for: try #require(model.messages.last), all: false))
        app.compose(reply: true, messageId: older.id)
        #expect(app.composer?.draft.to.map(\.email) == ["dana@example.test"], "a reply to the older message answers its sender")
        await ctx.stop()
    }

    @Test @MainActor func replyAllCopiesEveryoneElseOnce() async throws {
        server.deliver(subject: "Plans", from: "dana@example.test", to: ["me@example.test", "sam@example.test", "Dana@example.test"], at: t0)
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let model = AccountModel(record: record, context: ctx)
        model.start()
        model.selectedMailbox = .role("inbox")
        for _ in 0..<200 where model.rows.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        model.selection = try #require(model.rows.first).id
        for _ in 0..<200 where model.messages.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let one = try #require(model.replyDraft())
        #expect(one.to.map(\.email) == ["dana@example.test"])
        #expect(one.cc.isEmpty)
        let all = try #require(model.replyDraft(all: true))
        #expect(all.to.map(\.email) == ["dana@example.test"])
        #expect(all.cc.map(\.email) == ["sam@example.test"], "not me, and not the sender a second time in another case")
        await ctx.stop()
    }

    @MainActor @Test func paletteFindsCommandsByKeyword() {
        let list = [
            Command("done", "Done", keys: "E", keywords: ["archive"]) {},
            Command("go.done", "Go to Done", keys: "G E") {},
            Command("trash", "Trash", keys: "#", keywords: ["delete"]) {},
        ]
        #expect(Commands.filter(list, "archive").map(\.id) == ["done"])
        #expect(Commands.filter(list, "done").map(\.id) == ["done", "go.done"], "a title match ranks above a keyword one")
        #expect(Commands.filter(list, "del").map(\.id) == ["trash"])
    }

    @Test func aRuleThatDoesNotParseIsReported() {
        #expect(Lane.ruleProblem("to:team@example.com or from:known") == nil)
        #expect(Lane.ruleProblem("") == nil)
        #expect(Lane.ruleProblem("(from:known") != nil)
    }

    @MainActor @Test func theThreadCursorNumbersItsSteps() {
        let c = ThreadCursor()
        c.send(.toggle)
        let first = c.step
        c.send(.toggle)
        #expect(first != c.step, "the same key twice is two steps")
        #expect(c.step?.kind == .toggle)
    }
}
