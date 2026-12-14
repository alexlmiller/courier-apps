import Foundation
import Testing
@testable import MailCore

struct CourierBuildTests {
    @Test func scanAcceptsOnlyInstallationOrigins() {
        let valid = "https://mail-2.example.org"
        #expect(SessionAddress.scannedOrigin(valid) == valid)
        for invalid in [valid + "/admin", valid + "?grant=test", valid + "#fragment", valid + ":444",
                        "https://user@mail.example.org", "http://mail.example.org", "https://a..org", "https://127.0.0.1",
                        "https://.example.org", "https://é.example.org", "https://example.org\n", "https://example.org%2F"] {
            #expect(SessionAddress.scannedOrigin(invalid) == nil)
        }
    }

    @Test func remotePushRequiresAnEnabledBuildAndARecognizedEntitlement() {
        #expect(CourierBuild.environment(mode: "direct", entitlement: "development") == "sandbox")
        #expect(CourierBuild.environment(mode: "relay", entitlement: "production") == "production")
        #expect(CourierBuild.environment(mode: "relay", entitlement: nil) == nil)
        #expect(CourierBuild.environment(mode: "off", entitlement: "production") == nil)
        #expect(CourierBuild.environment(mode: "invalid", entitlement: "development") == nil)
        #expect(CourierBuild.environment(mode: "direct", entitlement: "unknown") == nil)
    }
}
