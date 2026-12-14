import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Teaching triage (design.md "Teaching triage"): Move to a lane corrects the server's verdict, and its sender
/// suggestions are accepted or dismissed.
@Suite struct TriageLearningTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-triage-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    func context() throws -> AccountContext {
        let context = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        try context.mail.write { db in
            try db.setMeta(MetaKey.lanes, String(decoding: JSONEncoder.jmap.encode(SampleMail.configuredLanes), as: UTF8.self))
        }
        return context
    }

    func lane(_ ctx: AccountContext, _ id: String) throws -> [String] {
        try ctx.mail.read { db in try db.threads(in: Lane.listId(id)).map(\.subject) }
    }

    @Test func offlineReviewKeepsLabelsAndRecoversStaleAnswers() async throws {
        let fixture = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(SplitReview.sample))
        server.with { $0.triage = true; $0.review = fixture }
        let ctx = try context()
        let batch = try #require(try await ctx.refreshReview())
        let item = try #require(batch.items.first)
        let answer = ReviewAnswer(accountId: batch.accountId, item: item, category: "dev", groupRated: true)
        server.with { $0.offline = true }
        try await ctx.queueReviewAnswer(answer)
        await ctx.waitForSync()
        #expect(try await ctx.reviewPendingCount() == 1)
        #expect(try await ctx.cachedReview()?.items.count == 1)
        let raw = try await ctx.work.pool.read { try $0.meta("review.outbox.v1") }
        #expect(raw?.contains(item.subject) == false && raw?.contains(item.sender) == false)
        server.with { $0.offline = false }
        try await ctx.flushReviewAnswers()
        #expect(try await ctx.reviewPendingCount() == 0)
        let saved = try #require(server.with { $0.answers.first })
        #expect(saved["answerId"]?.string == answer.answerId && saved["groupId"] == .null)
        #expect(saved["important"] == nil)
        server.with { $0.reviewStale = true }
        try await ctx.queueReviewAnswer(ReviewAnswer(accountId: batch.accountId, item: batch.items[1], category: nil))
        await ctx.waitForSync()
        try await ctx.flushReviewAnswers()
        #expect(try await ctx.takeReviewConflicts() == 1)
        #expect(try await ctx.takeReviewConflicts() == 0)
        #expect(try await ctx.reviewPendingCount() == 0)
    }

    @Test func cachedReviewIgnoresDisabledCategoriesButKeepsHiddenTrainingChoices() async throws {
        let fixture = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(SplitReview.sample))
        server.with { $0.triage = true; $0.review = fixture }
        let ctx = try context()
        _ = try await ctx.refreshReview()
        let lanes = [
            Lane(id: "dev", name: "Builds", rule: "category:dev", mac: .hidden, iPhone: .hidden),
            Lane(id: "marketing", name: "Marketing", rule: "category:marketing", enabled: false)
        ]
        try await ctx.setLanes(lanes, sync: false)
        try ctx.mail.write { try $0.setMeta(LaneSync.starterVersion, "1") }
        let batch = try #require(try await ctx.cachedReview())
        #expect(batch.choices.map(\.category) == ["dev", "other"])
        #expect(batch.choices.first?.groups.isEmpty == true)
    }

    @Test func reviewIsHiddenOnOlderServers() async throws {
        server.with { $0.triage = true }
        let ctx = try context()
        #expect(await ctx.supportsSplitReview() == false)
    }

    @Test func lanesNameTheVerdictThatPlacesMailThere() {
        let byId = Dictionary(uniqueKeysWithValues: (SampleMail.configuredLanes + [Lane.other]).map { ($0.id, $0.triageMove) })
        #expect(byId["important"] == TriageMove(importance: "high"))
        #expect(byId["admin"] == TriageMove(category: "admin"))
        #expect(byId["dev"] == TriageMove(category: "dev"))
        #expect(byId["receipts"] == TriageMove(category: "transactional"))
        #expect(byId["marketing"] == TriageMove(category: "marketing"))
        #expect(byId["pitches"] == TriageMove(category: "pitch"))
        #expect(byId["other"] == TriageMove(category: "other"))
        #expect(Lane(id: "mine", name: "Mine", rule: "from:@shop.test").triageMove == nil)
        #expect(Lane(id: "reply", name: "Reply", rule: "is:reply", kind: .attention).triageMove == nil)
        #expect(Lane(id: "travel", name: "Travel", rule: "category:travel").triageMove == TriageMove(category: "travel"))
        #expect(Lane(id: "x", name: "X", rule: "category:bad!slug").triageMove == nil)
    }

    @Test func movingAThreadCorrectsItsNewestMessageFromSomeoneElse() async throws {
        server.with { $0.triage = true }
        let first = server.deliver(subject: "Sale", from: "deals@shop.test", at: t0, thread: "t-sale")
        server.deliver(subject: "Re: Sale", from: "me@example.test", at: t0.addingTimeInterval(60), thread: "t-sale", mailbox: "mb-sent")
        server.with { $0.emails[first]!.triage = ["importance": "normal", "category": "person"] }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(try lane(ctx, "other") == ["Sale"])

        let target = try #require(try ctx.mail.read { try $0.triageTarget(inThread: "t-sale") })
        #expect(target.emailId == first && target.sender == "deals@shop.test" && target.lanes == ["other"])
        try await ctx.correctTriage(emailId: target.emailId, TriageMove(category: "marketing"), forSender: true)
        await ctx.waitForSync()
        let sent = try #require(server.with { $0.triageCorrections.last })
        #expect(sent["emailId"]?.string == first && sent["category"]?.string == "marketing" && sent["scope"]?.string == "sender")
        #expect(try lane(ctx, "marketing") == ["Sale"])
        #expect(try lane(ctx, "other").isEmpty)
    }

    @Test func suggestionsAreAcceptedOnTheSendersNewestMessageOrDismissed() async throws {
        server.with { s in
            s.triage = true
            s.triageSuggestions = [
                "s1": ["sender": "promo@shop.test", "category": "marketing", "evidence": "last 5 messages trashed unread",
                       "createdAt": "2026-12-01T10:00:00Z"],
                "s2": ["sender": "ghost@nowhere.test", "importance": "low", "evidence": "never opened", "createdAt": "2026-12-02T10:00:00Z"],
            ]
        }
        server.deliver(subject: "Old promo", from: "promo@shop.test", at: t0)
        let newest = server.deliver(subject: "New promo", from: "Promo@Shop.test", at: t0.addingTimeInterval(60))
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()

        let list = try await ctx.triageSuggestions()
        #expect(list.map(\.id) == ["s2", "s1"])
        #expect(list[1].verdict == "Marketing" && list[0].verdict == "Low priority")
        try await ctx.accept(list[1])
        let sent = try #require(server.with { $0.triageCorrections.last })
        #expect(sent["emailId"]?.string == newest && sent["scope"]?.string == "sender" && sent["category"]?.string == "marketing")
        // No message from that sender here: nothing to name it by.
        await #expect(throws: TriageLearningError.noMessage) { try await ctx.accept(list[0]) }
        try await ctx.dismiss(list[0])
        try await ctx.dismiss(list[0])  // already gone is fine
        #expect(try await ctx.triageSuggestions().isEmpty)
    }

    @Test func aServerWithoutTriageLearnsNothing() async throws {
        let ctx = try context()
        #expect(await ctx.learnsTriage() == false)
        await #expect(throws: TriageLearningError.unsupported) { try await ctx.triageSuggestions() }
        await #expect(throws: TriageLearningError.unsupported) {
            try await ctx.correctTriage(emailId: "e1", TriageMove(category: "dev"), forSender: false)
        }
    }

    @Test @MainActor func aThreadOffersTheLanesItIsNotInAndOutOfImportant() async throws {
        server.with { $0.triage = true }
        let e = server.deliver(subject: "Hi", from: "pal@example.test", at: t0)
        server.with { s in
            s.emails[e]!.triage = ["importance": "high", "category": "person"]
            s.emails[e]!.keywords = ["$important"]
        }
        let record = AccountRecord(id: "test", sessionURL: URL(string: "https://jmap.example.test/session")!, username: "test", name: "test")
        let model = AccountModel(record: record, context: try context())
        model.learnsTriage = true
        await model.context.requestSync()
        await model.context.waitForSync()
        let thread = try #require(try model.context.mail.read { try $0.threads(in: Lane.listId("important")).first?.id })
        let offered = try #require(model.laneMoves(for: thread))
        #expect(offered.sender == "pal@example.test")
        #expect(offered.moves.map { $0.title } == ["Admin", "Dev", "Commerce", "Marketing", "Pitches", "Not Important"])
        model.learnsTriage = false
        #expect(model.laneMoves(for: thread)?.moves == nil)
    }

    @Test @MainActor func trashedNewsletterCanBeReverseTrainedBackToVisibleSplits() async throws {
        server.with {
            $0.triage = true
            $0.mailboxes["mb-trash"] = ("Trash", "trash")
        }
        let e = server.deliver(subject: "Login link from Substack", from: "substack@substack.com", at: t0, mailbox: "mb-trash")
        server.with { s in
            s.emails[e]!.triage = ["importance": "low", "category": "newsletter"]
        }
        let record = AccountRecord(id: "test", sessionURL: URL(string: "https://jmap.example.test/session")!, username: "test", name: "test")
        let model = AccountModel(record: record, context: try context())
        model.learnsTriage = true
        await model.context.requestSync()
        await model.context.waitForSync()
        let thread = try #require(try model.context.mail.read { try $0.threads(in: "mb-trash").first?.id })
        let offered = try #require(model.laneMoves(for: thread))
        #expect(offered.target.inTrash == true)
        #expect(offered.moves.map { $0.title }.contains("Important"))
        #expect(offered.moves.map { $0.title }.contains("Other"))
        // Already newsletter, so Newsletters isn't redundantly offered.
        #expect(!offered.moves.map { $0.title }.contains("Newsletters"))
    }

    @Test @MainActor func hiddenNewslettersLaneStillOffersNewslettersAsTrainingTarget() async throws {
        server.with { $0.triage = true }
        let e = server.deliver(subject: "Daily Digest", from: "digest@mixed.example", at: t0)
        server.with { s in
            s.emails[e]!.triage = ["importance": "normal", "category": "other"]
        }
        let record = AccountRecord(id: "test", sessionURL: URL(string: "https://jmap.example.test/session")!, username: "test", name: "test")
        let ctx = try context()
        var hiddenLanes = SampleMail.configuredLanes
        hiddenLanes.append(Lane(id: "newsletters", name: "Newsletters", rule: "category:newsletter", kind: .category, onlyHere: true, mac: .hidden, iPhone: .hidden))
        try await ctx.setLanes(hiddenLanes)
        let model = AccountModel(record: record, context: ctx)
        model.learnsTriage = true
        await model.context.requestSync()
        await model.context.waitForSync()
        let thread = try #require(try model.context.mail.read { try $0.threads(in: Lane.listId("other")).first?.id })
        let offered = try #require(model.laneMoves(for: thread))
        #expect(offered.moves.map { $0.title }.contains("Newsletters"))
    }

    @Test @MainActor func movingOutOfImportantToCategorySplitMovesImmediatelyLocallyAndRollsBackOnError() async throws {
        server.with { $0.triage = true }
        let e = server.deliver(subject: "Out for delivery!", from: "orders@cometeer.test", at: t0)
        server.with { s in
            s.emails[e]!.triage = ["importance": "high", "category": "person"]
            s.emails[e]!.keywords = ["$important"]
        }
        let ctx = try context()
        let record = AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test")
        let model = AccountModel(record: record, context: ctx)
        model.learnsTriage = true
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(try lane(ctx, "important") == ["Out for delivery!"])
        let thread = try #require(try ctx.mail.read { try $0.threads(in: Lane.listId("important")).first?.id })
        let offered = try #require(model.laneMoves(for: thread))
        let commerce = try #require(offered.moves.first { $0.lane.id == "receipts" })

        // Optimistic client-side move happens synchronously before the network call completes.
        model.teach(commerce, target: offered.target, forSender: false)
        #expect(try lane(ctx, "important").isEmpty)
        #expect(try lane(ctx, "receipts") == ["Out for delivery!"])

        // Wait for the server correction to land and verify importance was also dropped.
        for _ in 0..<200 where server.with({ $0.triageCorrections.isEmpty }) { try await Task.sleep(for: .milliseconds(5)) }
        let sent = try #require(server.with { $0.triageCorrections.last })
        #expect(sent["category"]?.string == "transactional")
        #expect(sent["importance"]?.string == "normal")
        await ctx.waitForSync()
        #expect(try lane(ctx, "important").isEmpty)
        #expect(try lane(ctx, "receipts") == ["Out for delivery!"])

        // Rollback restores prior split placement if local snapshot is rolled back.
        let target2 = try #require(try ctx.mail.read { try $0.triageTarget(inThread: thread) })
        try ctx.mail.write { db in
            try db.execute(sql: "UPDATE email SET rollup_id = 'shipping' WHERE id = ?", arguments: [target2.emailId])
        }
        func group() throws -> String? {
            try ctx.mail.read { try String.fetchOne($0, sql: "SELECT rollup_id FROM email WHERE id = ?", arguments: [target2.emailId]) }
        }
        let snap = try ctx.applyLocalTriage(threadId: thread, emailId: target2.emailId, move: TriageMove(category: "marketing", importance: "low"))
        #expect(try lane(ctx, "marketing") == ["Out for delivery!"])
        #expect(try group() == nil)
        ctx.rollbackLocalTriage(snap)
        #expect(try group() == "shipping")
        #expect(try lane(ctx, "receipts") == ["Out for delivery!"])
        #expect(try lane(ctx, "marketing").isEmpty)
    }

    @Test @MainActor func importantCategoryThreadDisplaysExclusivelyInImportantAndReturnsToCategoryWhenDemoted() async throws {
        server.with { $0.triage = true }
        let e = server.deliver(subject: "Security alert", from: "notifications@github.com", at: t0)
        server.with { s in
            s.emails[e]!.triage = ["importance": "high", "category": "dev"]
            s.emails[e]!.keywords = ["$important"]
        }
        let ctx = try context()
        let record = AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test")
        let model = AccountModel(record: record, context: ctx)
        model.learnsTriage = true
        await ctx.requestSync()
        await ctx.waitForSync()

        // Displays only in Important, never duplicated in Dev, while retaining category = dev.
        #expect(try lane(ctx, "important") == ["Security alert"])
        #expect(try lane(ctx, "dev").isEmpty)
        let thread = try #require(try ctx.mail.read { try $0.threads(in: Lane.listId("important")).first?.id })
        let offered = try #require(model.laneMoves(for: thread))
        #expect(offered.target.category == "dev")
        #expect(offered.moves.map(\.title) == ["Admin", "Dev", "Commerce", "Marketing", "Pitches", "Other", "Not Important"])

        // Marking Not Important preserves category = dev and drops the thread straight back into Dev.
        let notImp = try #require(offered.moves.first { $0.move == .notImportant })
        model.teach(notImp, target: offered.target, forSender: false)
        #expect(try lane(ctx, "important").isEmpty)
        #expect(try lane(ctx, "dev") == ["Security alert"])

        // Moving back to Important removes it from Dev and shows it only in Important again.
        let offeredInDev = try #require(model.laneMoves(for: thread))
        let toImp = try #require(offeredInDev.moves.first { $0.lane.id == "important" })
        model.teach(toImp, target: offeredInDev.target, forSender: false)
        #expect(try lane(ctx, "important") == ["Security alert"])
        #expect(try lane(ctx, "dev").isEmpty)
    }
}
