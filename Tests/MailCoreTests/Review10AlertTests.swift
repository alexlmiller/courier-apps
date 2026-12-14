import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Round 10: alerts with accounts turned off or removed, a session that changed accounts, a registration the
/// server destroyed, and a restored work store over another account's cache (design.md "Push", "Accounts").
@Suite struct Review10AlertTests {
    let server = FakeJMAPServer()
    let other = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-alerts10-\(UUID().uuidString)")
    let record = AccountRecord(id: "acct-a", sessionURL: URL(string: "https://jmap.example.test/session")!, username: "a", name: "A")
    let otherRecord = AccountRecord(id: "acct-b", sessionURL: URL(string: "https://other.example.test/session")!, username: "b", name: "B")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    func context(_ s: FakeJMAPServer? = nil, id: String = "acct-a") throws -> AccountContext {
        let s = s ?? server
        return try AccountContext(id: id, directory: dir.appending(path: id),
                                  client: JMAPClient(sessionURL: s.sessionURL, token: "t", transport: s))
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    var token: PushToken {
        PushToken(deviceToken: Data(repeating: 0xab, count: 32), bundleId: "net.alexmiller.courier", environment: "sandbox", name: "Duo")
    }

    @Test @MainActor func anAccountWithAlertsOffOrRemovedStillMakesAPushAmbiguous() async throws {
        // Both servers call their account "acct" and number their messages alike.
        let onB = other.deliver(subject: "B", at: t0)
        _ = server.deliver(subject: "A", at: t0)
        let a = try context(), b = try context(other, id: "acct-b")
        await sync(a)
        await sync(b)
        let app = AppState(preset: (record, a))
        let modelA = try #require(app.current)
        app.models.append(AccountModel(record: otherRecord, context: b))
        let center = AlertCenter()
        center.app = app
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        center.directoryURL = dir.appending(path: "push-accounts.json")
        center.levels["acct-a"] = .off
        center.levels["acct-b"] = .all
        await center.writeDirectory()
        let push = AlertPayload(accountId: "acct", emailId: onB, threadId: "t1", kind: .contact)

        // A is off but still listed: the extension sees two accounts and fills in neither.
        var listed = PushDirectory.load(from: center.directoryURL)
        #expect(listed.entries(for: push).map(\.id).sorted() == ["acct-a", "acct-b"])
        #expect(listed.accounts.first { $0.id == "acct-a" }?.alerts == false)
        #expect(listed.accounts.first { $0.id == "acct-b" }?.alerts == true)

        // Removed, A stays listed a while with alerts off, and the app doesn't pick B for its push either.
        // As AppState does: the model leaves the list first, and its alerts are still found as its own.
        app.models.removeAll { $0.id == "acct-a" }
        var forA = push
        forA.localAccountId = "acct-a"
        #expect(await center.owner(of: forA, including: modelA) === modelA)
        #expect(await center.owner(of: forA) == nil)
        await center.removing(modelA)
        listed = PushDirectory.load(from: center.directoryURL)
        let kept = try #require(listed.accounts.first { $0.id == "acct-a" })
        #expect(!kept.alerts)
        #expect((kept.retiredUntil ?? .distantPast) > Date())
        #expect(await center.candidates(for: push).count == 1)
        #expect(await center.model(for: push) == nil)
        // A push the extension stamped with B's id, or one naming B's registration, still goes to B.
        var stamped = push
        stamped.localAccountId = "acct-b"
        #expect(await center.model(for: stamped)?.id == "acct-b")

        // An old directory without the new keys still reads, every account on.
        let old = #"{"accounts":[{"serverAccountId":"acct","sessionURL":"https://jmap.example.test/session","id":"acct-a","name":"A"}]}"#
        let decoded = try JSONDecoder().decode(PushDirectory.self, from: Data(old.utf8))
        #expect(decoded.accounts.first?.alerts == true)
        #expect(decoded.accounts.first?.retiredUntil == nil)
        await a.stop()
        await b.stop()
    }

    @Test func theExtensionsClientStaysOnTheAccountItRegisteredFor() async throws {
        let e = server.deliver(subject: "Your sign-in code is 551204", at: t0)
        let entry = PushDirectory.Entry(serverAccountId: "acct", sessionURL: server.sessionURL, id: "acct-a", name: "A")
        #expect(try await entry.client(token: "t", transport: server).alertMessage(emailId: e).subject == "Your sign-in code is 551204")
        // The session now names another mail account, whose message ids may be the same.
        server.with { $0.primaryAccount = "acct-2" }
        await #expect(throws: (any Error).self) { try await entry.client(token: "t", transport: server).alertMessage(emailId: e) }
    }

    @Test @MainActor func aRegistrationTheServerDestroyedIsMadeAgainOnce() async throws {
        server.with { $0.apnsCapability = true }
        let ctx = try context()
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        let center = AlertCenter()
        center.app = app
        center.directoryURL = nil
        center.token = token
        center.levels[model.id] = .important
        await center.register(model)
        #expect(server.with { $0.pushDevices.count } == 1)

        // A change that leaves it in place does nothing.
        let sets = server.with { $0.requests.filter { $0 == ["PushDevice/set"] }.count }
        await center.devicesChanged(model)
        #expect(server.with { $0.requests.filter { $0 == ["PushDevice/set"] }.count } == sets)

        // The server destroys it (a legacy registration at reconcile): it is made again.
        server.with { $0.pushDevices.removeAll() }
        await center.devicesChanged(model)
        #expect(server.with { $0.pushDevices.count } == 1)
        let remade = try #require(try ctx.pushRegistration()).id
        #expect(server.with { $0.pushDevices[remade] != nil })

        // Destroyed again for the same token: not made again this launch, so a refused token can't loop.
        server.with { $0.pushDevices.removeAll() }
        await center.devicesChanged(model)
        #expect(server.with { $0.pushDevices.isEmpty })
        await ctx.stop()
    }

    @Test func aPushNamingPushDeviceIsTold() throws {
        let v = try JSONDecoder.jmap.decode(JSONValue.self, from: Data(#"{"@type":"StateChange","changed":{"acct":{"PushDevice":"s2"}}}"#.utf8))
        #expect(PushConnection.mentions(v, "PushDevice"))
        #expect(!PushConnection.mentions(v, "Email"))
    }

    @Test func aRestoredWorkStoreForAnotherAccountSetsTheCacheAside() async throws {
        _ = server.deliver(subject: "A's mail", at: t0)
        let accountDir = dir.appending(path: "acct-a")
        var ctx = try context()
        await sync(ctx)
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM email") } == 1)
        try ctx.mail.write { db in
            try db.execute(sql: "INSERT INTO outbox (kind, payload, created_at) VALUES ('setKeywords', '{}', 0)")
        }
        // The backed-up work store says another server account.
        try ctx.work.setServerAccountId("acct-b")
        await ctx.stop()
        try await ctx.close()

        ctx = try context()
        // The old cache, with its mail and unsent triage, is kept aside, and the open one starts empty for B.
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM email") } == 0)
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM outbox") } == 0)
        #expect(try ctx.storedServerAccountId() == "acct-b")
        let cache = try FileManager.default.contentsOfDirectory(atPath: accountDir.appending(path: "cache").path)
        let aside = try #require(cache.first { $0.hasPrefix("aside-acct-") })
        #expect(FileManager.default.fileExists(atPath: accountDir.appending(path: "cache/\(aside)/mail.sqlite").path))
        // The client is bound to B: this server's "acct" session is refused.
        await #expect(throws: (any Error).self) { try await ctx.client.accountId() }
        await ctx.stop()
    }
}
