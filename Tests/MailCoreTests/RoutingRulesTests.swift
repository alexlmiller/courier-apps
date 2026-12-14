import Foundation
import Testing
@testable import MailCore

@Suite struct RoutingRulesTests {
    let server = FakeJMAPServer()

    @Test func routingRulesRoundTripThroughServerSetting() async throws {
        server.with { $0.settingsCapability = true }
        let dir = URL.temporaryDirectory.appending(path: "courier-routing-\(UUID().uuidString)")
        let ctx = try AccountContext(
            id: "r",
            directory: dir,
            client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server)
        )

        #expect(try await ctx.routingRules().isEmpty)

        let rule = RoutingRule(name: "Weekly mail", categories: ["newsletter"],
                               excludeFrom: ["account@example.test"], forwardTo: "reader@example.test")
        #expect(rule.dispose == .keep)
        _ = try await ctx.saveRoutingRules([rule], replacing: [])
        let loaded = try await ctx.routingRules()
        #expect(loaded == [rule])
        #expect(loaded.allSatisfy { $0.protectsLoginAndImportant })

        var updated = loaded
        updated[0].enabled = false
        _ = try await ctx.saveRoutingRules(updated)
        let reloaded = try await ctx.routingRules()
        #expect(reloaded[0].enabled == false)
        await #expect(throws: ServerSettingsError.self) {
            _ = try await ctx.saveRoutingRules([], replacing: loaded)
        }
        #expect(try await ctx.routingRules() == reloaded)
    }

    @Test func patternParsingAndValidation() {
        #expect(RoutingRule.parsePatterns("@Weekly.test, noreply@mail.example.test\n @example.test")
                == ["@weekly.test", "noreply@mail.example.test", "@example.test"])
        #expect(RoutingRule.isValidPattern("@weekly.test"))
        #expect(RoutingRule.isValidPattern("noreply@mail.example.test"))
        #expect(!RoutingRule.isValidPattern("weekly.test"))
        #expect(!RoutingRule.isValidPattern("bad address"))
    }
}
