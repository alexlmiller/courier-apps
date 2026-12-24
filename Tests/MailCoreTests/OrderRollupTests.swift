import Foundation
import GRDB
import Testing
@testable import MailCore

@Suite struct OrderRollupTests {
    let server = FakeJMAPServer()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func context(id: String = "a") throws -> AccountContext {
        server.with {
            $0.triage = true
            $0.mailboxes["trash"] = ("Trash", "trash")
            $0.mailboxes["junk"] = ("Junk", "junk")
            $0.mailboxes["label"] = ("Invoices", nil)
        }
        return try AccountContext(id: id, directory: URL.temporaryDirectory.appending(path: "orders-\(UUID().uuidString)"),
                                  client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    func triage(_ ids: [String], key: String = "merchant:42", version: Int = 1, status: String = "shipped") -> JSONValue {
        let messages: [JSONValue] = ids.map { id in
            ["emailId": .string(id), "threadId": "from-projection", "subject": "Shipped", "sender": "Shop",
             "receivedAt": "2026-11-15T06:30:00Z", "status": .string(status), "tracking": ["123"]]
        }
        return ["category": "transactional", "importance": "normal", "order": [
            "id": .string(key), "version": .number(Double(version)), "merchant": "Shop", "status": .string(status),
            "itemSummary": "Four spools", "itemCount": 4, "messages": .array(messages),
            "shipments": [
                ["carrier": "UPS", "tracking": "123", "status": "delivered", "trackingUrl": "https://www.ups.com/track"],
                ["carrier": "FedEx", "tracking": "456", "status": "inTransit", "estimates": ["Mon", "Tue"]]
            ]
        ]]
    }

    @Test func orderDecodingIsOptionalAndLinksRequireTrustedSchemesAndCarriers() throws {
        let invalid: JSONValue = ["category": "transactional", "order": ["id": "x", "version": "v2"]]
        let triaged = try invalid.decode(TriageDTO.self)
        #expect(triaged.category == "transactional" && triaged.order == nil)
        let data = triage(["e"], status: "futureStatus")
        var order = try #require(try data.decode(TriageDTO.self).order)
        #expect(order.status == .unknown)
        #expect(order.shipments.first?.trackingLink?.host() == "www.ups.com")
        order.shipments[0].trackingUrl = "https://www.ups.com.other.example.test/track"
        #expect(order.shipments[0].trackingLink == nil)
        for unsafe in ["http://shop.test", "https://shop.test@evil.test", "https://shop.test:5555", "file:///no"] {
            order.orderUrl = unsafe
            #expect(order.orderLink == nil)
        }
    }

    @Test func deltaBackfillArchiveUndoAndNewArrivalAcrossThreads() async throws {
        let ctx = try context()
        let first = server.deliver(subject: "Confirmed", at: t0, thread: "mixed")
        let second = server.deliver(subject: "Parcel", at: t0.addingTimeInterval(60), thread: "parcel")
        let other = server.deliver(subject: "Unrelated", at: t0, thread: "mixed")
        let old = server.deliver(subject: "Old", at: t0, mailbox: "mb-archive")
        let removed = server.deliver(subject: "Deleted", at: t0, mailbox: "trash")
        server.setMailboxes(first, ["mb-inbox", "label"])
        await sync(ctx)
        #expect(try ctx.orderRollups().isEmpty)
        let ids = [first, second, old, removed]
        for id in ids { server.setTriage(id, triage(ids + ["missing"], status: "partiallyDelivered")) }
        await sync(ctx)
        let order = try #require(try ctx.orderRollups().first)
        #expect(order.order.messages.first?.emailId == second)
        #expect(order.order.messages.first?.threadId == "parcel")
        #expect(order.order.status == .partiallyDelivered)
        #expect(order.order.shipments.count == 2)
        #expect(order.order.shipments.last?.estimates == ["Mon", "Tue"])
        #expect(order.active && order.unread)
        #expect(order.emailIds == Set(ids))
        #expect(order.inboxEmailIds == [first, second])
        #expect(order.unreadEmailIds == [first, second, old])
        #expect(order.mailboxByEmailId[first] == "Inbox")
        #expect(order.mailboxByEmailId[removed] == "Trash")
        try await ctx.nameOrder(order.id, name: "  Printer supplies  ")
        #expect(try ctx.orderRollups().first?.name == "Printer supplies")
        try await ctx.markOrderRead(order)
        await ctx.waitForSync()
        let read = try #require(try ctx.orderRollups().first)
        #expect(!read.unread && read.order.status == .partiallyDelivered)
        #expect(server.with { $0.emails[other]?.keywords.isEmpty == true && $0.emails[removed]?.keywords.isEmpty == true })

        let undo = try #require(try await ctx.archiveOrder(read))
        await ctx.waitForSync()
        #expect(try ctx.orderRollups().first?.active == false)
        #expect(server.with { $0.emails[first]?.mailboxIds } == ["mb-archive", "label"])
        #expect(server.with { $0.emails[second]?.mailboxIds } == ["mb-archive"])
        #expect(server.with { $0.emails[other]?.mailboxIds } == ["mb-inbox"])
        #expect(server.with { $0.emails[removed]?.mailboxIds } == ["trash"])
        try await ctx.undo(undo)
        await ctx.waitForSync()
        #expect(try ctx.orderRollups().first?.inboxEmailIds == [first, second])
        try await ctx.archiveOrder(read)
        await ctx.waitForSync()
        let update = server.deliver(subject: "Delivered", at: t0.addingTimeInterval(120), thread: "parcel")
        server.setTriage(update, triage(ids + [update], version: 2, status: "delivered"))
        await sync(ctx)
        let reopened = try #require(try ctx.orderRollups().first)
        #expect(reopened.order.status == .delivered && reopened.active && reopened.unread)
        #expect(reopened.inboxEmailIds == [update])
        #expect(reopened.name == "Printer supplies")
        #expect(reopened.emailIds == Set(ids + [update]))
        #expect(try await ctx.archiveOrder(read) == nil)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[update]?.mailboxIds } == ["mb-inbox"])
        try await ctx.nameOrder(order.id, name: nil)
        #expect(try ctx.orderRollups().first?.name == nil)
    }

    @Test func mixedThreadOrderRowsAndBulkActionsAreScopedToCommerce() async throws {
        let ctx = try context()
        let lane = Lane(id: "receipts", name: "Shopping", rule: "category:transactional", rollups: [
            RollupRule(id: "shipping", name: "Shipping", rule: "subject:shipping"),
        ])
        try await ctx.setLanes(Lane.defaults + [lane], sync: false)
        let order = server.deliver(subject: "Shipping confirmation", at: t0.addingTimeInterval(3), thread: "only")
        let old = server.deliver(subject: "Bank", at: t0, thread: "bank")
        let item = server.deliver(subject: "Shipping package", at: t0.addingTimeInterval(2), thread: "mixed")
        let bank = server.deliver(subject: "Shipping policy", at: t0.addingTimeInterval(1), thread: "mixed")
        let important = server.deliver(subject: "Shipping alert", at: t0, thread: "important")
        for id in [order, item, important] { server.setTriage(id, triage([order, item, important])) }
        for id in [old, bank] { server.setTriage(id, ["category": "transactional"]) }
        server.setKeyword(bank, "$seen", true)
        server.setKeyword(important, "$important", true)
        await sync(ctx)
        try ctx.mail.read { db in
            let page = try db.threads(in: lane.listId, limit: 1, excludingOrders: true)
            let mixed = try #require(page.first)
            #expect(mixed.id == "mixed" && mixed.subject == "Shipping policy")
            #expect(mixed.shownId == bank && mixed.messageCount == 1 && mixed.unreadCount == 0)
            #expect(try db.threads(in: lane.listId, after: mixed, excludingOrders: true).map(\.id) == ["bank"])
            #expect(try db.threads(ids: ["mixed", "only"], in: lane.listId, excludingOrders: true) == page)
            #expect(try db.threads(in: lane.listId).count == 3)
            #expect(try db.threads(in: "mb-inbox", excludingOrders: true).count == 4)
            #expect(try db.threads(in: "lane:important", excludingOrders: true).map(\.id) == ["important"])
            #expect(try db.search(SearchQuery("confirmation")).count == 1)
            let groups = try db.rollupGroups(inLane: lane.id, excludingOrders: true)
            #expect(groups.first?.threadIds == ["mixed"])
            #expect(groups.first?.items.first?.emailId == bank)
            #expect(try db.rollupTargets(groups, threads: ["mixed"], lane: lane.id) == [bank])
            #expect(try db.clearTargets(inList: lane.listId).emails == [old])
            #expect(try db.rollupGroups(inLane: lane.id).first?.count == 2)
        }
    }

    @Test func mixedRowActionsLeaveOrderMembersAndOtherSplitsIntact() async throws {
        let ctx = try context()
        let order = server.deliver(subject: "Shipping", at: t0.addingTimeInterval(2), thread: "mixed")
        let regular = server.deliver(subject: "Shipping insurance policy", at: t0, thread: "mixed")
        server.setTriage(order, triage([order]))
        server.setTriage(regular, ["category": "transactional"])
        let commerce = Lane(id: "receipts", name: "Commerce", rule: "category:transactional")
        let custom = Lane(id: "finance", name: "Finance", rule: "subject:shipping",
                          rollups: [RollupRule(id: "ins", name: "Insurance", rule: "subject:shipping")])
        try await ctx.setLanes([commerce, custom], sync: false)
        await sync(ctx)
        try ctx.mail.read { db in
            #expect(try db.threads(in: custom.listId, excludingOrders: true).first?.messageCount == 2)
            let groups = try db.rollupGroups(inLane: custom.id, excludingOrders: true)
            #expect(try db.rollupTargets(groups, threads: ["mixed"], lane: custom.id) == [regular, order])
        }
        try await ctx.setSeen(threadIds: ["mixed"], true, excludingOrders: true)
        try await ctx.setFlagged(threadIds: ["mixed"], true, excludingOrders: true)
        try await ctx.setLabel(threadIds: ["mixed"], mailboxId: "label", on: true, excludingOrders: true)
        #expect(try await ctx.labels(ofThreads: ["mixed"], excludingOrders: true) == ["mb-inbox", "label"])
        #expect(try await ctx.labels(ofThreads: ["mixed"]) == ["mb-inbox"])
        let done = try #require(try await ctx.archive(threadIds: ["mixed"], excludingOrders: true))
        await ctx.waitForSync()
        #expect(server.with { $0.emails[order]?.keywords } == [])
        #expect(server.with { $0.emails[regular]?.keywords } == ["$seen", "$flagged"])
        #expect(server.with { $0.emails[order]?.mailboxIds } == ["mb-inbox"])
        #expect(server.with { $0.emails[regular]?.mailboxIds } == ["mb-archive", "label"])
        try await ctx.undo(done)
        await ctx.waitForSync()
        try await ctx.move(threadIds: ["mixed"], toRole: "trash", excludingOrders: true)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[order]?.mailboxIds } == ["mb-inbox"])
        #expect(server.with { $0.emails[regular]?.mailboxIds } == ["trash"])
        var disabled = commerce
        disabled.enabled = false
        try await ctx.setLanes([disabled], sync: false)
        #expect(!disabled.showsOrders)
        #expect(try ctx.mail.read { try $0.threads(in: Lane.other.listId, excludingOrders: true).map(\.id) } == ["mixed"])
        try await ctx.setLanes([], sync: false)
        #expect(try ctx.mail.read { try $0.threads(in: Lane.other.listId, excludingOrders: true).map(\.id) } == ["mixed"])
    }

    @Test func upgradeCatchUpReadsOnlyRecentCommerceWithoutOverwritingKeywordsOrOlderStatus() async throws {
        let ctx = try context()
        server.with { $0.orders = true }
        let a = server.deliver(subject: "Delivery", at: Date())
        let b = server.deliver(subject: "Confirmed", at: Date().addingTimeInterval(-3600))
        let c = server.deliver(subject: "Old", at: Date().addingTimeInterval(-60 * 86_400))
        for id in [a, b, c] { server.setTriage(id, ["category": "transactional"]) }
        await sync(ctx)
        try ctx.mail.write { db in
            try db.queueLegacyOrderRefresh()
            try db.setKeywords(a, ["$seen"])
        }
        // An older app consumed the server's changes but didn't know how to persist orders.
        server.with {
            $0.emails[a]?.triage = triage([a, b], version: 4, status: "delivered")
            $0.emails[b]?.triage = triage([a, b], version: 1, status: "confirmed")
            $0.emails[c]?.triage = triage([c], key: "other")
        }
        await sync(ctx)
        let order = try #require(try ctx.orderRollups().first)
        #expect(try ctx.orderRollups().count == 1)
        #expect(order.order.status == .delivered)
        #expect(order.emailIds == [a, b] && order.unreadEmailIds == [b])
        #expect(try ctx.mail.read { try $0.meta(MetaKey.orderRefresh) } == nil)
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM purchase_order") } == 1)

        // A fresh Email state epoch can restart order revisions at a lower number.
        server.with {
            $0.emails[a]?.triage = triage([a, b], version: 2, status: "delayed")
            $0.emails[b]?.triage = triage([a, b], version: 2, status: "delayed")
            $0.emails[c]?.triage = nil
        }
        try await ctx.reconcileEmail()
        #expect(try ctx.orderRollups().first?.order.status == .delayed)
    }

    @Test func offlineDoneProtectsNewMailAndPersistsOneExactPatch() async throws {
        let ctx = try context()
        let a = server.deliver(subject: "One", at: t0, thread: "one")
        let b = server.deliver(subject: "Two", at: t0, thread: "two")
        for id in [a, b] { server.setTriage(id, triage([a, b])) }
        await sync(ctx)
        let snapshot = try #require(try ctx.orderRollups().first)
        let c = server.deliver(subject: "Later", at: t0.addingTimeInterval(1), thread: "two")
        server.setTriage(c, triage([a, b, c], version: 2))
        await sync(ctx)
        server.with { $0.offline = true }
        let undo = try #require(try await ctx.archiveOrder(snapshot))
        await ctx.waitForSync()
        let patches = try ctx.mail.read { try $0.pendingPatches() }
        #expect(patches.count == 1)
        #expect(Set(patches[0].patches.keys) == [a, b])
        #expect(try ctx.orderRollups().first?.inboxEmailIds == [c])
        try await ctx.undo(undo)
        await ctx.waitForSync()
        #expect(try ctx.orderRollups().first?.inboxEmailIds == [a, b, c])
        try await ctx.close()
    }

    @Test func staleSelectionCannotMoveReclassifiedOrTrashedMailAndAccountsAreIsolated() async throws {
        let a = try context(), b = try context(id: "b")
        let x = server.deliver(subject: "Shop", at: t0)
        let y = server.deliver(subject: "Parcel", at: t0)
        for id in [x, y] { server.setTriage(id, triage([x, y])) }
        await sync(a)
        await sync(b)
        let order = try #require(try a.orderRollups().first)
        try await a.nameOrder(order.id, name: "Supplies")
        #expect(try b.orderRollups().first?.name == nil)
        #expect(try await b.archiveOrder(order) == nil)
        server.setTriage(x, ["category": "transactional"])
        server.setMailboxes(y, ["trash"])
        await sync(a)
        #expect(try a.orderRollups().isEmpty)
        #expect(try await a.markOrderRead(order) == nil)
        #expect(try await a.archiveOrder(order) == nil)
        server.destroy(y)
        await sync(a)
        #expect(try a.mail.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM purchase_order") } == 0)
    }
}
