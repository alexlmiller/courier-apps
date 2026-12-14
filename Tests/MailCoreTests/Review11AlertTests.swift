import Foundation
import Testing
@testable import MailCore
@testable import MailUI

/// Round 11: who an alert belongs to once an account is turned off, removed or gone, registrations a crash left,
/// and sign-ins through another address of the same server (design.md "Push", "Accounts").
@Suite struct Review11AlertTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-alerts11-\(UUID().uuidString)")
    let record = AccountRecord(id: "acct-a", sessionURL: URL(string: "https://jmap.example.test/session")!, username: "a", name: "A")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    func context(id: String = "acct-a") throws -> AccountContext {
        try AccountContext(id: id, directory: dir.appending(path: id), client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    func token(_ byte: UInt8) -> PushToken {
        PushToken(deviceToken: Data(repeating: byte, count: 32), bundleId: "net.alexmiller.courier", environment: "sandbox", name: "Duo")
    }

    @MainActor func center(_ app: AppState) throws -> AlertCenter {
        let center = AlertCenter()
        center.app = app
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        center.directoryURL = dir.appending(path: "push-accounts.json")
        return center
    }

    @Test @MainActor func aRemovalThatDestroysItsRegistrationIsKeptADay() async throws {
        server.with { $0.apnsCapability = true }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        let center = try center(app)
        center.token = token(0xab)
        center.levels[model.id] = .important
        await center.register(model)
        #expect(server.with { $0.pushDevices.count } == 1)
        await center.removing(model)
        #expect(server.with { $0.pushDevices.isEmpty })
        let kept = try #require(PushDirectory.load(from: center.directoryURL).accounts.first { $0.id == model.id })
        let until = try #require(kept.retiredUntil)
        #expect(until < Date().addingTimeInterval(2 * 86_400))
        #expect(until > Date().addingTimeInterval(86_400 - 60))
        await ctx.stop()
    }

    @Test @MainActor func anAccountThatIsGoneWithoutRemovalStaysListedOff() async throws {
        let ctx = try context()
        try ctx.mail.write { try $0.setMeta("server.accountId", "acct") }
        let app = AppState(preset: (record, ctx))
        let center = try center(app)
        center.levels["acct-a"] = .all
        // Listed from an earlier launch: an account the app quit while removing, or one that failed to open now.
        // On another server that uses the same account id; one for this same mail account (added back) is dropped,
        // as its mail is the open account's.
        let gone = PushDirectory.Entry(serverAccountId: "acct", sessionURL: URL(string: "https://other.example.test/jmap/session")!,
                                       id: "0b9d3c1e-5f2a-4c47-9a51-3c6e2d8f7a10", name: "Gone")
        let readded = PushDirectory.Entry(serverAccountId: "acct", sessionURL: server.sessionURL,
                                          id: "6a1f0c2e-1b3d-4e5f-8a9b-0c1d2e3f4a5b", name: "Before")
        try PushDirectory(accounts: [gone, readded]).save(to: center.directoryURL)
        await center.writeDirectory()
        let listed = PushDirectory.load(from: center.directoryURL)
        #expect(!listed.accounts.contains { $0.id == readded.id })
        let kept = try #require(listed.accounts.first { $0.id == gone.id })
        #expect(!kept.alerts)
        #expect((kept.retiredUntil ?? .distantPast) > Date().addingTimeInterval(20 * 86_400))
        // Its registration was never confirmed gone, so it counts however long it has been.
        let push0 = AlertPayload(accountId: "acct", emailId: "e1", threadId: "t1", kind: .contact)
        #expect(Set(listed.entries(for: push0, now: Date().addingTimeInterval(400 * 86_400)).map(\.id)) == ["acct-a", gone.id])
        // A push either could be for picks neither.
        let push = AlertPayload(accountId: "acct", emailId: "e1", threadId: "t1", kind: .contact)
        #expect(await center.model(for: push) == nil)
        await ctx.stop()
    }

    @Test @MainActor func findingAnAlertsAccountNeedsNoNetwork() async throws {
        let ctx = try context()
        try ctx.mail.write { try $0.setMeta("server.accountId", "acct") }
        // Another account added offline, before its first sync: nothing stored to compare.
        let other = try context(id: "acct-b")
        let app = AppState(preset: (record, ctx))
        app.models.append(AccountModel(record: AccountRecord(id: "acct-b", sessionURL: server.sessionURL, username: "b", name: "B"), context: other))
        let center = AlertCenter()
        center.app = app
        center.directoryURL = nil
        // Online, so a network read would succeed and show in the counts.
        let before = server.with { ($0.requests.count, $0.sessionFetches) }
        let push = AlertPayload(accountId: "acct", emailId: "e1", threadId: "t1", kind: .contact)
        #expect(await center.model(for: push)?.id == "acct-a")
        #expect(server.with { ($0.requests.count, $0.sessionFetches) } == before)
        await ctx.stop()
        await other.stop()
    }

    @Test @MainActor func anAccountWithAlertsOffIsNeverFilledIn() async throws {
        let e = server.deliver(subject: "Your sign-in code is 551204", at: t0)
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let app = AppState(preset: (record, ctx))
        let center = AlertCenter()
        center.app = app
        center.directoryURL = nil
        center.levels["acct-a"] = .off
        // A sync tick may still run; the fill-in would be an `Email/get` of its own.
        let gets = { server.with { $0.requests.filter { $0 == ["Email/get"] }.count } }
        let before = gets()
        #expect(await center.enrich(AlertPayload(accountId: "acct", emailId: e, threadId: "t1", kind: .code), badge: nil) == false)
        #expect(gets() == before)
        await ctx.stop()
    }

    @Test func everyTokenACrashLeftIsDestroyedOnOff() async throws {
        server.with { $0.apnsCapability = true }
        let ctx = try context()
        // Two creates the app quit before saving, under two tokens since replaced.
        for byte: UInt8 in [0x01, 0x02] {
            server.with { $0.pushDevices["pd-\(byte)"] = ["id": .string("pd-\(byte)"), "deviceToken": .string(token(byte).deviceToken),
                                                          "alertLevel": "important", "name": "Duo"] }
        }
        try ctx.mail.write { try $0.setMeta("push.attempt", [token(0x01), token(0x02)].map(\.deviceToken).joined(separator: ",")) }
        try await ctx.registerPush(token(0x03), level: .off)
        #expect(server.with { $0.pushDevices.isEmpty })
        await ctx.stop()
    }

    @Test func aWellKnownAddressAndItsSessionAreOneServer() {
        let wellKnown = URL(string: "https://mail.example.test/.well-known/jmap")!
        #expect(AccountRegistry.sameServer(wellKnown, URL(string: "https://mail.example.test/jmap/session")!))
        #expect(AccountRegistry.sameServer(wellKnown, URL(string: "https://MAIL.example.test:443/jmap/session")!))
        #expect(!AccountRegistry.sameServer(wellKnown, URL(string: "https://other.example.test/.well-known/jmap")!))
        #expect(!AccountRegistry.sameServer(wellKnown, URL(string: "https://mail.example.test:8443/.well-known/jmap")!))
    }

    @Test @MainActor func aQuickActionWhoseFromWasRemovedKeepsIt() async throws {
        server.deliver(subject: "Ticket", at: t0)
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let model = AccountModel(record: record, context: ctx)
        let q = QuickAction(name: "Ack", kind: .reply, identityId: "id-removed", text: "Got it.", review: true)
        let d = try #require(await model.draft(for: q, threadId: "t1"))
        #expect(d.identityId == "id-removed")
        await ctx.stop()
    }
}
