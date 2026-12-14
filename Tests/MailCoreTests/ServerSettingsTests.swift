import Foundation
import Testing
@testable import MailCore

/// The account's server configuration (design.md "Accounts"): `server.sendAs` and `server.apnsBundleIds`, read and
/// written live as cf-mail-server's `docs/extensions/settings.md` "Server keys" describes.
@Suite struct ServerSettingsTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-settings-\(UUID().uuidString)")

    func context(settings: Bool = true) throws -> AccountContext {
        server.with { $0.settingsCapability = settings }
        return try AccountContext(id: "test", directory: dir,
                                  client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    @Test func aServerWithoutSettingsSaysSo() async throws {
        let ctx = try context(settings: false)
        await #expect(throws: ServerSettingsError.unsupported) { try await ctx.serverSettings() }
        #expect(ServerSettingsError.unsupported.message == "This server doesn't keep its settings in sync.")
    }

    @Test func untilAKeyExistsTheServerDefaultApplies() async throws {
        let ctx = try context()
        let s = try await ctx.serverSettings()
        #expect(s.sendAs == nil)
        #expect(s.bundleIds == nil)
        #expect(server.with { $0.requests.last } == ["Setting/query", "Setting/get", "Setting/query", "Setting/get"])
    }

    @Test func savingSendAsCreatesTheKeyAndItsNewIdentityArrives() async throws {
        let ctx = try context()
        let saved = try await ctx.saveServerSetting(ServerSettings.sendAsKey, ["me@example.test", "pitches@example.test"])
        #expect(saved.sendAs == ["me@example.test", "pitches@example.test"])
        #expect(saved.bundleIds == nil)
        await ctx.waitForSync()
        let emails = try ctx.mail.read { try $0.identities().map(\.email) }
        #expect(Set(emails) == ["me@example.test", "pitches@example.test"])
    }

    @Test func aSecondSaveUpdatesTheSameKeyAndNilGoesBackToTheDefault() async throws {
        let ctx = try context()
        try await ctx.saveServerSetting(ServerSettings.bundleIdsKey, ["net.example.courier"])
        let updated = try await ctx.saveServerSetting(ServerSettings.bundleIdsKey, [])
        #expect(updated.bundleIds == [])
        #expect(server.with { $0.settings.count } == 1)
        let reset = try await ctx.saveServerSetting(ServerSettings.bundleIdsKey, nil)
        #expect(reset.bundleIds == nil)
        #expect(server.with { $0.settings.isEmpty })
    }

    @Test func aKeyAnotherDeviceCreatedFirstIsUpdated() async throws {
        let ctx = try context()
        server.with { $0.settingCreatedElsewhere = .strings(["other@example.test"]) }
        let saved = try await ctx.saveServerSetting(ServerSettings.sendAsKey, ["me@example.test"])
        #expect(saved.sendAs == ["me@example.test"])
        #expect(server.with { $0.settings.count } == 1)
    }

    @Test func anAgentsSignInIsRefused() async throws {
        let ctx = try context()
        server.with { $0.agent = true }
        let refused = ServerSettingsError.refused(type: "forbidden", description: nil)
        await #expect(throws: refused) { try await ctx.saveServerSetting(ServerSettings.sendAsKey, ["me@example.test"]) }
        #expect(refused.message == "This sign-in can't change the server's settings.")
    }

    @Test func aValueTheServerRefusesSaysWhy() async throws {
        let ctx = try context()
        await #expect(throws: ServerSettingsError.refused(type: "invalidProperties", description: "1 to 50 distinct lowercase addresses")) {
            try await ctx.saveServerSetting(ServerSettings.sendAsKey, [])
        }
    }

    @Test func typedEntriesAreCheckedAsTheServerChecksThem() {
        #expect(ServerSettings.address("  Pitches@Example.TEST ") == "pitches@example.test")
        #expect(ServerSettings.address("no-at-sign.example.test") == nil)
        #expect(ServerSettings.address("me@localhost") == nil)
        #expect(ServerSettings.address("a b@example.test") == nil)
        #expect(ServerSettings.bundleId(" net.alexmiller.courier ") == "net.alexmiller.courier")
        #expect(ServerSettings.bundleId("courier") == nil)
        #expect(ServerSettings.bundleId("net..courier") == nil)
    }
}
