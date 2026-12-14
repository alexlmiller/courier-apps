import Foundation
import Network
import Synchronization
import Testing
@testable import MailCore

/// Local WebSocket that sends a push after subscription or refuses the token after the handshake.
final class TestWebSocketServer: Sendable {
    final class Tally: Sendable { let n = Mutex(0) }
    let listener: NWListener
    let tally = Tally()
    var accepted: Int { tally.n.withLock { $0 } }

    init(frame: JSONValue? = nil) throws {
        let data = try frame.map { try JSONEncoder.jmap.encode($0) }
        let ws = NWProtocolWebSocket.Options()
        ws.setClientRequestHandler(.global()) { _, _ in .init(status: .accept, subprotocol: "jmap") }
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [tally] c in
            c.stateUpdateHandler = { state in
                guard case .ready = state else { return }
                tally.n.withLock { $0 += 1 }
                if let data {
                    c.receiveMessage { content, _, _, _ in
                        guard let content, let message = try? JSONDecoder.jmap.decode(JSONValue.self, from: content),
                              message["@type"] == "WebSocketPushEnable" else { c.cancel(); return }
                        let text = NWProtocolWebSocket.Metadata(opcode: .text)
                        let context = NWConnection.ContentContext(identifier: "change", metadata: [text])
                        c.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
                        c.receiveMessage { _, _, _, _ in c.cancel() }
                    }
                    return
                }
                let close = NWProtocolWebSocket.Metadata(opcode: .close)
                close.closeCode = .protocolCode(.policyViolation)
                let context = NWConnection.ContentContext(identifier: "close", metadata: [close])
                // Cancelled at once, the connection can reset before the client reads the close frame; then it
                // sees a dropped socket, not a refusal. Leave it open for the client to finish the close.
                c.send(content: nil, contentContext: context, isComplete: true, completion: .contentProcessed { _ in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 1) { c.cancel() }
                })
            }
            c.start(queue: .global())
        }
    }

    func start() async throws -> UInt16 {
        listener.start(queue: .global())
        for _ in 0..<200 {
            if let port = listener.port, port.rawValue != 0 { return port.rawValue }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.cannotConnectToHost)
    }
}

/// The session (with the WebSocket on the server above) and a token endpoint that always issues a new pair.
final class PushSessionServer: HTTPTransport, Sendable {
    let port: UInt16
    let issued = Mutex(1)
    init(port: UInt16) { self.port = port }
    var origin: String { "http://127.0.0.1:\(port)" }

    func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = r.url!
        let body: Any
        if url.path() == "/oauth/token" {
            let n = issued.withLock { $0 += 1; return $0 }
            body = ["access_token": "access-\(n)", "refresh_token": "refresh-\(n)", "expires_in": 3600, "token_type": "bearer"]
        } else {
            body = ["capabilities": ["urn:ietf:params:jmap:core": [:], "urn:ietf:params:jmap:mail": [:],
                                     "urn:ietf:params:jmap:websocket": ["url": "ws://127.0.0.1:\(port)/ws", "supportsPush": true]],
                    "accounts": ["a": ["name": "Me", "isPersonal": true, "isReadOnly": false, "accountCapabilities": [:]],
                                 "family": ["name": "Family", "isPersonal": false, "isReadOnly": true,
                                            "accountCapabilities": [Capability.mail: [:]]]],
                    "primaryAccounts": ["urn:ietf:params:jmap:mail": "a"], "username": "me@example.test",
                    "apiUrl": "\(origin)/jmap", "downloadUrl": "\(origin)/d/{blobId}", "uploadUrl": "\(origin)/u", "state": "1"]
        }
        return (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

/// Holds one numbered `onChange` call until released.
actor ChangeGate {
    var calls = 0
    let holdAt: Int
    var held: CheckedContinuation<Void, Never>?
    init(holdAt: Int) { self.holdAt = holdAt }
    func call() async {
        calls += 1
        if calls == holdAt { await withCheckedContinuation { held = $0 } }
    }
    func release() { held?.resume(); held = nil }
}

@Suite struct PushLifecycleTests {
    func until(_ seconds: Double = 5, _ condition: () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while !(await condition()) {
            guard ContinuousClock.now < end else { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Review round 6: a server that accepts the upgrade and then closes with 1008 drove an endless refresh and
    /// reconnect with no backoff, and a `reconnectNow()` while push reported a revoked grant was lost.
    @Test func aRefusalAfterTheHandshakeRefreshesOnceAndAReconnectDuringTheCallbackIsKept() async throws {
        let ws = try TestWebSocketServer()
        let port = try await ws.start()
        defer { ws.listener.cancel() }
        let http = PushSessionServer(port: port)
        let credential = Credential(accessToken: "access-1", refreshToken: "refresh-1", expiresAt: Date().addingTimeInterval(3600),
                                    clientId: "c", tokenEndpoint: URL(string: "\(http.origin)/oauth/token"))
        let client = JMAPClient(sessionURL: URL(string: "\(http.origin)/.well-known/jmap")!,
                                credentials: Credentials(credential, transport: http), transport: http)
        // Calls: connected, connected again after the refresh, then revoked. The third is held.
        let gate = ChangeGate(holdAt: 3)
        let push = PushConnection(client: client) { _ in await gate.call() }
        await push.start()
        try await until { await gate.calls >= 3 }
        #expect(await push.state == .revoked)
        try await Task.sleep(for: .milliseconds(300))
        #expect(ws.accepted == 2)

        // The network comes back while the revoked callback still runs.
        await push.reconnectNow()
        await gate.release()
        try await until { ws.accepted >= 3 }
        #expect(ws.accepted >= 3)
        // And it parks again instead of looping.
        try await until { await push.state == .revoked }
        try await Task.sleep(for: .milliseconds(300))
        #expect(ws.accepted <= 4)
        await push.stop()
    }

    @Test func oneLoginSocketCatchesUpAndDeliversASharedChange() async throws {
        let ws = try TestWebSocketServer(frame: ["@type": "StateChange", "changed": ["family": ["Email": "2"]]])
        let port = try await ws.start()
        defer { ws.listener.cancel() }
        let http = PushSessionServer(port: port)
        let login = JMAPClient(sessionURL: URL(string: "\(http.origin)/.well-known/jmap")!, token: "synthetic", transport: http)
        let family = JMAPClient(login: login, sharedAccountId: "family", transport: http)
        let personalCalls = Mutex(0), sharedCalls = Mutex(0)
        family.listenForChanges { sharedCalls.withLock { $0 += 1 } }
        let push = PushConnection(client: login) { _ in personalCalls.withLock { $0 += 1 } }
        await push.start()
        try await until { sharedCalls.withLock { $0 >= 2 } }
        await push.stop()
        #expect(ws.accepted == 1)
        #expect(personalCalls.withLock { $0 } == 1)
        #expect(sharedCalls.withLock { $0 } == 2) // Initial catch-up and the Family frame.
    }

    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-lifecycle-\(UUID().uuidString)")
    func context(_ transport: (any HTTPTransport)? = nil) throws -> AccountContext {
        try AccountContext(id: "lifecycle", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "synthetic", transport: transport ?? server))
    }

    /// Review round 6: suspending ran a whole sync. It now sends only queued commands and drafts.
    @Test func suspendingRunsNoDeltaSync() async throws {
        server.deliver(subject: "a", at: Date(timeIntervalSince1970: 1_780_000_000))
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        server.with { $0.requests = [] }
        await ctx.suspend()
        let methods = server.with { $0.requests }.flatMap { $0 }
        #expect(!methods.contains { $0.hasSuffix("/changes") || $0.hasSuffix("/query") }, "\(methods)")
    }

    /// Review round 6: a suspend that reached the account after the resume that followed it stopped push and the
    /// poll the resume had started.
    @Test func aSuspendOlderThanTheLastResumeStopsNothing() async throws {
        let ctx = try context()
        await ctx.resume(step: 2)
        await ctx.suspend(step: 1)
        #expect(await ctx.pollTask != nil)
        #expect(await ctx.push != nil)
        await ctx.stop()
    }

    /// A resume while the suspend waits for a sync run: the suspend stops there, and push and the poll stay up.
    @Test func aResumeDuringASuspendWins() async throws {
        server.deliver(subject: "a", at: Date(timeIntervalSince1970: 1_780_000_000))
        let gate = FollowupGate(server)
        let ctx = try context(gate)
        await ctx.requestSync()
        await ctx.waitForSync()
        await gate.arm("Email/changes")
        await ctx.requestSync()
        try await until { await gate.captured }
        let suspending = Task { await ctx.suspend(step: 1) }
        try await until { await ctx.lifecycleStep == 1 }
        await ctx.resume(step: 2)
        await gate.release()
        await suspending.value
        #expect(await ctx.pollTask != nil)
        #expect(await ctx.push != nil)
        await ctx.stop()
    }
}
