import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Daily-driver Wave 3 tests: untriaged GitHub routing, Dev split rollups, recipient autocomplete,
/// local attachment upload, `HOLDFOR` delayed-send + cancel, and flat bulk split moves.
@Suite struct DailyDriverComposeTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-daily3-\(UUID().uuidString)")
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

    @Test func untriagedGitHubWithListIdLandsOnlyInDevNotNewsletters() async throws {
        server.deliver(subject: "[org/repo] Run failed: CI", from: "notifications@github.com", at: t0,
                       listId: "<repo.org.github.com>")
        server.deliver(subject: "Morning Dispatch", from: "hello@newsletter.thedispatch.com", at: t0.addingTimeInterval(60),
                       listId: "<dispatch.thedispatch.com>")
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()

        #expect(try lane(ctx, "dev") == ["[org/repo] Run failed: CI"])
        #expect(try lane(ctx, "other") == ["Morning Dispatch"])
    }

    @Test func devRollupSeparatesGitHubCommentsFromCIRunsAndSupportsCustomCommerceRollups() async throws {
        server.with { $0.triage = true }
        let ci1 = server.deliver(subject: "[alex/app] Run failed: build", from: "notifications@github.com", at: t0, thread: "t-ci1")
        let ci2 = server.deliver(subject: "[alex/app] Run failed: lint", from: "notifications@github.com", at: t0.addingTimeInterval(60), thread: "t-ci2")
        let resolved = server.deliver(subject: "[RESOLVED] Disk space warning", from: "grafana@alerts.example.test", at: t0.addingTimeInterval(120), thread: "t-res")
        let firing = server.deliver(subject: "[FIRING:1] Production DB down", from: "grafana@alerts.example.test", at: t0.addingTimeInterval(180), thread: "t-fire")
        let comment = server.deliver(subject: "Re: [alex/app] Fix auth bug (#42)", from: "notifications@github.com", at: t0.addingTimeInterval(240), thread: "t-comment")
        let notice = server.deliver(subject: "[Notice] Updates to R2 pricing", from: "em@em1.cloudflare.com", at: t0.addingTimeInterval(300), thread: "t-cf")
        let delivery = server.deliver(subject: "Out for delivery!", from: "support@cometeer.com", at: t0.addingTimeInterval(360), thread: "t-ship")
        let receipt = server.deliver(subject: "Receipt for your order", from: "orders@shop.test", at: t0.addingTimeInterval(420), thread: "t-rec")
        server.with { s in
            s.emails[ci1]!.triage = ["importance": "low", "category": "dev"]
            s.emails[ci2]!.triage = ["importance": "low", "category": "dev"]
            s.emails[resolved]!.triage = ["importance": "low", "category": "alert"]
            s.emails[firing]!.triage = ["importance": "high", "category": "alert"]
            s.emails[firing]!.keywords = ["$important"]
            s.emails[comment]!.triage = ["importance": "normal", "category": "dev"]
            s.emails[notice]!.triage = ["importance": "normal", "category": "dev"]
            s.emails[delivery]!.triage = ["importance": "normal", "category": "transactional"]
            s.emails[receipt]!.triage = ["importance": "normal", "category": "transactional"]
        }

        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()

        // Dev default rollups separate GitHub CI runs from GitHub Comments, keep Grafana Resolved alerts,
        // and leave standalone notices (Cloudflare) and Important firing alerts out of Dev rollups.
        let devGroups = try ctx.mail.read { try $0.rollupGroups(inLane: "dev") }
        let ciGroup = try #require(devGroups.first { $0.id == "dev-ci" })
        #expect(ciGroup.sender == "GitHub" && ciGroup.label == "CI runs")
        #expect(Set(ciGroup.threadIds) == ["t-ci1", "t-ci2"])
        let commentGroup = try #require(devGroups.first { $0.id == "dev-github-comments" })
        #expect(commentGroup.sender == "GitHub" && commentGroup.label == "Comments")
        #expect(commentGroup.threadIds == ["t-comment"])
        let resolvedGroup = try #require(devGroups.first { $0.id == "dev-resolved" })
        #expect(resolvedGroup.threadIds == ["t-res"])
        let allDevRolled = Set(devGroups.flatMap(\.threadIds))
        #expect(!allDevRolled.contains("t-fire"))
        #expect(!allDevRolled.contains("t-cf"))

        // Commerce starts with no rollups, and runtime edits add rollups without a deploy.
        #expect(try ctx.mail.read { try $0.rollupGroups(inLane: "receipts") }.isEmpty)
        var lanes = try await ctx.storedLanes()
        let commerceIdx = try #require(lanes.firstIndex { $0.id == "receipts" })
        lanes[commerceIdx].rollups = [
            RollupRule(id: "commerce-shipping", name: "Shipping", rule: "subject:\"out for delivery\" or subject:shipped")
        ]
        try await ctx.setLanes(lanes, sync: false)

        let commerceGroups = try ctx.mail.read { try $0.rollupGroups(inLane: "receipts") }
        #expect(commerceGroups.count == 1)
        #expect(commerceGroups[0].label == "Shipping")
        #expect(commerceGroups[0].threadIds == ["t-ship"])
    }

    @Test func recipientSuggestionsPrioritizeKnownContactsAndExcludeExisting() async throws {
        server.deliver(subject: "Hi", from: "me@example.test", to: ["alice@friend.test"], at: t0, mailbox: "mb-sent")
        server.deliver(subject: "Hey", from: "alex.stranger@other.test", at: t0.addingTimeInterval(60))
        server.deliver(subject: "Also", from: "alicia@corp.test", at: t0.addingTimeInterval(120))
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()

        let matches = try ctx.mail.read { try $0.suggestRecipients(matching: "al", excluding: ["alicia@corp.test"], limit: 6) }
        #expect(matches.first?.email == "alice@friend.test")
        #expect(matches.contains { $0.email == "alex.stranger@other.test" })
        #expect(!matches.contains { $0.email == "alicia@corp.test" })
    }

    @Test func uploadAttachmentStoresBlobAndReturnsDraftAttachment() async throws {
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()

        let payload = Data("hello attachment".utf8)
        let att = try await ctx.uploadAttachment(data: payload, name: "notes.txt", contentType: "text/plain")
        #expect(att.name == "notes.txt")
        #expect(att.type == "text/plain")
        #expect(att.size == payload.count)
        let uploaded = try #require(server.with { $0.uploads.last })
        #expect(uploaded.blobId == att.blobId)
        #expect(uploaded.data == payload)
    }

    @Test func holdForSendAttachesEnvelopeParameterAndCancelsCleanly() async throws {
        server.with { s in
            s.outbound = true
            s.maxDelayedSend = 30
        }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()

        let draft = Draft(
            id: "d-hold",
            identityId: "id-me",
            to: [EmailAddress(name: nil, email: "pal@example.test")],
            subject: "Hold me",
            body: "Wait ten seconds"
        )
        try await ctx.saveDraftLocally(draft)
        let intent = try await ctx.send(draftId: draft.id, holdFor: 10)
        #expect(intent.state == .submitted)
        let subId = try #require(intent.submissionId)

        let create = try #require(server.with { $0.submissionCreates.last })
        let holdFor = create["envelope"]?["mailFrom"]?["parameters"]?["HOLDFOR"]?.string
        #expect(holdFor == "10")

        let canceled = try await ctx.cancelSend(submissionId: subId)
        #expect(canceled == true)
        #expect(server.with { $0.canceled.contains(subId) })
    }

    @Test @MainActor func bulkLaneMoveTeachesAllSelectedThreadsAsSingleMessageCorrections() async throws {
        server.with { $0.triage = true }
        let e1 = server.deliver(subject: "News 1", from: "a@pub.test", at: t0, thread: "t-b1")
        let e2 = server.deliver(subject: "News 2", from: "b@pub.test", at: t0.addingTimeInterval(60), thread: "t-b2")
        server.with { s in
            s.emails[e1]!.triage = ["importance": "normal", "category": "other"]
            s.emails[e2]!.triage = ["importance": "normal", "category": "other"]
        }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()

        let record = AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test")
        let model = AccountModel(record: record, context: ctx)
        model.learnsTriage = true
        let moves = model.bulkLaneMoves()
        let toMarketing = try #require(moves.first { $0.id == "marketing" })
        model.teachBulk(toMarketing, threadIds: ["t-b1", "t-b2"])
        for _ in 0..<200 where server.with({ $0.triageCorrections.count }) < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(50))
        await ctx.requestSync()
        await ctx.waitForSync()

        let corrections = server.with { $0.triageCorrections }
        #expect(corrections.count == 2)
        #expect(Set(corrections.compactMap { $0["emailId"]?.string }) == [e1, e2])
        #expect(corrections.allSatisfy { $0["category"]?.string == "marketing" && $0["scope"]?.string == "email" })
        #expect(Set(try lane(ctx, "marketing")) == ["News 1", "News 2"])
    }

    @Test @MainActor func threadsChangedPatchKeepsCollapsedRollupThreadsHidden() async throws {
        server.with { $0.triage = true }
        let ci = server.deliver(subject: "[repo] Run failed: CI", from: "notifications@github.com", at: t0, thread: "t-ci")
        let keep = server.deliver(subject: "Deploy review needed", from: "engineer@company.test", at: t0.addingTimeInterval(60), thread: "t-keep")
        server.with { s in
            s.emails[ci]!.triage = ["importance": "low", "category": "dev", "reason": "ci activity"]
            s.emails[keep]!.triage = ["importance": "normal", "category": "dev"]
        }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()

        let record = AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test")
        let model = AccountModel(record: record, context: ctx)
        try ctx.mail.write { try $0.execute(sql: "UPDATE email SET rollup_id = 'deleted' WHERE id = ?", arguments: [ci]) }
        model.selectedMailbox = .lane("dev")
        #expect(!model.rows.contains { $0.id == "t-ci" })
        await model.settleRollups()
        #expect(model.rollups.count == 1)
        model.selectedMailbox = .role("inbox")
        model.selectedMailbox = .lane("dev")
        #expect(model.rows.map(\.id) == ["t-keep"])
        let added = server.deliver(subject: "[repo] Run failed: CI", from: "notifications@github.com", at: t0.addingTimeInterval(120), thread: "t-new")
        server.with { $0.emails[added]!.triage = ["importance": "low", "category": "dev", "reason": "ci activity"] }
        await ctx.requestSync()
        await ctx.waitForSync()
        model.handle(.threadsChanged(["t-new"]))
        #expect(!model.rows.contains { $0.id == "t-new" })
        await model.settleRollups()
        #expect(model.rollups.flatMap(\.threadIds).contains("t-new"))
        #expect(model.rows.map(\.id) == ["t-keep"])

        // A live update on the rolled-up thread (e.g. toggling read) must not leak it back into `rows`.
        try await ctx.setSeen(threadId: "t-ci", true)
        model.handle(.threadsChanged(["t-ci"]))
        #expect(model.rows.map(\.id) == ["t-keep"])
    }

    @Test @MainActor func paletteBulkSelectionReplacesSingleMoveToSplitCommands() async throws {
        server.with { $0.triage = true }
        let e1 = server.deliver(subject: "Seed pitch A", from: "a@startup.test", at: t0, thread: "t-p1")
        let e2 = server.deliver(subject: "Seed pitch B", from: "b@startup.test", at: t0.addingTimeInterval(60), thread: "t-p2")
        server.with { s in
            s.emails[e1]!.triage = ["importance": "normal", "category": "other"]
            s.emails[e2]!.triage = ["importance": "normal", "category": "other"]
        }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()

        let record = AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test")
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.models.first)
        model.learnsTriage = true
        model.selectedMailbox = .lane("other")
        model.selection = "t-p2"

        // With 2 picked threads, ⌘K must not offer single-thread `teach.one.*` commands that shadow bulk moves.
        var cleared = false
        let bulk = Commands.all(app, model, targets: ["t-p1", "t-p2"]) { cleared = true; return true }
        #expect(!bulk.contains { $0.id.hasPrefix("teach.one.") })
        let matches = Commands.filter(bulk, "pitches")
        let first = try #require(matches.first)
        #expect(first.id == "teach.bulk.pitches")
        #expect(first.title == "Move 2 Conversations to Pitches")

        first.run()
        #expect(cleared)
        for _ in 0..<200 where server.with({ $0.triageCorrections.count }) < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(50))
        await ctx.requestSync()
        await ctx.waitForSync()

        let corrections = server.with { $0.triageCorrections }
        #expect(corrections.count == 2)
        #expect(Set(corrections.compactMap { $0["emailId"]?.string }) == [e1, e2])
        #expect(corrections.allSatisfy { $0["category"]?.string == "pitch" })
        #expect(Set(try lane(ctx, "pitches")) == ["Seed pitch A", "Seed pitch B"])
        #expect(try lane(ctx, "other").isEmpty)

        // With empty targets (e.g. picksDropped), ⌘K must offer neither single nor bulk teach commands.
        let empty = Commands.all(app, model, targets: [])
        #expect(!empty.contains { $0.id.hasPrefix("teach.") })
    }

    @Test @MainActor func clearRollupDeletesMultiMessageUnstarredThreadsAndKeepsStarred() async throws {
        server.with { $0.triage = true; $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        let c1 = server.deliver(subject: "Re: [sample/trail-log] feat: PR #1", from: "notifications@github.com", at: t0, thread: "t-gh1")
        let c2 = server.deliver(subject: "Re: [sample/trail-log] feat: PR #1", from: "notifications@github.com", at: t0.addingTimeInterval(60), thread: "t-gh1")
        let p1 = server.deliver(subject: "Re: [sample/trail-log] chore: PR #2", from: "notifications@github.com", at: t0.addingTimeInterval(120), thread: "t-gh2")
        let p2 = server.deliver(subject: "Re: [sample/trail-log] chore: PR #2", from: "notifications@github.com", at: t0.addingTimeInterval(180), thread: "t-gh2")
        let s1 = server.deliver(subject: "Re: [sample/trail-log] fix: PR #3", from: "notifications@github.com", at: t0.addingTimeInterval(240), thread: "t-gh3")
        let s2 = server.deliver(subject: "Re: [sample/trail-log] fix: PR #3", from: "notifications@github.com", at: t0.addingTimeInterval(300), thread: "t-gh3")
        server.with { s in
            for id in [c1, c2, p1, p2, s1, s2] {
                s.emails[id]!.triage = ["importance": "normal", "category": "dev", "reason": "GitHub: author"]
            }
            // One message of t-gh2 is already in Trash while the newer one is in Inbox.
            s.emails[p1]!.mailboxIds = ["mb-trash"]
            // One message of t-gh3 is starred; the whole thread must stay.
            s.emails[s1]!.keywords.insert("$flagged")
        }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()

        // Split-wide clearTargets(inList:) still skips multi-message threads.
        let listClear = try ctx.mail.read { try $0.clearTargets(inList: Lane.listId("dev")) }
        #expect(listClear.threads.isEmpty)

        // Rollup clear deletes both unstarred multi-message threads and leaves the starred thread behind.
        let record = AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test")
        let model = AccountModel(record: record, context: ctx)
        model.selectedMailbox = .lane("dev")
        await model.settleRollups()
        let comments = try #require(model.rollups.first { $0.id == "dev-github-comments" })
        #expect(Set(comments.threadIds) == ["t-gh1", "t-gh2", "t-gh3"])

        model.clearRollup(threadIds: comments.threadIds)
        for _ in 0..<200 {
            let remaining = try lane(ctx, "dev")
            if remaining.count == 1 { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        await ctx.waitForSync()

        #expect(try lane(ctx, "dev") == ["Re: [sample/trail-log] fix: PR #3"])
        let trashed = try ctx.mail.read { db in try db.threads(in: "mb-trash").map(\.subject) }
        #expect(Set(trashed) == ["Re: [sample/trail-log] feat: PR #1", "Re: [sample/trail-log] chore: PR #2"])
    }
    @Test @MainActor func rollupPreservesArchivedPersonalMail() async throws {
        server.with { $0.triage = true; $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        let c1 = server.deliver(subject: "Re: [sample/trail-log] feat: PR #1", from: "person@example.org", at: t0, thread: "t-gh1")
        let c2 = server.deliver(subject: "Re: [sample/trail-log] feat: PR #1", from: "notifications@github.com", at: t0.addingTimeInterval(60), thread: "t-gh1")
        let p1 = server.deliver(subject: "Re: [sample/trail-log] chore: PR #2", from: "notifications@github.com", at: t0.addingTimeInterval(120), thread: "t-gh2")
        let p2 = server.deliver(subject: "Re: [sample/trail-log] chore: PR #2", from: "notifications@github.com", at: t0.addingTimeInterval(180), thread: "t-gh2")
        let s1 = server.deliver(subject: "Re: [sample/trail-log] fix: PR #3", from: "notifications@github.com", at: t0.addingTimeInterval(240), thread: "t-gh3")
        let s2 = server.deliver(subject: "Re: [sample/trail-log] fix: PR #3", from: "notifications@github.com", at: t0.addingTimeInterval(300), thread: "t-gh3")
        server.with { s in
            for id in [c1, c2, p1, p2, s1, s2] {
                s.emails[id]!.triage = ["importance": "normal", "category": "dev", "reason": "GitHub: author"]
            }
            // One message of t-gh2 is already in Trash while the newer one is in Inbox.
            s.emails[p1]!.mailboxIds = ["mb-trash"]
            // One message of t-gh3 is starred; the whole thread must stay.
            s.emails[s1]!.keywords.insert("$flagged")
        }
        server.with { $0.emails[c1]!.mailboxIds = ["mb-archive"]; $0.emails[c1]!.triage = ["importance":"high","category":"person","reason":"Direct"] }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()

        // Split-wide clearTargets(inList:) still skips multi-message threads.
        let listClear = try ctx.mail.read { try $0.clearTargets(inList: Lane.listId("dev")) }
        #expect(listClear.threads.isEmpty)

        // Rollup clear deletes both unstarred multi-message threads and leaves the starred thread behind.
        let record = AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test")
        let model = AccountModel(record: record, context: ctx)
        model.selectedMailbox = .lane("dev")
        await model.settleRollups()
        let comments = try #require(model.rollups.first { $0.id == "dev-github-comments" })
        #expect(Set(comments.threadIds) == ["t-gh1", "t-gh2", "t-gh3"])

        model.clearRollup(threadIds: comments.threadIds)
        for _ in 0..<200 {
            let remaining = try lane(ctx, "dev")
            if remaining.count == 1 { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        await ctx.waitForSync()

        #expect(try lane(ctx, "dev") == ["Re: [sample/trail-log] fix: PR #3"])
        #expect(server.with { $0.emails[c1]?.mailboxIds == ["mb-archive"] })
        let trashed = try ctx.mail.read { db in try db.threads(in: "mb-trash").map(\.subject) }
        #expect(Set(trashed) == ["Re: [sample/trail-log] feat: PR #1", "Re: [sample/trail-log] chore: PR #2"])
    }
}