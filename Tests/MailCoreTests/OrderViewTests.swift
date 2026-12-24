import Foundation
import Testing
@testable import MailCore
@testable import MailUI

extension OrderRollupTests {
    @Test @MainActor func orderCardStaysSeparateEvenWhenOtherRollupsAreExpanded() async throws {
        let ctx = try context()
        let lane = Lane(id: "shop", name: "Shopping", rule: "category:transactional", rollups: [
            RollupRule(id: "shipping", name: "Shipping", rule: "subject:shipping")
        ])
        try await ctx.setLanes(Lane.defaults + [lane], sync: false)
        let parcel = server.deliver(subject: "Shipping update", at: t0, thread: "parcel")
        let unrelated = server.deliver(subject: "Shipping policy", at: t0.addingTimeInterval(1), thread: "policy")
        let invoice = server.deliver(subject: "Service invoice", at: t0.addingTimeInterval(2), thread: "invoice")
        server.setTriage(parcel, triage([parcel], status: "outForDelivery"))
        for id in [unrelated, invoice] { server.setTriage(id, ["category": "transactional"]) }
        await sync(ctx)
        let account = AccountRecord(id: ctx.id, sessionURL: server.sessionURL, username: "test", name: "Test")
        let model = AccountModel(record: account, context: ctx)
        defer { model.stop() }
        model.selectedMailbox = .lane(lane.id)
        await model.settleRollups()
        #expect(model.rows.map(\.id) == ["invoice"])
        #expect(model.rollups.flatMap(\.threadIds) == ["policy"])
        let order = try #require(model.orders.first)
        #expect(order.unread && order.order.heading == "Out for delivery")
        #expect(order.rowDescription == "Four spools · 2 packages")
        model.ordersExpanded = false
        model.showRolledUpInCurrentLane = true
        await model.settleRollups()
        #expect(model.rows.map(\.id) == ["invoice", "policy"])
        model.markOrderRead(order)
        await model.settle()
        model.handle(.threadsChanged(["parcel"]))
        await model.settleRollups()
        #expect(model.orders.first?.unread == false)
        #expect(model.orders.first?.order.heading == "Out for delivery")
        #expect(!model.ordersExpanded)
        #expect(model.rows.map(\.id) == ["invoice", "policy"])

        model.selectedMailbox = .role("inbox")
        #expect(model.orders.isEmpty)
        #expect(model.rows.map(\.id) == ["invoice", "policy", "parcel"])
        model.selectedMailbox = .lane(lane.id)
        model.selectedMailbox = .role("inbox")
        await model.settleRollups()
        #expect(model.orders.isEmpty)
        #expect(model.rows.count == 3)
    }

    @Test @MainActor func orderReaderAndArchiveActOnExactEmailsAndKeepHistoryAvailable() async throws {
        let ctx = try context()
        let lane = Lane(id: "shop", name: "Shopping", rule: "category:transactional")
        try await ctx.setLanes(Lane.defaults + [lane], sync: false)
        let first = server.deliver(subject: "Confirmation", at: t0, thread: "mixed")
        let second = server.deliver(subject: "Parcel", at: t0.addingTimeInterval(3), thread: "delivery")
        let other = server.deliver(subject: "Unrelated receipt", at: t0.addingTimeInterval(1), thread: "mixed")
        let removed = server.deliver(subject: "Old update", at: t0, thread: "mixed", mailbox: "trash")
        for id in [first, second, removed] { server.setTriage(id, triage([first, second, removed])) }
        server.setTriage(other, ["category": "transactional"])
        await sync(ctx)
        let account = AccountRecord(id: ctx.id, sessionURL: server.sessionURL, username: "test", name: "Test")
        let model = AccountModel(record: account, context: ctx)
        defer { model.stop() }
        model.selectedMailbox = .lane(lane.id)
        await model.settleRollups()
        let order = try #require(model.orders.first)
        #expect(order.unreadEmailIds == [first, second])
        #expect(order.mailboxByEmailId[removed] == "Trash")
        #expect(model.rows.map(\.subject) == ["Unrelated receipt"])
        let linked = try #require(order.order.messages.first { $0.emailId == first })
        model.setOrderMessage(linked, read: true, automatic: true)
        await model.settle()
        await ctx.waitForSync()
        model.handle(.threadsChanged(["mixed"]))
        await model.settleRollups()
        #expect(model.orders.first?.unreadEmailIds == [second])
        #expect(model.toast == nil)
        #expect(model.selection == nil)
        #expect(model.rows.first?.unreadCount == 1)
        model.nameOrder(order, name: "Personal nickname")
        await model.settle()
        await model.settleRollups()
        #expect(model.orders.first?.matches("nickname") == true)
        #expect(model.orders.first?.rowDescription == "Personal nickname")
        model.archiveOrder(order)
        await model.settle()
        await ctx.waitForSync()
        model.handle(.threadsChanged(["mixed", "delivery"]))
        await model.settleRollups()
        let archived = try #require(model.orders.first)
        #expect(!archived.active && archived.mailboxByEmailId[second] == "Archive")
        #expect(model.rows.map(\.subject) == ["Unrelated receipt"])
        #expect(archived.mailboxByEmailId[removed] == "Trash")
        let undo: UndoRecord = try #require(model.toast)
        model.undo(undo)
        await model.settle()
        model.handle(.threadsChanged(["mixed", "delivery"]))
        await model.settleRollups()
        #expect(model.orders.first?.inboxEmailIds == [first, second])
        #expect(model.rows.map(\.subject) == ["Unrelated receipt"])
    }

    @Test @MainActor func restoreOrderRechecksArchivedMembersAndPreservesOtherLabelsAndUndo() async throws {
        let ctx = try context()
        func archived(_ subject: String) -> String {
            server.deliver(subject: subject, at: t0, thread: "mixed", mailbox: "mb-archive")
        }
        let first = archived("Order"), second = server.deliver(subject: "Parcel", at: t0, mailbox: "mb-archive")
        let trash = archived("Discarded"), junk = archived("Spam"), draft = archived("Editing")
        let other = archived("Reclassified"), unrelated = archived("Receipt")
        let labeled = server.deliver(subject: "Label only", at: t0, thread: "mixed", mailbox: "label")
        let ids = [first, second, trash, junk, draft, other, labeled]
        server.setMailboxes(first, ["mb-archive", "label"])
        for id in ids { server.setTriage(id, triage(ids)) }
        await sync(ctx)
        let saved = try #require(try ctx.orderRollups().first)
        #expect(saved.canRestore)

        let later = archived("Later")
        server.setTriage(later, triage(ids + [later], version: 2))
        server.setMailboxes(labeled, ["mb-archive", "label"])
        server.setMailboxes(trash, ["mb-archive", "trash"])
        server.setMailboxes(junk, ["mb-archive", "junk"])
        server.setKeyword(draft, "$draft", true)
        server.setTriage(other, triage([other], key: "other"))
        await sync(ctx)
        let account = AccountRecord(id: ctx.id, sessionURL: server.sessionURL, username: "test", name: "Test")
        let model = AccountModel(record: account, context: ctx)
        defer { model.stop() }
        model.restoreOrder(saved)
        await model.settle()
        await ctx.waitForSync()
        let restored = try #require(try ctx.orderRollups().first { $0.id == saved.id })
        #expect(restored.inboxEmailIds == [first, second])
        #expect(!restored.canRestore)
        #expect(server.with { $0.emails[first]?.mailboxIds } == ["mb-inbox", "label"])
        for id in [other, unrelated, draft, later] {
            #expect(server.with { $0.emails[id]?.mailboxIds } == ["mb-archive"])
        }
        #expect(server.with { $0.emails[labeled]?.mailboxIds } == ["mb-archive", "label"])
        #expect(server.with { $0.emails[trash]?.mailboxIds } == ["mb-archive", "trash"])
        #expect(server.with { $0.emails[junk]?.mailboxIds } == ["mb-archive", "junk"])
        let undo = try #require(model.toast)
        model.undo(undo)
        await model.settle()
        await ctx.waitForSync()
        #expect(server.with { $0.emails[first]?.mailboxIds } == ["mb-archive", "label"])
        #expect(server.with { $0.emails[second]?.mailboxIds } == ["mb-archive"])
    }

    @Test func restoreExcludesProvisionalDoneInTheSameThread() async throws {
        let ctx = try context()
        let pending = server.deliver(subject: "Awaiting send", at: t0, thread: "mixed")
        server.setTriage(pending, triage([pending]))
        await sync(ctx)
        try await ctx.previewDone(draftId: "reply", thread: "mixed", inbox: [pending])
        let provisional = try #require(try ctx.orderRollups().first)
        #expect(!provisional.active && !provisional.canRestore)
        let archived = server.deliver(subject: "Archived", at: t0, thread: "mixed", mailbox: "mb-archive")
        server.setTriage(archived, triage([pending, archived], version: 2))
        await sync(ctx)
        let order = try #require(try ctx.orderRollups().first)
        #expect(order.canRestore)
        try await ctx.restoreOrder(order)
        await ctx.waitForSync()
        #expect(try ctx.orderRollups().first?.inboxEmailIds == [archived])
        _ = try await ctx.finishDone(draftId: "reply", thread: "mixed", intent: nil)
        #expect(try ctx.orderRollups().first?.inboxEmailIds == [archived, pending])
    }

    @Test @MainActor func lastOrderLeavesHistoryAndNewMailReopensIt() async throws {
        let ctx = try context()
        let lane = Lane(id: "receipts", name: "Commerce", rule: "category:transactional")
        try await ctx.setLanes(Lane.defaults + [lane], sync: false)
        let confirmation = server.deliver(subject: "Your order", at: t0, thread: "purchase")
        server.setTriage(confirmation, triage([confirmation], status: "confirmed"))
        await sync(ctx)
        let account = AccountRecord(id: ctx.id, sessionURL: server.sessionURL, username: "test", name: "Test")
        let model = AccountModel(record: account, context: ctx)
        defer { model.stop() }
        model.selectedMailbox = .lane(lane.id)
        await model.settleRollups()
        let order = try #require(model.orders.first)
        #expect(model.rows.isEmpty && order.active)
        let version = model.ordersVersion
        model.archiveOrder(order)
        await model.settle()
        await ctx.waitForSync()
        model.handle(.threadsChanged(["purchase"]))
        await model.settleRollups()
        #expect(model.ordersVersion > version)
        #expect(model.rows.isEmpty && model.orders.count == 1)
        #expect(model.orders.first?.active == false)
        // An empty Commerce lane still loads history when opened later.
        model.selectedMailbox = .role("archive")
        model.selectedMailbox = .lane(lane.id)
        await model.settleRollups()
        #expect(model.orders.first?.id == order.id)
        #expect(model.orders.first?.active == false)

        let delivery = server.deliver(subject: "It arrived", at: t0.addingTimeInterval(10), thread: "delivery")
        server.setTriage(delivery, triage([confirmation, delivery], version: 2, status: "delivered"))
        await sync(ctx)
        model.handle(.threadsChanged(["delivery"]))
        await model.settleRollups()
        let reopened = try #require(model.orders.first)
        #expect(reopened.id == order.id && reopened.unread && reopened.active)
        #expect(reopened.order.rowStatus == "Delivered")
        #expect(reopened.inboxEmailIds == [delivery] && model.rows.isEmpty)
    }

    @Test @MainActor func ordinaryCommerceActionsLeaveHiddenOrderMailAlone() async throws {
        let ctx = try context()
        let lane = Lane(id: "shop", name: "Shopping", rule: "category:transactional")
        try await ctx.setLanes(Lane.defaults + [lane], sync: false)
        let receipt = server.deliver(subject: "Receipt", at: t0, thread: "mixed")
        let update = server.deliver(subject: "Tracking", at: t0.addingTimeInterval(4), thread: "mixed")
        server.setTriage(receipt, ["category": "transactional"])
        server.setTriage(update, triage([update]))
        await sync(ctx)
        let account = AccountRecord(id: ctx.id, sessionURL: server.sessionURL, username: "test", name: "Test")
        let model = AccountModel(record: account, context: ctx)
        defer { model.stop() }
        model.selectedMailbox = .lane(lane.id)
        await model.settleRollups()
        #expect(model.rows.map(\.shownId) == [receipt])
        model.selection = "mixed"
        await model.settle()
        await ctx.waitForSync()
        for _ in 0..<100 where model.messages.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.messages.map(\.id) == [receipt])
        #expect(model.shownSourceIds(["mixed"], reading: true)["mixed"] == receipt)
        model.run(.done, on: ["mixed"])
        // The operation captures its scope even if the user immediately switches away.
        model.selectedMailbox = .role("inbox")
        await model.settle()
        await ctx.waitForSync()
        #expect(server.with { $0.emails[receipt]?.mailboxIds } == ["mb-archive"])
        #expect(server.with { $0.emails[update]?.mailboxIds } == ["mb-inbox"])
        #expect(try ctx.orderRollups().first?.unreadEmailIds == [update])
    }

    @Test func sparseOrdersAndConflictingEstimatesStayExplicit() throws {
        var parcel = try #require(try triage(["e"], status: "unknown").decode(TriageDTO.self).order)
        parcel.shipmentOnly = true
        parcel.possibleOrders = ["abc12345", "xyz67890"]
        parcel.eta = "Friday"
        #expect(parcel.shipments[1].hasConflictingDates)
        #expect(parcel.estimate == nil)
        #expect(parcel.heading == "Shipment")
        parcel.shipments = []
        #expect(parcel.heading == "Expected Friday")
        var candidate = parcel
        candidate.shipmentOnly = false
        candidate.orderNumber = "abc12345"
        #expect(parcel.references(candidate, number: "abc12345"))
        candidate.merchant = "Another store"
        #expect(!parcel.references(candidate, number: "abc12345"))
        candidate.merchant = parcel.merchant
        candidate.orderNumber = "other"
        #expect(!parcel.references(candidate, number: "other"))
    }
}
