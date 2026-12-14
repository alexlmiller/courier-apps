import Foundation
import Testing
@testable import MailCore
@testable import MailUI

/// The iPhone's swipes, held rows and selection bar run one action on rows that need not be open, as one command with
/// one Undo; quick actions forward or reply from a chosen identity in one tap (design.md "iPhone", "Quick actions").
@Suite struct InboxActionsTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-actions-\(UUID().uuidString)")
    let record = AccountRecord(id: "test", sessionURL: URL(string: "https://jmap.example.test/session")!, username: "test", name: "test")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    @Test func swipeSettingsKeepTheirAction() {
        for a in RowAction.swipeChoices + [.inbox, .quick("q-1")] { #expect(RowAction(rawValue: a.rawValue) == a) }
        #expect(RowAction(rawValue: SwipeSettings.none) == nil)
        #expect(RowAction(rawValue: SwipeSettings.defaultLeading) == .done)
        #expect(RowAction(rawValue: SwipeSettings.defaultTrailing) == .trash)
    }

    @Test func readAndStarOnSeveralThreadsAreOneCommand() async throws {
        let ids = (0..<3).map { server.deliver(subject: "s\($0)", at: t0.addingTimeInterval(Double($0))) }
        let ctx = try context()
        await sync(ctx)
        let threads = try ctx.mail.read { try $0.threads(in: "mb-inbox") }.map(\.id)
        let read = try #require(try await ctx.setSeen(threadIds: threads, true))
        #expect(read.threadIds.count == 3)
        let star = try #require(try await ctx.setFlagged(threadIds: threads, true))
        #expect(star.label == "Starred")
        await ctx.waitForSync()
        for id in ids { #expect(server.with { $0.emails[id]?.keywords } == ["$seen", "$flagged"]) }
        try await ctx.undo(read)
        await ctx.waitForSync()
        for id in ids { #expect(server.with { $0.emails[id]?.keywords } == ["$flagged"]) }
        await ctx.stop()
    }

    @Test func quickActionsAreKeptWithTheAccount() async throws {
        let ctx = try context()
        let q = QuickAction(name: "Expenses", to: [EmailAddress(email: "expenses@example.test")], identityId: "id-me")
        try await ctx.setQuickActions([q])
        #expect(try ctx.mail.read { try $0.quickActions() } == [q])
        #expect(!QuickAction(name: "Expenses").isRunnable) // a forward needs a recipient
        #expect(QuickAction(name: "Thanks", kind: .reply).isRunnable)
        await ctx.stop()
    }

    @Test @MainActor func rowsThatAreNotOpenAreDeletedTogetherWithOneUndo() async throws {
        server.with { $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        let a = server.deliver(subject: "a", at: t0)
        let b = server.deliver(subject: "b", at: t0.addingTimeInterval(1))
        let c = server.deliver(subject: "c", at: t0.addingTimeInterval(2))
        let model = try await openedModel()
        let rows = try await inboxRows(model, count: 3)
        #expect(model.offers(.done) && !model.offers(.inbox) && model.offers(.trash))
        let picked = rows.filter { $0.subject != "c" }.map(\.id)
        model.run(.trash, on: picked)
        await model.settle()
        #expect(model.toast?.label == "Moved to Trash")
        #expect(model.toast?.threadIds.count == 2)
        await model.context.waitForSync()
        #expect(server.with { [$0.emails[a]?.mailboxIds, $0.emails[b]?.mailboxIds, $0.emails[c]?.mailboxIds] }
                == [["mb-trash"], ["mb-trash"], ["mb-inbox"]])

        model.undo()
        await model.settle()
        await model.context.waitForSync()
        #expect(server.with { [$0.emails[a]?.mailboxIds, $0.emails[b]?.mailboxIds] } == [["mb-inbox"], ["mb-inbox"]])

        // In Trash, Delete and Done are not offered; Move to Inbox is.
        model.selectedMailbox = .role("trash")
        #expect(!model.offers(.trash) && !model.offers(.done) && !model.offers(.inbox))
        model.selectedMailbox = .role("archive")
        #expect(model.offers(.inbox) && model.offers(.trash))
        await model.context.stop()
    }

    /// Every action whose toast offers Undo is taken back by that Undo, here and on the server: from a row, and from
    /// the open thread, which leaves the list.
    @Test @MainActor func everyToastUndoTakesItsActionBack() async throws {
        server.with { $0.mailboxes["mb-trash"] = ("Trash", "trash"); $0.mailboxes["mb-junk"] = ("Junk", "junk") }
        let a = server.deliver(subject: "a", at: t0)
        let model = try await openedModel()
        let row = try #require(try await inboxRows(model, count: 1).first)
        func state() -> String {
            server.with { s in "\(s.emails[a]!.mailboxIds.sorted()) \(s.emails[a]!.keywords.sorted())" }
        }
        // Opening the thread reads it: that is where every action starts from.
        model.selection = row.id
        await model.settle()
        for _ in 0..<200 where !state().contains("$seen") {
            await model.context.waitForSync()
            try await Task.sleep(for: .milliseconds(5))
        }
        let before = state()
        for action in [RowAction.done, .trash, .spam, .read, .star] {
            for open in [false, true] {
                if open { model.selection = row.id } else { model.selection = nil }
                switch (action, open) {
                case (.done, true): model.archiveSelection()
                case (.trash, true): model.trashSelection()
                case (.spam, true): model.spamSelection()
                default: model.run(action, on: [row.id])
                }
                await model.settle()
                let shown = try #require(model.toast, "\(action) open: \(open) shows a toast")
                await model.context.waitForSync()
                #expect(state() != before, "\(action) changed the server")
                model.undo(shown)
                await model.settle()
                await model.context.waitForSync()
                #expect(state() == before, "Undo took back \(action), open: \(open): \(state()) vs \(before)")
                #expect(model.toast == nil || model.toast?.id != shown.id)
                _ = try await inboxRows(model, count: 1)
            }
        }
        await model.context.stop()
    }

    @Test @MainActor func readAndStarMarkAllUnlessAllAreMarked() async throws {
        let a = server.deliver(subject: "a", at: t0)
        server.deliver(subject: "b", at: t0.addingTimeInterval(1))
        server.setKeyword(a, "$seen", true)
        let model = try await openedModel()
        model.readsOnSelect = false
        let ids = try await inboxRows(model, count: 2).map(\.id)
        #expect(model.marks(.read, ids)) // one is unread: Read marks both read
        model.run(.read, on: ids)
        await model.settle()
        for _ in 0..<200 where model.rows.contains(where: { $0.unreadCount > 0 }) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!model.marks(.read, ids)) // all read: the same action now marks them unread
        #expect(model.marks(.star, ids))
        await model.context.stop()
    }

    @Test @MainActor func aQuickForwardSendsFromItsIdentityWithTheFilesAndMarksDone() async throws {
        server.with { $0.moreIdentities = [("id-receipts", "receipts@example.test")] }
        server.deliver(subject: "Your receipt", at: t0, body: "Total: $42.00",
                       attachments: [.init(name: "receipt.pdf", type: "application/pdf", data: Data(count: 9))])
        let model = try await openedModel()
        let thread = try #require(try await inboxRows(model, count: 1).first?.id)
        let q = QuickAction(name: "Expenses", to: [EmailAddress(email: "expenses@example.test")], identityId: "id-receipts",
                            text: "For the March report.")
        model.setQuickActions([q])
        #expect(model.offers(.quick(q.id)))
        // Not opened: the thread's newest message and its body come from the store.
        #expect(model.selection == nil)
        await model.send(q, on: [thread])
        await model.settle()

        let sub = try #require(server.with { $0.submissions.values.first })
        #expect(sub.identityId == "id-receipts")
        let sent = try #require(server.with { $0.createArgs[sub.emailId] })
        #expect(sent["to"] == [["email": "expenses@example.test"]])
        #expect(sent["subject"] == "Fwd: Your receipt")
        #expect(sent["attachments"]?.array?.first?["name"] == "receipt.pdf")
        let text = try #require(sent["bodyValues"]?.object?.values.first?["value"]?.string)
        #expect(text.hasPrefix("For the March report.\n\n" + AccountModel.forwardHeader))
        #expect(text.contains("Total: $42.00"))
        // Then done: the thread left the inbox.
        await model.context.waitForSync()
        #expect(server.with { $0.emails.values.first { $0.subject == "Your receipt" }?.mailboxIds } == ["mb-archive"])
        await model.context.stop()
    }

    @Test @MainActor func aQuickReplyToReviewOpensTheComposerInstead() async throws {
        server.deliver(subject: "Can you send the deck?", at: t0)
        let ctx = try context()
        await sync(ctx)
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        let thread = try #require(try await inboxRows(model, count: 1).first?.id)
        let q = QuickAction(name: "On it", kind: .reply, text: "On it, sending today.", review: true)
        model.setQuickActions([q])
        app.run(q, on: [thread])
        for _ in 0..<200 where app.composer == nil { try await Task.sleep(for: .milliseconds(5)) }
        let d = try #require(app.composer?.draft)
        #expect(d.subject == "Re: Can you send the deck?")
        #expect(d.body.hasPrefix("On it, sending today.\n\nOn "))
        #expect(model.repliedThread(d) == thread)
        #expect(server.with { $0.submissions.isEmpty })
        await ctx.stop()
    }

    // MARK: Helpers

    func context() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    @MainActor private func openedModel() async throws -> AccountModel {
        let ctx = try context()
        await sync(ctx)
        let model = AccountModel(record: record, context: ctx)
        model.start()
        return model
    }

    /// The inbox's rows once `count` have loaded.
    @MainActor private func inboxRows(_ model: AccountModel, count: Int) async throws -> [ThreadSummary] {
        model.selectedMailbox = .role("inbox")
        for _ in 0..<200 where model.rows.count < count { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.rows.count == count)
        return model.rows
    }
}
