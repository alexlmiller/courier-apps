import Foundation
import Synchronization
import Testing
@testable import MailCore

@Suite struct SharedPushTests {
    @Test func aSessionRefreshDuringConnectionDoesNotDisablePush() async throws {
        let server = SharedLoginTests.Server()
        let login = JMAPClient(sessionURL: server.url, token: "synthetic", transport: server)
        _ = try await login.accountId()
        await login.invalidateSession(republish: false)
        let session = URLSessionTransport.ephemeral()
        defer { session.invalidateAndCancel() }
        let socket = try await login.webSocketTask(session: session)
        #expect(socket?.task.originalRequest?.url?.scheme == "wss")
    }

    /// The in-memory mail server serves "acct". Give it a separate login and a second share.
    private final class Login: HTTPTransport, Sendable {
        let mailbox = FakeJMAPServer()
        let revoked = Mutex(false)

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let (data, response) = try await mailbox.send(request)
            var session = try JSONDecoder.jmap.decode(JMAPSession.self, from: data)
            session.accounts["me"] = session.accounts["acct"]
            session.primaryAccounts = [Capability.mail: "me"]
            let share = JMAPSession.Account(name: "Family", isPersonal: false, isReadOnly: true,
                                            accountCapabilities: [Capability.mail: [:]])
            session.accounts["acct"] = revoked.withLock { $0 } ? nil : share
            session.accounts["other"] = share
            return (try JSONEncoder.jmap.encode(session), response)
        }
    }

    @Test func changesStayWithTheLoginAndAccountThatReceivedThem() async throws {
        let server = Login()
        let login = JMAPClient(sessionURL: server.mailbox.sessionURL, token: "synthetic", transport: server)
        let otherLogin = JMAPClient(sessionURL: server.mailbox.sessionURL, token: "other", transport: server)
        try await login.fetchSession()
        try await otherLogin.fetchSession()
        let family = JMAPClient(login: login, sharedAccountId: "acct", transport: server.mailbox)
        let other = JMAPClient(login: login, sharedAccountId: "other", transport: server.mailbox)
        let unrelated = JMAPClient(login: otherLogin, sharedAccountId: "acct", transport: server.mailbox)
        let calls = Mutex<[String]>([])
        family.listenForChanges { calls.withLock { $0.append("family") } }
        other.listenForChanges { calls.withLock { $0.append("other") } }
        unrelated.listenForChanges { Issue.record("A different login received this push") }
        let push = PushConnection(client: login, onSetting: { calls.withLock { $0.append("settings") } }) { calendar in
            calls.withLock { $0.append(calendar ? "calendar" : "mail") }
        }
        await push.receive(["@type": "StateChange", "changed": [
            "me": ["Email": "1"], "acct": ["Mailbox": "2", "Email": "2", "Setting": "3", "Calendar": "4"],
            "unknown": ["Email": "1"]
        ]], accountId: "me")
        #expect(calls.withLock { $0.sorted() } == ["family", "mail"])
        calls.withLock { $0.removeAll() }
        await push.receive(["@type": "StateChange", "changed": ["me": ["Setting": "3"], "other": ["Thread": "2"]]], accountId: "me")
        #expect(calls.withLock { $0.sorted() } == ["other", "settings"])
        calls.withLock { $0.removeAll() }
        await push.catchUp()
        #expect(calls.withLock { $0.sorted() } == ["calendar", "family", "other"])
        calls.withLock { $0.removeAll() }
        await push.receive(["@type": "StateChange", "changed": ["me": ["Email": "4"]]], accountId: "me", firstChange: true)
        #expect(calls.withLock { $0.sorted() } == ["family", "mail", "other"])
        calls.withLock { $0.removeAll() }
        await push.receive(["@type": "StateChange", "changed": ["me": ["Email": "5"]]], accountId: "me")
        #expect(calls.withLock { $0 } == ["mail"])
        calls.withLock { $0.removeAll() }
        server.revoked.withLock { $0 = true }
        try await login.fetchSession()
        await push.receive(["@type": "StateChange", "changed": ["acct": ["Email": "3"]]], accountId: "me")
        await push.stop()
        await push.catchUp()
        #expect(calls.withLock { $0.isEmpty })
    }

    @Test func pushSyncsAStartedShareAndReconnectCatchesUp() async throws {
        let server = Login()
        let login = JMAPClient(sessionURL: server.mailbox.sessionURL, token: "synthetic", transport: server)
        let family = JMAPClient(login: login, sharedAccountId: "acct", transport: server.mailbox)
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let context = try AccountContext(id: "family", directory: dir, client: family)
        let push = PushConnection(client: login) { _ in }
        let frame: JSONValue = ["@type": "StateChange", "changed": ["acct": ["Email": "1"]]]
        await context.start()
        await context.waitForSync()
        #expect(await context.status == .idle)
        #expect(await context.push == nil)
        server.mailbox.deliver(subject: "Arrived", at: .now, thread: "new")
        await push.receive(frame, accountId: "me")
        await context.waitForSync()
        #expect(try context.mail.read { try $0.thread("new")?.subject } == "Arrived")

        await context.suspend()
        server.mailbox.deliver(subject: "Later", at: .now, thread: "later")
        await push.receive(frame, accountId: "me")
        await context.waitForSync()
        #expect(try context.mail.read { try $0.thread("later") } == nil)
        await context.resume()
        await context.waitForSync()
        #expect(try context.mail.read { try $0.thread("later")?.subject } == "Later")

        server.mailbox.deliver(subject: "Offline", at: .now, thread: "missed")
        await push.catchUp()
        await context.waitForSync()
        #expect(try context.mail.read { try $0.thread("missed")?.subject } == "Offline")
        await context.stop()
        server.mailbox.deliver(subject: "Stopped", at: .now, thread: "stopped")
        await push.receive(frame, accountId: "me")
        await context.waitForSync()
        #expect(try context.mail.read { try $0.thread("stopped") } == nil)
        try await context.close()
        await push.stop()
    }
}
