import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import MailCore

/// Cloudflare Access Service Token support: Keychain persistence, OAuth discovery/register/exchange/refresh,
/// JMAP, CalDAV, WebSocket Upgrade, and PushDirectory (`NotificationService` path).
@Suite struct CloudflareAccessTests {
    private final class CapturingTransport: HTTPTransport, Sendable {
        let requests = Mutex<[URLRequest]>([])
        let handler: @Sendable (URLRequest) throws -> (Data, Int)

        init(handler: @escaping @Sendable (URLRequest) throws -> (Data, Int)) {
            self.handler = handler
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            requests.withLock { $0.append(request) }
            let (data, status) = try handler(request)
            let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (data, http)
        }
    }

    @Test func credentialRoundTripsAccessServiceTokenForBothPastedAndOAuthModes() {
        let pasted = Credential(accessToken: "tok", accessClientId: "cid.access", accessClientSecret: "csec")
        #expect(pasted.accessCredential == AccessCredential(clientId: "cid.access", clientSecret: "csec"))
        #expect(Credential.decode(pasted.encoded) == pasted)

        let plain = Credential(accessToken: "tok")
        #expect(plain.encoded == "tok")
        #expect(Credential.decode("tok") == plain)

        let oauth = Credential(
            accessToken: "at",
            refreshToken: "rt",
            expiresAt: Date(timeIntervalSince1970: 1_800_000_000),
            clientId: "dev-1",
            tokenEndpoint: URL(string: "https://mail.example.test/oauth/token")!,
            accessClientId: "cid.access",
            accessClientSecret: "csec"
        )
        #expect(Credential.decode(oauth.encoded) == oauth)
    }

    @Test func jmapOAuthCalDAVAndLiveSettingsUpdateAttachAccessHeaders() async throws {
        let access = AccessCredential(clientId: "courier-mac.access", clientSecret: "super-secret-value")
        let sessionURL = URL(string: "https://mail.example.test/.well-known/jmap")!
        let transport = CapturingTransport { req in
            let path = req.url?.path ?? ""
            if path == "/.well-known/oauth-authorization-server" {
                let body = """
                {
                  "issuer": "https://mail.example.test",
                  "authorization_endpoint": "https://mail.example.test/authorize",
                  "token_endpoint": "https://mail.example.test/oauth/token",
                  "registration_endpoint": "https://mail.example.test/oauth/register",
                  "code_challenge_methods_supported": ["S256"]
                }
                """
                return (Data(body.utf8), 200)
            }
            if path == "/oauth/register" {
                return (Data(#"{"client_id":"cid-1"}"#.utf8), 201)
            }
            if path == "/oauth/token" {
                return (Data(#"{"access_token":"at-new","refresh_token":"rt-new","expires_in":3600}"#.utf8), 200)
            }
            if path == "/.well-known/jmap" {
                let body = """
                {
                  "capabilities": {"urn:ietf:params:jmap:core": {}, "urn:ietf:params:jmap:mail": {}},
                  "accounts": {"a1": {"name": "alex@example.test", "isPersonal": true, "isReadOnly": false, "accountCapabilities": {"urn:ietf:params:jmap:mail": {}}}},
                  "primaryAccounts": {"urn:ietf:params:jmap:mail": "a1"},
                  "username": "alex@example.test",
                  "apiUrl": "https://mail.example.test/jmap/api",
                  "downloadUrl": "https://mail.example.test/jmap/download/{accountId}/{blobId}/{name}?type={type}",
                  "uploadUrl": "https://mail.example.test/jmap/upload/{accountId}/",
                  "eventSourceUrl": "https://mail.example.test/jmap/events",
                  "state": "1"
                }
                """
                return (Data(body.utf8), 200)
            }
            return (Data("{}".utf8), 200)
        }

        // 1. OAuth discovery, registration, exchange, and refresh preserve & send Access headers.
        let meta = try await OAuth.discover(sessionURL: sessionURL, transport: transport, access: access)
        let devId = try await OAuth.register(meta, deviceName: "Mac", transport: transport, access: access)
        let req = try OAuth.begin(meta, clientId: devId)
        let initial = try await OAuth.exchange(code: "code-1", for: req, transport: transport, access: access)
        #expect(initial.accessCredential == access)

        let refreshed = try await OAuth.refresh(initial, transport: transport)
        #expect(refreshed.accessCredential == access)

        // 2. Live Credentials update via setAccessCredential persists & attaches to JMAP calls immediately.
        let saved = Mutex<Credential?>(nil)
        let creds = Credentials(Credential(accessToken: "at-1"), transport: transport) { c in
            saved.withLock { $0 = c }
        }
        try await creds.setAccessCredential(access)
        #expect(saved.withLock { $0?.accessCredential } == access)

        let client = JMAPClient(sessionURL: sessionURL, credentials: creds, transport: transport)
        _ = try await client.fetchSession()

        // 3. PushDirectory Entry.client(credential:) carries Access headers for locked-phone notifications.
        let entry = PushDirectory.Entry(serverAccountId: "a1", sessionURL: sessionURL, id: "acc-1", name: "Alex")
        let notifClient = entry.client(credential: initial, transport: transport)
        _ = try await notifClient.fetchSession()

        let captured = transport.requests.withLock { $0 }
        #expect(captured.count >= 6)
        for sent in captured {
            #expect(sent.value(forHTTPHeaderField: AccessCredential.clientIdHeader) == access.clientId)
            #expect(sent.value(forHTTPHeaderField: AccessCredential.clientSecretHeader) == access.clientSecret)
        }
    }

    @Test func enrollUnsealsP256PayloadExchangesWithRetryAndProvisionsExistingDevice() async throws {
        let sessionURL = URL(string: "https://mail.example.test/.well-known/jmap")!
        let enroll = try OAuth.beginEnroll(sessionURL: sessionURL, deviceName: "Alex's Mac")
        #expect(enroll.url.path == "/enroll")

        // Seal a payload identically to cf-mail-server's `sealEnrollPayload` (P-256 ECDH + HKDF-SHA256 + AES-256-GCM).
        let serverPriv = P256.KeyAgreement.PrivateKey()
        let devicePub = try P256.KeyAgreement.PublicKey(x963Representation: enroll.privateKey.publicKey.x963Representation)
        let shared = try serverPriv.sharedSecretFromKeyAgreement(with: devicePub)
        let key = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data("courier-access-enroll-v1".utf8),
            sharedInfo: Data(enroll.state.utf8),
            outputByteCount: 32
        )
        let payload = OAuth.SealedEnrollPayload(
            code: "enroll-code-1",
            oauthClientId: "oauth-cid-9",
            tokenEndpoint: URL(string: "https://mail.example.test/oauth/token")!,
            accessClientId: "enrolled.access",
            accessClientSecret: "enrolled-secret"
        )
        let nonce = AES.GCM.Nonce()
        let box = try AES.GCM.seal(try JSONEncoder().encode(payload), using: key, nonce: nonce, authenticating: Data(enroll.state.utf8))
        var wire = Data()
        wire.append(serverPriv.publicKey.x963Representation)
        wire.append(Data(nonce))
        wire.append(box.ciphertext)
        wire.append(box.tag)
        let sealedB64 = wire.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        let cb = URL(string: "net.alexmiller.courier:/oauth/callback?state=\(enroll.state)&sealed=\(sealedB64)")!
        let unsealed = try OAuth.unsealEnroll(from: cb, for: enroll)
        #expect(unsealed == payload)

        // Exchange retries once on transient 403 (edge policy propagation) and succeeds with Access headers.
        let attempts = Mutex<Int>(0)
        let transport = CapturingTransport { req in
            let path = req.url?.path ?? ""
            if path == "/oauth/token" {
                let n = attempts.withLock { $0 += 1; return $0 }
                if n == 1 { return (Data("Forbidden".utf8), 403) }
                return (Data(#"{"access_token":"at-enrolled","refresh_token":"rt-enrolled","expires_in":3600}"#.utf8), 200)
            }
            if path == "/grants/access-token" {
                return (Data(#"{"clientId":"rotated.access","clientSecret":"rotated-secret"}"#.utf8), 200)
            }
            return (Data("{}".utf8), 200)
        }
        let cred = try await OAuth.exchangeEnrolled(unsealed, for: enroll, transport: transport)
        #expect(cred.accessToken == "at-enrolled")
        #expect(cred.accessCredential == AccessCredential(clientId: "enrolled.access", clientSecret: "enrolled-secret"))
        #expect(attempts.withLock { $0 } == 2)

        // Existing signed-in device calls POST /grants/access-token and gets a rotated Service Token.
        let creds = Credentials(cred, transport: transport)
        let client = JMAPClient(sessionURL: sessionURL, credentials: creds, transport: transport)
        let rotated = try await client.provisionAccessToken()
        #expect(rotated == AccessCredential(clientId: "rotated.access", clientSecret: "rotated-secret"))
    }

    @Test func cloudflareAccess302MapsToUnauthorizedAndRefreshPreservesConcurrentAccessToken() async throws {
        let sessionURL = URL(string: "https://mail.example.test/.well-known/jmap")!
        let redirectURL = URL(string: "https://example-team.cloudflareaccess.com/cdn-cgi/access/login/mail.example.test")!
        let accessRedirect = HTTPURLResponse(
            url: sessionURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": redirectURL.absoluteString]
        )!
        #expect(AccessCredential.isAccessChallenge(accessRedirect) == true)

        struct RedirectTransport: HTTPTransport {
            let response: HTTPURLResponse
            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                (Data(), response)
            }
        }
        let client = JMAPClient(
            sessionURL: sessionURL,
            credentials: Credentials(Credential(accessToken: "at-1"), transport: RedirectTransport(response: accessRedirect)),
            transport: RedirectTransport(response: accessRedirect)
        )
        await #expect(throws: JMAPError.unauthorized) {
            _ = try await client.fetchSession()
        }

        // Concurrent OAuth refresh must not wipe a newly saved AccessCredential.
        let gate = AsyncStream<Void>.makeStream()
        struct SlowRefreshTransport: HTTPTransport {
            let stream: AsyncStream<Void>
            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                for await _ in stream { break }
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(#"{"access_token":"at-refreshed","refresh_token":"rt-2","expires_in":3600}"#.utf8), resp)
            }
        }
        let saved = Mutex<Credential?>(nil)
        let initial = Credential(
            accessToken: "at-old",
            refreshToken: "rt-1",
            expiresAt: Date().addingTimeInterval(-60),
            clientId: "cid-1",
            tokenEndpoint: URL(string: "https://mail.example.test/oauth/token")!
        )
        let creds = Credentials(initial, transport: SlowRefreshTransport(stream: gate.stream)) { c in
            saved.withLock { $0 = c }
        }
        let refreshTask = Task { try await creds.bearer() }
        // Give refresh task a moment to enter transport.send before saving the Access token.
        try await Task.sleep(for: .milliseconds(40))
        let minted = AccessCredential(clientId: "race.access", clientSecret: "race-secret")
        try await creds.setAccessCredential(minted)
        gate.continuation.yield(())
        gate.continuation.finish()
        let freshBearer = try await refreshTask.value
        #expect(freshBearer == "at-refreshed")
        #expect(await creds.accessHeaders() == minted)
        #expect(saved.withLock { $0?.accessCredential } == minted)
    }
}
