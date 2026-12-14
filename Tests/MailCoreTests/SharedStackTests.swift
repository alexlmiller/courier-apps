import Foundation
import Testing
@testable import MailCore
@testable import MailUI
#if os(macOS)
@testable import CourierMac
#endif

@MainActor @Suite struct SharedStackTests {
    private func share(_ login: AccountRecord, id: String, name: String) -> AccountRecord {
        AccountRecord(sessionURL: login.sessionURL, username: login.username, name: name,
                      loginId: login.id, serverAccountId: id, primaryAccountId: login.serverAccountId)
    }

    @Test func personalLayoutSurvivesSyncButNeverTransfersToAnotherLogin() throws {
        let suite = "shared-stacks-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = SharedStackPreferences(defaults: defaults)
        let url = FakeJMAPServer().sessionURL
        let login = AccountRecord(sessionURL: url, username: "parent", name: "Me", serverAccountId: "p1")
        let family = share(login, id: "s1", name: "family@example.test")
        let support = share(login, id: "s2", name: "Support")
        let other = AccountRecord(sessionURL: url, username: "parent", name: "Me", serverAccountId: "p2")
        let otherFamily = share(other, id: "s1", name: family.name)
        prefs.reconcile(login: login, shares: [family, otherFamily, support])
        #expect(prefs[login.id].map(\.shareID) == [family.id, support.id])
        #expect(prefs[login.id].first?.name == "Family")
        #expect(prefs[other.id].isEmpty)

        prefs[login.id][0].name = "Kids"
        prefs[login.id][0].visible = false
        prefs[login.id].removeLast()
        prefs[login.id].insert(SharedStackPin(shareID: support.id, laneID: "returns", name: "Returns"), at: 0)
        let restored = SharedStackPreferences(defaults: defaults)
        restored.reconcile(login: login, shares: [family, support])
        #expect(restored[login.id] == prefs[login.id])
        restored.forget(support.id)
        #expect(restored[login.id].map(\.name) == ["Kids"])
        restored[login.id] = []
        restored.reconcile(login: login, shares: [family])
        #expect(restored[login.id].isEmpty)
        let school = share(login, id: "school", name: "school-office@example.test")
        restored.reconcile(login: login, shares: [school, family])
        #expect(restored[login.id].map(\.name) == ["School Office"])
        let reloaded = SharedStackPreferences(defaults: defaults)
        reloaded.reconcile(login: login, shares: [school, family])
        #expect(reloaded[login.id] == restored[login.id])
        reloaded.reconcile(login: login, shares: [family])
        #expect(reloaded[login.id].isEmpty)
    }

    @Test func migrationKeepsRemovedFamilyAndAddsOtherInboxesOnce() throws {
        let suite = "shared-stacks-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = SharedStackPreferences(defaults: defaults)
        let login = AccountRecord(sessionURL: FakeJMAPServer().sessionURL, username: "parent", name: "Me", serverAccountId: "p")
        let family = share(login, id: "family", name: "family@example.test")
        let other = share(login, id: "club", name: "Club")
        prefs[login.id] = []
        prefs.reconcile(login: login, shares: [family, other])
        prefs.reconcile(login: login, shares: [other, family])
        #expect(prefs[login.id].map(\.shareID) == [other.id])
    }

    @Test func fromAddressKeepsSharedDraftsDistinctWhenSendingIsOff() async throws {
        let server = FakeJMAPServer()
        let login = AccountRecord(sessionURL: server.sessionURL, username: "me", name: "Me", serverAccountId: "me")
        let family = share(login, id: "family", name: "family@example.test")
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = JMAPClient(sessionURL: server.sessionURL, token: "test", transport: server)
        let shareClient = JMAPClient(login: client, sharedAccountId: "family", transport: server)
        let context = try AccountContext(id: family.id, directory: dir, client: shareClient)
        let model = AccountModel(record: family, context: context)
        for chips in [true, false] {
            let draft = ComposerSession(model: model, draft: Draft(), chips: chips, foldQuote: true)
            #expect(draft.fromAddress == "family@example.test")
            #expect(draft.identity == nil)
            let unavailable = ComposerSession(model: model, draft: Draft(identityId: "removed"), chips: chips, foldQuote: true)
            #expect(unavailable.fromAddress == nil)
        }
        try await context.close()
    }

    @Test func pinOpensOnlyItsCurrentSharedInboxOrSplit() async throws {
        let suite = "shared-stacks-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = FakeJMAPServer()
        func context(_ record: AccountRecord) throws -> AccountContext {
            let url = URL.temporaryDirectory.appending(path: suite).appending(path: record.id)
            let source = record.isShared ? FakeJMAPServer() : server
            if record.isShared {
                source.deliver(subject: "Class trip", from: "office@school.test", at: Date(), thread: "school-post")
                source.deliver(subject: "Practice", from: "coach@sports.test", at: Date(), thread: "practice-post")
            }
            let client = JMAPClient(sessionURL: server.sessionURL, token: "test", transport: source)
            return try AccountContext(id: record.id, directory: url, client: client)
        }
        let login = AccountRecord(sessionURL: server.sessionURL, username: "me", name: "Me", serverAccountId: "p")
        let family = share(login, id: "family", name: "Household")
        let app = AppState(preset: (login, try context(login)))
        app.stackPreferences = SharedStackPreferences(defaults: defaults)
        let personal = try #require(app.current)
        let shared = AccountModel(record: family, context: try context(family))
        try await shared.context.setLanes([], sync: false)
        await shared.context.requestSync()
        await shared.context.waitForSync()
        app.models.append(shared)
        defer { personal.stop(); shared.stop() }
        let inbox = SharedStackPin(shareID: family.id, name: "Family")
        let split = SharedStackPin(shareID: family.id, laneID: "school", name: "School")
        app.stackPreferences[login.id] = [inbox, split]
        #expect(app.sharedStacks(for: shared) == app.sharedStacks(for: personal))
        #expect(app.inboxOwner(for: shared) === personal)
        #expect(app.loginModels.map(\.id) == [personal.id])
        #expect(!Commands.all(app, personal).contains { $0.id == "account.\(shared.id)" })
        #expect(app.sharedStacks(for: personal).map(\.name) == ["Family"])
        #expect(!app.openSharedStack(split.id, from: personal))
        let command = try #require(Commands.all(app, personal).first { $0.id == "stack.\(inbox.id)" })
        app.composer = OpenDraft(accountId: login.id, draft: Draft())
        command.run()
        #expect(app.current === personal)
        app.composer = nil
        shared.selectedMailbox = .role("sent")
        command.run()
        #expect(app.current === shared)
        #expect(shared.selectedMailbox == .role("inbox"))
        #expect(Set(shared.rows.map(\.id)) == ["school-post", "practice-post"])
        #expect(personal.rows.isEmpty)
        #expect(Commands.inbox(shared) == .role("inbox"))
        #expect(app.takeStackNavigation(for: shared))
        #expect(!app.takeStackNavigation(for: shared))

        try await shared.context.setLanes([Lane(id: "school", name: "School", rule: "from:@school.test")], sync: false)
        shared.handle(.lanesChanged)
        for _ in 0..<200 where shared.lanes.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let tabs = app.inboxTabs(for: shared)
        #expect(tabs.map(\.id) == app.inboxTabs(for: personal).map(\.id))
        #expect(tabs.filter { app.isSelected($0, for: shared, mailbox: .role("inbox")) }.map(\.name) == ["Family"])
        #expect(tabs.filter { app.isSelected($0, for: shared, mailbox: .lane("school")) }.map(\.name) == ["School"])
        let custom = try #require(tabs.last)
        #expect(app.routeInboxTab(custom, from: shared) == .lane("school"))
        let first = try #require(tabs.first)
        app.composer = OpenDraft(accountId: shared.id, draft: Draft())
        #expect(app.routeInboxTab(first, from: shared) == nil)
        #expect(app.current === shared)
        app.composer = nil
        #expect(app.routeInboxTab(first, from: shared) == nil)
        #expect(personal.selectedMailbox == first.mailbox)
        #expect(app.takeStackNavigation(for: personal))
        #expect(app.current === personal)
        #expect(app.sharedStacks(for: personal).map(\.name) == ["Family", "School"])
        #if os(macOS)
        let window = MacWindow(app: app, model: personal)
        let index = try #require(window.tabs.firstIndex(where: { $0.id == "stack.\(split.id)" }))
        let key = "cmd+\(index + 1)"
        try #require(KeyMap.binding(for: key, in: .list)).run(window, key)
        #else
        app.openSharedStack(split.id, from: personal)
        #endif
        #expect(app.current === shared)
        #expect(shared.selectedMailbox == .lane("school"))
        #expect(shared.rows.map(\.id) == ["school-post"])
        #expect(personal.selectedMailbox != .lane("school"))
        #if os(macOS)
        try checkSharedShortcuts(app, personal: personal, shared: shared)
        #endif
        app.returnToLogin(from: shared)
        app.stackPreferences[login.id][0].visible = false
        command.run()
        #expect(app.current === personal)
        app.stackPreferences[login.id][0].visible = true
        shared.record.loginId = "another-login"
        command.run()
        #expect(app.current === personal)
        #expect(app.sharedStacks(for: personal).isEmpty)
        shared.record = family
        app.models.removeAll { $0 === shared }
        command.run()
        #expect(app.current === personal)
    }

    #if os(macOS)
    private func checkSharedShortcuts(_ app: AppState, personal: AccountModel, shared: AccountModel) throws {
        let window = MacWindow(app: app, model: shared)
        func press(_ key: String) throws {
            let binding = try #require(KeyMap.binding(for: key, in: .list))
            binding.run(window, key)
        }
        #expect(window.calendar.model === personal)
        #expect(window.selectedTab?.name == "School")
        try press("shift+tab")
        #expect(window.selectedTab?.name == "Family")
        #expect(shared.selectedMailbox == .role("inbox"))
        try press("ctrl+tab")
        #expect(app.current === shared)
        try press("tab")
        #expect(window.selectedTab?.name == "School")
        try press("tab")
        #expect(app.current === personal)
        #expect(personal.selectedMailbox == window.tabs.first?.mailbox)
        let loginWindow = MacWindow(app: app, model: personal)
        let back = try #require(KeyMap.binding(for: "shift+tab", in: .list))
        back.run(loginWindow, "shift+tab")
        #expect(app.current === shared)
        #expect(window.selectedTab?.name == "School")

        try press("g i")
        #expect(window.selectedTab?.name == "Family")
        let pins = app.stackPreferences[personal.id]
        defer { app.stackPreferences[personal.id] = pins }
        app.stackPreferences[personal.id][0].visible = false
        #expect(window.selectedTab == nil)
        window.goInbox(focus: false)
        #expect(app.current === shared)
        #expect(window.selectedTab?.name == "School")
        app.stackPreferences[personal.id][1].visible = false
        window.goInbox(focus: false)
        #expect(app.current === personal)
        #expect(personal.selectedMailbox == loginWindow.tabs.first?.mailbox)
    }
    #endif
}
