import Foundation
import Testing
@testable import MailCore

@Suite struct QuickActionsSyncTests {
    let server = FakeJMAPServer()

    private func context(_ name: String) throws -> AccountContext {
        server.with { $0.settingsCapability = true }
        return try AccountContext(
            id: name,
            directory: URL.temporaryDirectory.appending(path: "courier-qasync-\(name)-\(UUID().uuidString)"),
            client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server)
        )
    }

    @Test func quickActionsRoundTripAcrossClientsViaServerSetting() async throws {
        let ctxA = try context("a")
        let ctxB = try context("b")

        let actions = [
            QuickAction(id: "qa-exp", name: "Expenses", kind: .forward,
                        to: [EmailAddress(name: nil, email: "expenses@example.test")],
                        identityId: "id-1", text: "Receipt attached", review: false, thenDone: true),
            QuickAction(id: "qa-ack", name: "Got it", kind: .reply,
                        to: [], identityId: nil, text: "Thanks, got it.", review: true, thenDone: false),
        ]

        try await ctxA.setQuickActions(actions, sync: false)
        let pushed = await ctxA.pushQuickActionsToServer(actions)
        #expect(pushed)

        await ctxB.syncQuickActionsFromServer()
        let pulled = try ctxB.mail.read { try $0.quickActions() }
        #expect(pulled == actions)
    }

    @Test func offlineQuickActionEditWinsUntilSyncedAndPropagatesToOtherClient() async throws {
        let ctxA = try context("offline-a")
        let ctxB = try context("offline-b")
        _ = try await ctxA.client.sessionIfNeeded()

        // Client A edits while offline: stays marked pending locally.
        server.with { $0.offline = true }
        let mine = [
            QuickAction(id: "qa-1", name: "Forward to Bookkeeper", kind: .forward,
                        to: [EmailAddress(name: nil, email: "books@example.test")],
                        text: "", review: false, thenDone: true),
        ]
        try await ctxA.setQuickActions(mine)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try ctxA.mail.read { try $0.meta(MetaKey.quickActionsPending) } != nil)

        // Meanwhile another client writes an older list once online.
        server.with { $0.offline = false }
        let older = [
            QuickAction(id: "qa-old", name: "Old", kind: .reply, text: "Old"),
        ]
        await ctxB.pushQuickActionsToServer(older)

        // When Client A syncs, its pending edit wins instead of being overwritten, then Client B receives it.
        await ctxA.syncQuickActionsFromServer()
        #expect(try ctxA.mail.read { try $0.quickActions() } == mine)
        #expect(try ctxA.mail.read { try $0.meta(MetaKey.quickActionsPending) } == nil)

        await ctxB.syncQuickActionsFromServer()
        #expect(try ctxB.mail.read { try $0.quickActions() } == mine)
    }

    @Test func emptyClientDoesNotClobberUnseededServerBeforeDeviceWithLocalActionsSeeds() async throws {
        let emptyPhone = try context("empty-phone")
        let populatedMac = try context("populated-mac")

        let existing = [
            QuickAction(id: "qa-mac", name: "Send to reader", kind: .forward,
                        to: [EmailAddress(name: nil, email: "reader@example.test")],
                        text: "", review: false, thenDone: true),
        ]
        try await populatedMac.setQuickActions(existing, sync: false)

        // Empty phone syncs first: must not create an empty `[]` setting on the server.
        await emptyPhone.syncQuickActionsFromServer()
        let setCallsAfterPhone = server.with { $0.requests.flatMap { $0 }.count(where: { $0 == "Setting/set" }) }
        #expect(setCallsAfterPhone == 0)

        // Mac syncs next: seeds its local quick actions to the server.
        await populatedMac.syncQuickActionsFromServer()
        await emptyPhone.syncQuickActionsFromServer()
        #expect(try emptyPhone.mail.read { try $0.quickActions() } == existing)
    }

    @Test func deletingLastQuickActionSyncsEmptyListToOtherClient() async throws {
        let ctxA = try context("del-a")
        let ctxB = try context("del-b")

        let initial = [
            QuickAction(id: "qa-1", name: "Ack", kind: .reply, text: "Thanks!"),
        ]
        await ctxA.pushQuickActionsToServer(initial)
        await ctxB.syncQuickActionsFromServer()
        #expect(try ctxB.mail.read { try $0.quickActions() } == initial)

        try await ctxA.setQuickActions([], sync: false)
        await ctxA.pushQuickActionsToServer([])
        await ctxB.syncQuickActionsFromServer()
        #expect(try ctxB.mail.read { try $0.quickActions() }.isEmpty)
    }
}
