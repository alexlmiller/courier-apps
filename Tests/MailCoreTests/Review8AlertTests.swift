import Foundation
import Testing
@testable import MailCore
@testable import MailUI

/// Alerts on a device with several accounts, offline, and while registrations race (design.md "Push").
@Suite struct Review8AlertTests {
    let server = FakeJMAPServer()
    let other = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-alerts-\(UUID().uuidString)")
    let record = AccountRecord(id: "acct-a", sessionURL: URL(string: "https://jmap.example.test/session")!, username: "a", name: "A")
    let otherRecord = AccountRecord(id: "acct-b", sessionURL: URL(string: "https://jmap.example.test/session")!, username: "b", name: "B")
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

    // MARK: The payload

    @Test func anAlertSaysWhichLocalAccountItIsFor() throws {
        var p = AlertPayload(accountId: "acct", emailId: "e1", threadId: "t1", kind: .code, code: "551204", enriched: true)
        #expect(AlertPayload(userInfo: p.userInfo)?.localAccountId == nil)
        p.localAccountId = "0b9d3c1e-5f2a-4c47-9a51-3c6e2d8f7a10"
        #expect(AlertPayload(userInfo: p.userInfo) == p)
        // Not a local account id: ignored, so it can't name a Keychain item or a path.
        var info: [AnyHashable: Any] = p.userInfo
        info["localAccountId"] = "../0b9d3c1e-5f2a-4c47-9a51-3c6e2d8f7a10"
        #expect(AlertPayload(userInfo: info)?.localAccountId == nil)
        // Two accounts whose servers use the same ids keep their own alerts and groups.
        #expect(AlertPayload.notificationId(local: "acct-a", emailId: "e1") != AlertPayload.notificationId(local: "acct-b", emailId: "e1"))
        #expect(AlertPayload.threadGroup(local: "acct-a", threadId: "t1") != AlertPayload.threadGroup(local: "acct-b", threadId: "t1"))
    }

    @Test func anAlertFindsItsCodeAsTheReaderDoes() {
        let subject = "Your sign-in code is 551204"
        // Client-side regex guessing is removed: only sure server keyFacts populate alerts.
        #expect(AlertMessage(from: nil, subject: subject, preview: "").code == nil)
        #expect(AlertMessage(from: nil, subject: subject, preview: "", triaged: true).code == nil)
        #expect(AlertMessage(from: nil, subject: subject, preview: "", keyFacts: [KeyFactDTO(kind: "code", value: "123456")]).code == "123456")
        #expect(AlertMessage(from: nil, subject: subject, preview: "", keyFacts: [KeyFactDTO(kind: "code", value: "123456", confidence: "probable")]).code == nil)
        #expect(AlertMessage(from: nil, subject: subject, preview: "", dmarc: "fail").code == nil)
    }

    // MARK: The store

    @Test func theStoreSaysWhichAlertsAreHandled() async throws {
        let unread = server.deliver(subject: "Lunch?", at: t0)
        let read = server.deliver(subject: "Read on the Mac", at: t0.addingTimeInterval(1))
        let archived = server.deliver(subject: "Archived on the Mac", at: t0.addingTimeInterval(2))
        let ctx = try context()
        await sync(ctx)
        server.setKeyword(read, "$seen", true)
        server.setMailboxes(archived, ["mb-archive"])
        await sync(ctx)
        let thread = try #require(try ctx.mail.read { try $0.messages(inThread: "t1") }.first?.id)
        #expect(thread == unread)
        #expect(ctx.hasAlertMessage(emailId: unread, threadId: "t1"))
        #expect(!ctx.hasAlertMessage(emailId: unread, threadId: "t2"))
        #expect(!ctx.hasAlertMessage(emailId: "e-later", threadId: "t9"))
        // Mail the store doesn't have yet keeps its alert: it can come before the sync.
        #expect(ctx.handledAlertMessages([unread, read, archived, "e-later"]) == [read, archived])
        await ctx.stop()
    }

    @Test func anAlertActsOnItsMessageAndWhatCameBefore() async throws {
        let before = server.deliver(subject: "Plan", at: t0, thread: "tp")
        let alerted = server.deliver(subject: "Re: Plan", at: t0.addingTimeInterval(60), thread: "tp")
        let sameMoment = server.deliver(subject: "Re: Plan", at: t0.addingTimeInterval(60), thread: "tp")
        let after = server.deliver(subject: "Re: Plan", at: t0.addingTimeInterval(120), thread: "tp")
        let ctx = try context()
        await sync(ctx)
        // One stamped the same moment may have come after the alert: it's left alone, as is later mail.
        #expect(ctx.alertScope(emailId: alerted, threadId: "tp") == [before, alerted])
        #expect(!ctx.alertScope(emailId: alerted, threadId: "tp").contains(sameMoment))
        #expect(!ctx.alertScope(emailId: alerted, threadId: "tp").contains(after))
        #expect(ctx.alertScope(emailId: "e-later", threadId: "tp").isEmpty)
        // An alert's reply draft is known once saved, so a redelivered response does nothing more.
        #expect(!ctx.knowsDraft("alert-reply"))
        var d = Draft(identityId: nil, to: [], cc: [], subject: "", body: "On my way")
        d.id = "alert-reply"
        try await ctx.saveDraftLocally(d)
        #expect(ctx.knowsDraft("alert-reply"))
        await ctx.stop()
    }

    @Test func theServerAccountIdNeedsNoNetworkOnceStored() async throws {
        let ctx = try context()
        try ctx.mail.write { try $0.setMeta("server.accountId", "acct") }
        server.with { $0.offline = true }
        #expect(try await ctx.serverAccountId() == "acct")
        await ctx.stop()
    }

    // MARK: Which account

    @Test @MainActor func anAlertGoesOnlyToTheAccountItIsSurelyFor() async throws {
        // Both fake servers call their account "acct", as two deployments can, and number their messages alike.
        _ = server.deliver(subject: "A", at: t0)
        let onB = other.deliver(subject: "B", at: t0)
        let a = try context(), b = try context(other, id: "acct-b")
        await sync(a)
        await sync(b)
        for (ctx, device) in [(a, "pd-a"), (b, "pd-b")] {
            let reg = PushRegistration(id: device, deviceToken: "ab", alertLevel: .important)
            try ctx.mail.write { try $0.setMeta("push.device", String(decoding: try JSONEncoder.jmap.encode(reg), as: UTF8.self)) }
        }
        let app = AppState(preset: (record, a))
        let modelB = AccountModel(record: otherRecord, context: b)
        app.models.append(modelB)
        let center = AlertCenter()
        center.app = app
        center.directoryURL = nil

        // Either account could hold e1 in t1: the alert opens and changes nothing, and nothing is fetched for it.
        let unsure = AlertPayload(accountId: "acct", emailId: onB, threadId: "t1", kind: .contact)
        #expect(await center.candidates(for: unsure).count == 2)
        #expect(await center.model(for: unsure) == nil)
        #expect(await center.fetched(unsure) == nil)
        // The push names B's registration.
        var named = unsure
        named.deviceId = "pd-b"
        #expect(await center.model(for: named) === modelB)
        #expect(await center.fetched(named)?.message.subject == "B")
        // The extension named the account.
        var local = unsure
        local.localAccountId = "acct-a"
        #expect(await center.model(for: local)?.id == "acct-a")
        // The extension's directory picks the same way.
        let dir = PushDirectory(accounts: [
            .init(serverAccountId: "acct", sessionURL: server.sessionURL, id: "acct-a", name: "A", deviceId: "pd-a"),
            .init(serverAccountId: "acct", sessionURL: other.sessionURL, id: "acct-b", name: "B", deviceId: "pd-b"),
        ])
        #expect(dir.entries(for: unsure).count == 2)
        #expect(dir.entries(for: named).map(\.id) == ["acct-b"])
        await a.stop()
        await b.stop()
    }

    @Test @MainActor func aTestAlertChangesNoMail() async throws {
        let thread = server.deliver(subject: "Real", at: t0, thread: "test")
        let ctx = try context()
        await sync(ctx)
        try ctx.mail.write { try $0.setMeta("server.accountId", "acct") }
        let app = AppState(preset: (record, ctx))
        let center = AlertCenter()
        center.app = app
        center.directoryURL = nil
        let p = AlertPayload(accountId: "acct", emailId: "test-1", threadId: "test", kind: .code, code: "482913", enriched: true,
                             localAccountId: "acct-a", isTest: true)
        #expect(AlertPayload(userInfo: p.userInfo)?.isTest == true)
        await center.handle(action: AlertAction.done, payload: p)
        #expect(server.with { $0.emails[thread]?.mailboxIds } == ["mb-inbox"])
        await ctx.stop()
    }

    @Test @MainActor func doneWorksOnAnAlertOpenedThreadOutsideTheList() async throws {
        _ = server.deliver(subject: "Listed", at: t0)
        let archived = server.deliver(subject: "Elsewhere", at: t0.addingTimeInterval(1), mailbox: "mb-archive")
        let ctx = try context()
        await sync(ctx)
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        model.showAlertThread("t2")
        #expect(model.selection == "t2")
        model.notDoneSelection()
        for _ in 0..<400 where server.with({ $0.emails[archived]?.mailboxIds }) != ["mb-inbox"] { try await Task.sleep(for: .milliseconds(5)) }
        #expect(server.with { $0.emails[archived]?.mailboxIds } == ["mb-inbox"])
        await ctx.stop()
    }

    @Test func turningOffFindsARegistrationTheAppQuitBeforeSaving() async throws {
        server.with { $0.apnsCapability = true }
        let ctx = try context()
        // The create reached the server, but the app quit before saving it.
        try ctx.mail.write { try $0.setMeta("push.attempt", String(repeating: "cd", count: 32)) }
        let other = PushToken(deviceToken: Data(repeating: 0xcd, count: 32), bundleId: "net.alexmiller.courier", environment: "sandbox", name: "Duo")
        _ = try await JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server).call({
            var b = RequestBuilder()
            _ = b.add("PushDevice/set", ["accountId": "acct", "create": ["d": [
                "deviceToken": .string(other.deviceToken), "bundleId": "net.alexmiller.courier", "environment": "sandbox",
                "name": "Duo", "alertLevel": "important"]]])
            return b
        }())
        #expect(server.with { $0.pushDevices.count } == 1)
        // Off before APNs gives this launch a token.
        try await ctx.registerPush(nil, level: .off)
        #expect(server.with { $0.pushDevices.isEmpty })
        await ctx.stop()
    }

    // MARK: Registration order

    @Test @MainActor func aLaterOffWinsOverARegistrationInFlight() async throws {
        server.with { $0.apnsCapability = true; $0.slow["PushDevice/set"] = .milliseconds(300) }
        let ctx = try context()
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        let center = AlertCenter()
        center.app = app
        center.directoryURL = nil
        center.token = token
        center.levels[model.id] = .all
        let first = Task { await center.register(model) }
        for _ in 0..<400 where !server.with({ $0.requests.contains(["PushDevice/set"]) }) { try await Task.sleep(for: .milliseconds(5)) }
        center.levels[model.id] = .off
        await center.register(model)
        await first.value
        #expect(server.with { $0.pushDevices.isEmpty })
        #expect(try ctx.pushRegistration() == nil)
        await ctx.stop()
    }

    @Test @MainActor func removalWaitsForARegistrationInFlight() async throws {
        // The create reaches the server after the client could give up on it, and is committed all the same.
        server.with { $0.apnsCapability = true; $0.commitLate["PushDevice/set"] = .milliseconds(300) }
        let ctx = try context()
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        let center = AlertCenter()
        center.app = app
        center.directoryURL = nil
        center.token = token
        center.levels[model.id] = .important
        let first = Task { await center.register(model) }
        for _ in 0..<400 where !server.with({ $0.requests.contains(["PushDevice/set"]) }) { try await Task.sleep(for: .milliseconds(5)) }
        await center.removing(model)
        // Once the create has landed, no device is left.
        try await Task.sleep(for: .milliseconds(400))
        await first.value
        // A late registration for the removed account does nothing.
        await center.register(model)
        #expect(server.with { $0.pushDevices.isEmpty })
        await ctx.stop()
    }

    @Test @MainActor func anOfflineOffSaysSoAndIsTriedAgain() async throws {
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
        server.with { $0.offline = true }
        center.levels[model.id] = .off
        await center.register(model)
        #expect(center.problems[model.id] != nil)
        server.with { $0.offline = false }
        center.retryUnsettled()
        for _ in 0..<400 where server.with({ !$0.pushDevices.isEmpty }) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(server.with { $0.pushDevices.isEmpty })
        for _ in 0..<100 where center.problems[model.id] != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(center.problems[model.id] == nil)
        await ctx.stop()
    }
}
