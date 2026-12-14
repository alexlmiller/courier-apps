import Foundation
import Security
import Testing
@testable import MailCore

/// This device's `PushDevice` at each account's server (cf-mail-server `docs/extensions/apns.md`), and the text of
/// the alerts it gets (design.md "Push").
@Suite struct PushDeviceTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-push-\(UUID().uuidString)")

    func context(apns: Bool = true) throws -> AccountContext {
        server.with { $0.apnsCapability = apns ? true : nil }
        return try AccountContext(id: "test", directory: dir,
                                  client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    func token(_ byte: UInt8 = 0xab, name: String = "Alex's Duo") -> PushToken {
        PushToken(deviceToken: Data(repeating: byte, count: 32), bundleId: "net.alexmiller.courier", environment: "sandbox", name: name)
    }

    var devices: [[String: JSONValue]] { server.with { Array($0.pushDevices.values) } }

    #if os(macOS)
    @Test func cleanupAttemptsBothStoresAndReportsEitherFailure() throws {
        for failingStore in [true, false] {
            var attempts: [Bool] = []
            #expect(throws: KeychainError.status(errSecInteractionNotAllowed)) {
                try Keychain.deleteCopies(protected: true) { store in
                    attempts.append(store)
                    if store == failingStore { throw KeychainError.status(errSecInteractionNotAllowed) }
                }
            }
            #expect(attempts == [true, false])
        }
        var attempts: [Bool] = []
        try Keychain.deleteCopies(protected: false) { attempts.append($0) }
        #expect(attempts == [false])
    }

    @Test func credentialsUseTheSelectedKeychain() {
        for protected in [true, false] {
            let query = Keychain.query(service: "test", account: "test", protected: protected)
            #expect(query[kSecUseDataProtectionKeychain as String] as? Bool == protected)
        }
    }
    #endif

    @Test func aServerWithoutApnsSaysSo() async throws {
        let ctx = try context(apns: false)
        await #expect(throws: PushDeviceError.unsupported) { try await ctx.registerPush(token(), level: .important) }
        let a = await ctx.pushAvailability()
        #expect(a?.supported == false && a?.enabled == false)
    }

    @Test func theFirstRegistrationCreatesTheDeviceAtItsLevel() async throws {
        let ctx = try context()
        let a = await ctx.pushAvailability()
        #expect(a?.supported == true && a?.enabled == false)
        let r = try #require(try await ctx.registerPush(token(), level: .codes))
        #expect(r.alertLevel == .codes)
        #expect(r.deviceToken == String(repeating: "ab", count: 32))
        #expect(devices.count == 1)
        #expect(devices[0]["alertLevel"] == "codes")
        #expect(devices[0]["environment"] == "sandbox")
        #expect(devices[0]["bundleId"] == "net.alexmiller.courier")
        #expect(try ctx.pushRegistration() == r)
    }

    @Test func registeringAgainChangesOnlyWhatMoved() async throws {
        let ctx = try context()
        let first = try await ctx.registerPush(token(), level: .important)
        let before = server.with { $0.requests.count }
        let same = try await ctx.registerPush(token(), level: .important)
        #expect(same == first)
        #expect(server.with { $0.requests.dropFirst(before) } == [["PushDevice/get"]])
        let all = try #require(try await ctx.registerPush(token(), level: .all))
        #expect(all.id == first?.id)
        #expect(devices.count == 1)
        #expect(devices[0]["alertLevel"] == "all")
    }

    @Test func offRemovesTheDeviceAndANewTokenReplacesTheOld() async throws {
        let ctx = try context()
        let old = try #require(try await ctx.registerPush(token(0xab), level: .important))
        let new = try #require(try await ctx.registerPush(token(0xcd), level: .important))
        #expect(new.id != old.id)
        #expect(devices.map { $0["deviceToken"] } == [.string(String(repeating: "cd", count: 32))])
        #expect(try await ctx.registerPush(token(0xcd), level: .off) == nil)
        #expect(devices.isEmpty)
        #expect(try ctx.pushRegistration() == nil)
    }

    @Test func aRegistrationLostWithTheCacheIsFoundByItsToken() async throws {
        let ctx = try context()
        server.with { $0.pushDevices["pd-old"] = ["deviceToken": .string(String(repeating: "AB", count: 32)), "bundleId": "net.alexmiller.courier",
                                                 "environment": "sandbox", "name": "Alex's Duo", "alertLevel": "important"] }
        let r = try #require(try await ctx.registerPush(token(), level: .codes))
        #expect(r.id == "pd-old")
        #expect(devices.count == 1)
        #expect(devices[0]["alertLevel"] == "codes")
    }

    @Test func noTokenYetChangesNothingButOffStillRemoves() async throws {
        let ctx = try context()
        try await ctx.registerPush(token(), level: .important)
        let before = server.with { $0.requests.count }
        #expect(try await ctx.registerPush(nil, level: .all)?.alertLevel == .important)
        #expect(server.with { $0.requests.count } == before)
        #expect(devices.count == 1)
        // Sign-out before APNs answered this launch: the saved registration is still removed.
        #expect(try await ctx.registerPush(nil, level: .off) == nil)
        #expect(devices.isEmpty)
    }

    @Test func aBundleIdTheServerDoesntAllowIsRefusedWithAReason() async throws {
        let ctx = try context()
        server.with { $0.apnsBundleIds = ["net.example.other"] }
        await #expect(throws: PushDeviceError.refused(type: "invalidProperties", description: nil)) {
            try await ctx.registerPush(token(), level: .important)
        }
        #expect(PushDeviceError.refused(type: "invalidProperties", description: nil).message.contains("Mailbox → Notification Apps"))
    }

    // MARK: Alerts

    @Test func aPushPayloadRoundTripsWithTheCodeAndLinkTheExtensionAdds() throws {
        let info: [AnyHashable: Any] = ["aps": ["category": "SIGN_IN_CODE"], "accountId": "acct", "emailId": "e1", "threadId": "t1", "kind": "code"]
        var p = try #require(AlertPayload(userInfo: info))
        #expect(p.kind == .code)
        #expect(p.category == AlertCategory.code)
        p.code = "482913"
        p.link = URL(string: "https://example.test/login?t=1")
        let back = try #require(AlertPayload(userInfo: p.userInfo))
        #expect(back == p)
        #expect(AlertPayload(userInfo: ["accountId": "acct"]) == nil)
        #expect(AlertPayload(userInfo: ["accountId": "a", "emailId": "e", "threadId": "t", "kind": "new"])?.kind == .other)
    }

    @Test func onlyAPlainHttpsLinkIsKept() {
        #expect(SignInLink.clean("https://github.com/login/device?code=1") != nil)
        #expect(SignInLink.clean("http://github.com/login") == nil)
        #expect(SignInLink.clean("https://user:pw@github.com/login") == nil)
        #expect(SignInLink.clean("javascript:alert(1)") == nil)
        #expect(SignInLink.clean("https://x.test/" + String(repeating: "a", count: 1100)) == nil)
    }

    @Test func aCodeAlertLeadsWithTheCodeAndALinkAlertNamesTheSite() {
        let sender = EmailAddress(name: "Acme", email: "no-reply@acme.example")
        let fact = AlertMessage(from: sender, subject: "Your Acme sign-in code", preview: "Use it within 10 minutes.",
                                keyFacts: [KeyFactDTO(kind: "code", value: "AB-1234")])
        let code = AlertText(kind: .code, message: fact)
        #expect(code.title == SignInCode.spaced("AB-1234"))
        #expect(code.subtitle == "Acme · sign-in code")
        #expect(code.code == "AB-1234")
        #expect(code.body == "Your Acme sign-in code")

        // No key fact (or probable confidence): alerts only surface sure server-detected codes.
        let none = AlertText(kind: .code, message: AlertMessage(from: sender, subject: "Verification code", preview: "Your code is 482913."))
        #expect(none.code == nil)
        #expect(none.body == "Verification code\nYour code is 482913.")
        let probable = AlertText(kind: .code, message: AlertMessage(from: sender, subject: "Verification code", preview: "",
                                                                    keyFacts: [KeyFactDTO(kind: "code", value: "482913", confidence: "probable")]))
        #expect(probable.code == nil)

        let link = AlertText(kind: .link, message: AlertMessage(from: sender, subject: "Sign in to Acme", preview: "Tap to continue.",
                                                                keyFacts: [KeyFactDTO(kind: "loginLink", value: "https://acme.example/magic?t=x")]))
        #expect(link.title == "Sign in to Acme")
        #expect(link.subtitle == "acme.example")
        #expect(link.body == "Sign in to Acme")
        #expect(link.link?.host() == "acme.example")
        let reset = AlertText(kind: .link, message: AlertMessage(from: sender, subject: "Reset your password", preview: "",
                                                                 keyFacts: [KeyFactDTO(kind: "loginLink", value: "https://acme.example/reset?t=x", linkKind: "reset")]))
        #expect(reset.title == "Reset your Acme password")
        #expect(reset.subtitle == "acme.example")
        #expect(AlertText(kind: .link, message: AlertMessage(from: sender, subject: "Sign in", preview: "",
                                                              keyFacts: [KeyFactDTO(kind: "loginLink", value: "http://acme.example")])).link == nil)

        let mail = AlertText(kind: .contact, message: AlertMessage(from: EmailAddress(name: "Dana", email: "dana@example.test"),
                                                                    subject: "Lunch?", preview: "  Friday works  "), account: "Work")
        #expect(mail.title == "Dana")
        #expect(mail.subtitle == "Work · Lunch?")
        #expect(mail.body == "Friday works")
    }

    @Test func theAlertMessageAsksForTriageOnlyWhereTheServerHasIt() async throws {
        let ctx = try context()
        let id = server.deliver(subject: "Your sign-in code is 551204", from: "auth@example.test", at: Date())
        let m = try await ctx.client.alertMessage(emailId: id)
        #expect(m.subject == "Your sign-in code is 551204")
        #expect(m.from?.email == "auth@example.test")
        #expect(m.code == nil)
        #expect(server.with { $0.emailGetProperties.last } == ["from", "subject", "preview"])

        server.with { $0.triage = true }
        _ = try await JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server).alertMessage(emailId: id)
        #expect(server.with { $0.emailGetProperties.last } == ["from", "subject", "preview", "triage"])
    }
}
