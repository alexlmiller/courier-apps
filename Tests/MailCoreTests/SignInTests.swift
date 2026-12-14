import Foundation
import Synchronization
import Testing
@testable import MailCore
@testable import MailUI

/// Device sign-in (design.md "Accounts"): OAuth with PKCE against cf-mail-server's contract, one grant per
/// device, refresh on expiry and after a 401.
@Suite struct SignInTests {
    /// Just enough of cf-mail-server's OAuth and session endpoints.
    final class AuthServer: HTTPTransport, Sendable {
        struct State {
            var access = "access-1"
            var refresh = "refresh-1"
            var issued = 1
            var clients: [String: [String: Any]] = [:]
            var codes: [String: String] = [:] // code -> challenge
            var revoked = false
            var registrationOffOrigin = false
            var tokenRequests: [String] = []
            var grants: [[String: String]] = []
            var issuer: String?
            var pkceListed = true
        }
        let state = Mutex(State())
        let origin = "https://mail.example.test"

        func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = r.url!
            func reply(_ status: Int, _ body: Any) -> (Data, HTTPURLResponse) {
                (try! JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            let form = String(decoding: r.httpBody ?? Data(), as: UTF8.self).split(separator: "&").reduce(into: [String: String]()) { o, kv in
                let p = kv.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
                o[p[0]] = p.count > 1 ? p[1] : ""
            }
            return state.withLock { s in
                switch url.path() {
                case "/.well-known/oauth-authorization-server":
                    var meta: [String: Any] = ["issuer": s.issuer ?? origin, "authorization_endpoint": "\(origin)/authorize", "token_endpoint": "\(origin)/oauth/token",
                                       "registration_endpoint": s.registrationOffOrigin ? "https://evil.example.test/register" : "\(origin)/oauth/register",
                                       "code_challenge_methods_supported": ["S256"]]
                    if !s.pkceListed { meta["code_challenge_methods_supported"] = nil }
                    return reply(200, meta)
                case "/oauth/register":
                    let body = try! JSONSerialization.jsonObject(with: r.httpBody!) as! [String: Any]
                    let id = "client-\(s.clients.count + 1)"
                    s.clients[id] = body
                    return reply(201, ["client_id": id])
                case "/oauth/token":
                    s.tokenRequests.append(form["grant_type"] ?? "")
                    if form["grant_type"] == "authorization_code" {
                        guard let challenge = s.codes[form["code"] ?? ""], OAuth.challenge(form["code_verifier"] ?? "") == challenge,
                              form["redirect_uri"] == OAuth.redirectURI else { return reply(400, ["error": "invalid_grant"]) }
                        s.grants.append(["grantId": "g\(s.grants.count + 1)", "clientId": form["client_id"]!, "kind": "device",
                                         "clientName": "courier", "createdAt": "2026-12-05T10:00:00Z"])
                    } else {
                        guard !s.revoked, form["refresh_token"] == s.refresh else { return reply(400, ["error": "invalid_grant"]) }
                    }
                    s.issued += 1
                    s.access = "access-\(s.issued)"
                    s.refresh = "refresh-\(s.issued)"
                    return reply(200, ["access_token": s.access, "refresh_token": s.refresh, "expires_in": 3600, "token_type": "bearer"])
                case "/grants/":
                    guard r.value(forHTTPHeaderField: "Authorization") == "Bearer \(s.access)" else { return reply(401, [:]) }
                    return reply(200, s.grants)
                default:
                    if url.path().hasPrefix("/grants/"), r.httpMethod == "DELETE" {
                        let id = url.lastPathComponent
                        s.grants.removeAll { $0["grantId"] == id }
                        return (Data(), HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!)
                    }
                    guard r.value(forHTTPHeaderField: "Authorization") == "Bearer \(s.access)" else { return reply(401, ["type": "about:blank"]) }
                    return reply(200, ["capabilities": ["urn:ietf:params:jmap:core": [:], "urn:ietf:params:jmap:mail": [:]],
                                       "accounts": ["a": ["name": "Me", "isPersonal": true, "isReadOnly": false, "accountCapabilities": [:]]],
                                       "primaryAccounts": ["urn:ietf:params:jmap:mail": "a"], "username": "me@example.test",
                                       "apiUrl": "\(origin)/jmap", "downloadUrl": "\(origin)/d/{blobId}", "uploadUrl": "\(origin)/u", "state": "1"])
                }
            }
        }

        /// The consent page: approve and redirect with a code bound to the request's challenge.
        func approve(_ authorize: URL) -> URL {
            let q = URLComponents(url: authorize, resolvingAgainstBaseURL: false)!.queryItems!
            func v(_ n: String) -> String { q.first { $0.name == n }!.value! }
            let code = "code-\(UUID().uuidString)"
            state.withLock { $0.codes[code] = v("code_challenge") }
            return URL(string: "\(v("redirect_uri"))?code=\(code)&state=\(v("state"))")!
        }
    }

    let server = AuthServer()
    let session = URL(string: "https://mail.example.test/.well-known/jmap")!

    func signIn() async throws -> (OAuth.Request, Credential) {
        let m = try await OAuth.discover(sessionURL: session, transport: server)
        let id = try await OAuth.register(m, deviceName: "Test Mac", transport: server)
        let r = try OAuth.begin(m, clientId: id)
        let code = try OAuth.code(from: server.approve(r.url), for: r)
        return (r, try await OAuth.exchange(code: code, for: r, transport: server))
    }

    @Test func signInRegistersThisDeviceAndUsesPKCE() async throws {
        let (r, c) = try await signIn()
        let q = try #require(URLComponents(url: r.url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(q.first { $0.name == "code_challenge_method" }?.value == "S256")
        #expect(q.first { $0.name == "scope" }?.value == "jmap offline_access")
        #expect(r.url.absoluteString.hasPrefix("https://mail.example.test/authorize?"))
        let client = try #require(server.state.withLock { $0.clients["client-1"] })
        #expect(client["client_name"] as? String == "courier on Test Mac")
        #expect(client["token_endpoint_auth_method"] as? String == "none")
        #expect(c.isOAuth && c.accessToken == "access-2" && c.refreshToken == "refresh-2")
        #expect(Credential.decode(c.encoded) == c)
    }

    @Test @MainActor func enrollmentTimeoutOffersNextStepsWithoutTreatingDenialsAsDelays() {
        for status in [302, 403] {
            let message = SignInView.describe(OAuth.Failure.server(status, "access_propagating"))
            #expect(message.contains("Cloudflare Access"))
            #expect(message.contains("sign in again"))
            #expect(!message.contains("access_propagating"))
        }
        let denial = SignInView.describe(OAuth.Failure.server(403, "access_denied"))
        #expect(!denial.contains("sign in again"))
    }

    @Test func rfc7636ExampleChallenge() {
        #expect(OAuth.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func aCallbackForAnotherRequestOrADenialIsRefused() async throws {
        let m = try await OAuth.discover(sessionURL: session, transport: server)
        let r = try OAuth.begin(m, clientId: "c")
        #expect(throws: OAuth.Failure.badCallback) { try OAuth.code(from: URL(string: "\(OAuth.redirectURI)?code=x&state=other")!, for: r) }
        #expect(throws: OAuth.Failure.badCallback) { try OAuth.code(from: URL(string: "https://evil.example.test/?code=x&state=\(r.state)")!, for: r) }
        #expect(throws: OAuth.Failure.denied("no")) {
            try OAuth.code(from: URL(string: "\(OAuth.redirectURI)?error=access_denied&error_description=no&state=\(r.state)")!, for: r)
        }
    }

    @Test func metadataForAnotherIssuerOrWithoutPKCEIsRefused() async throws {
        for issuer in ["https://evil.example.test", "https://mail.example.test/tenant"] {
            server.state.withLock { $0.issuer = issuer }
            await #expect(throws: OAuth.Failure.self) { _ = try await OAuth.discover(sessionURL: session, transport: server) }
        }
        server.state.withLock { $0.issuer = nil; $0.pkceListed = false }
        await #expect(throws: OAuth.Failure.unsupported("no PKCE S256")) { _ = try await OAuth.discover(sessionURL: session, transport: server) }
    }

    @Test func aCallbackOnAnotherPathIsRefused() async throws {
        let m = try await OAuth.discover(sessionURL: session, transport: server)
        let r = try OAuth.begin(m, clientId: "c")
        #expect(throws: OAuth.Failure.badCallback) {
            try OAuth.code(from: URL(string: "\(OAuth.callbackScheme):/other?code=x&state=\(r.state)")!, for: r)
        }
        #expect(throws: OAuth.Failure.badCallback) {
            try OAuth.code(from: URL(string: "\(OAuth.callbackScheme)://host/oauth/callback?code=x&state=\(r.state)")!, for: r)
        }
    }

    @Test func encodingKeepsOnlyASCIIUnreservedCharacters() {
        #expect(OAuth.formBody(["a": "é٣x y"]) == "a=%C3%A9%D9%A3x%20y")
        #expect(JMAPClient.expand("/d/{n}", ["n": "Résumé٣.pdf"]) == "/d/R%C3%A9sum%C3%A9%D9%A3.pdf")
    }

    @Test func aGrantIdThatIsNotOneSegmentIsRefused() async throws {
        let (_, c) = try await signIn()
        let client = JMAPClient(sessionURL: session, credentials: Credentials(c, transport: server), transport: server)
        for id in ["", "..", "a/b", "a%2Fb", "é"] {
            await #expect(throws: JMAPError.self, "\(id)") { try await client.revoke(grantId: id) }
        }
    }

    @Test func aFailedSaveIsReportedButTheNewPairIsStillUsedThisLaunch() async throws {
        struct Full: Error {}
        let (_, c) = try await signIn()
        let creds = Credentials(c, transport: server) { _ in throw Full() }
        await #expect(throws: Full.self) { _ = try await creds.afterUnauthorized(c.accessToken) }
        #expect(await creds.current.accessToken == "access-3")
    }

    @Test func concurrentRefusalsShareOneRefreshAndSeeTheSavedPair() async throws {
        let (_, c) = try await signIn()
        let saved = Mutex<[String]>([])
        let creds = Credentials(c, transport: server) { next in saved.withLock { $0.append(next.accessToken) } }
        async let a = creds.afterUnauthorized(c.accessToken)
        async let b = creds.afterUnauthorized(c.accessToken)
        let (x, y) = try await (a, b)
        #expect(x == "access-3" && y == "access-3")
        #expect(saved.withLock { $0 } == ["access-3"])
        #expect(server.state.withLock { $0.tokenRequests.filter { $0 == "refresh_token" }.count } == 1)
    }

    /// Holds each token request until released; `arrival()` waits for the first to come in.
    actor Gate {
        var arrived = 0
        var open = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        func pass() async {
            arrived += 1
            if !open { await withCheckedContinuation { waiters.append($0) } }
        }
        func arrival() async { while arrived == 0 { await Task.yield() } }
        func release() { open = true; waiters.forEach { $0.resume() }; waiters = [] }
    }

    final class HeldTokens: HTTPTransport, Sendable {
        let inner: AuthServer
        let gate = Gate()
        init(_ inner: AuthServer) { self.inner = inner }
        func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
            if r.url?.path() == "/oauth/token" { await gate.pass() }
            return try await inner.send(r)
        }
    }

    /// Review round 6: a refresh still out when a new sign-in arrived then stored and used the old grant's pair.
    @Test func aRefreshEndingAfterANewSignInIsDropped() async throws {
        let (_, c) = try await signIn()
        let held = HeldTokens(server)
        let saved = Mutex<[String]>([])
        let creds = Credentials(c, transport: held) { next in saved.withLock { $0.append(next.accessToken) } }
        let refresh = Task { try await creds.afterUnauthorized(c.accessToken) }
        await held.gate.arrival()
        try await creds.replace(with: Credential(accessToken: "new-sign-in"))
        await held.gate.release()
        #expect(try await refresh.value == "new-sign-in")
        #expect(await creds.current.accessToken == "new-sign-in")
        #expect(saved.withLock { $0 } == ["new-sign-in"])
    }

    /// Review round 6: a sign-in finishing after its account was removed stored its credential again and
    /// restarted push and the poll.
    @Test func aSignInEndingAfterTheAccountIsRemovedStoresAndStartsNothing() async throws {
        let (_, c) = try await signIn()
        let saved = Mutex<[String]>([])
        let creds = Credentials(c, transport: server) { next in saved.withLock { $0.append(next.accessToken) } }
        let dir = URL.temporaryDirectory.appending(path: "courier-closed-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "x", directory: dir, client: JMAPClient(sessionURL: session, credentials: creds, transport: server))
        try await ctx.close()
        await #expect(throws: CancellationError.self) { try await ctx.signedInAgain(with: Credential(accessToken: "late")) }
        await ctx.start()
        #expect(await ctx.push == nil)
        #expect(await ctx.pollTask == nil)
        await #expect(throws: CancellationError.self) { try await creds.replace(with: Credential(accessToken: "late")) }
        #expect(saved.withLock { $0 }.isEmpty)
    }

    /// Review round 6: signing in again stored the pair from before the account check, whose refresh token the
    /// check's own refresh had ended.
    @Test @MainActor func signingInAgainKeepsThePairTheCheckRefreshed() async throws {
        let (_, fresh) = try await signIn()
        let dir = URL.temporaryDirectory.appending(path: "courier-adopt-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "x", directory: dir, client: JMAPClient(sessionURL: session, credentials: Credentials(Credential(accessToken: "old"), transport: server), transport: server))
        // The access token is refused once, so the check refreshes the new grant.
        server.state.withLock { $0.access = "rotated" }
        let model = AccountModel(record: AccountRecord(id: "x", sessionURL: session, username: "me@example.test", name: "n"), context: ctx)
        try await AppState.adopt(fresh, for: model, transport: server)
        let stored = await ctx.client.credentials.current
        #expect(stored.refreshToken == server.state.withLock { $0.refresh })
        #expect(stored.refreshToken != fresh.refreshToken)
        await ctx.stop()
    }

    /// Records the temporary files its downloads make.
    final class RecordingDownloads: HTTPTransport, Sendable {
        let inner: AuthServer
        let made = Mutex<[URL]>([])
        init(_ inner: AuthServer) { self.inner = inner }
        func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) { try await inner.send(r) }
        func download(_ r: URLRequest) async throws -> (URL, HTTPURLResponse) {
            let (data, http) = try await inner.send(r)
            let url = FileManager.default.temporaryDirectory.appending(path: "courier-dl-test-\(UUID().uuidString)")
            try data.write(to: url)
            made.withLock { $0.append(url) }
            return (url, http)
        }
    }

    /// Review round 6: a download refused with 401 whose refresh then failed left its temporary file behind.
    @Test func aDownloadWhoseRefreshFailsLeavesNoFile() async throws {
        let (_, c) = try await signIn()
        let files = RecordingDownloads(server)
        let client = JMAPClient(sessionURL: session, credentials: Credentials(c, transport: files), transport: files)
        _ = try await client.fetchSession()
        server.state.withLock { $0.revoked = true; $0.access = "gone" }
        await #expect(throws: (any Error).self) { _ = try await client.download(blobId: "b", type: "text/plain", name: "n") }
        let made = files.made.withLock { $0 }
        #expect(made.count == 1)
        #expect(made.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func bothAppsRegisterEnrollmentMailAndCalendar() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for plist in ["Resources/Info.plist", "Resources/Info-iOS.plist"] {
            let d = try #require(NSDictionary(contentsOf: root.appending(path: plist)) as? [String: Any])
            let schemes = (d["CFBundleURLTypes"] as? [[String: Any]])?.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
            #expect(schemes == [OAuth.callbackScheme, "mailto", "webcal", "webcals"], "\(plist)")
            let docs = try #require(d["CFBundleDocumentTypes"] as? [[String: Any]])
            #expect(docs.first?["LSItemContentTypes"] as? [String] == ["com.apple.ical.ics"])
            #expect(docs.first?["LSHandlerRank"] as? String == "Alternate")
            if plist.hasSuffix("-iOS.plist") {
                #expect(d["LSSupportsOpeningDocumentsInPlace"] as? Bool == false)
            }
        }
    }

    @Test func endpointsOffTheSessionsOriginAreRefused() async throws {
        server.state.withLock { $0.registrationOffOrigin = true }
        await #expect(throws: JMAPError.self) { _ = try await OAuth.discover(sessionURL: session, transport: server) }
    }

    @Test func anExpiredTokenRefreshesAndTheNewPairIsSavedFirst() async throws {
        var (_, c) = try await signIn()
        c.expiresAt = Date().addingTimeInterval(10)
        let saved = Mutex<[Credential]>([])
        let creds = Credentials(c, transport: server) { next in saved.withLock { $0.append(next) } }
        let client = JMAPClient(sessionURL: session, credentials: creds, transport: server)
        _ = try await client.fetchSession()
        #expect(saved.withLock { $0.map(\.accessToken) } == ["access-3"])
        #expect(await creds.current.refreshToken == "refresh-3")
    }

    @Test func a401RefreshesOnceAndRetries() async throws {
        let (_, c) = try await signIn()
        let creds = Credentials(c, transport: server)
        let client = JMAPClient(sessionURL: session, credentials: creds, transport: server)
        // The server rotated the access token behind the client's back (as after a server restart).
        server.state.withLock { $0.access = "rotated" }
        _ = try await client.fetchSession()
        #expect(server.state.withLock { $0.tokenRequests } == ["authorization_code", "refresh_token"])
    }

    @Test func aRevokedGrantAsksForSignInAgain() async throws {
        let (_, c) = try await signIn()
        server.state.withLock { $0.revoked = true; $0.access = "gone" }
        let client = JMAPClient(sessionURL: session, credentials: Credentials(c, transport: server), transport: server)
        await #expect(throws: JMAPError.unauthorized) { _ = try await client.fetchSession() }
    }

    /// Review round 5: a signed-out account could only be removed and added again, losing its local mail
    /// and unsent work. Signing in again keeps both, and only for the same user.
    @Test @MainActor func signingInAgainKeepsTheAccount() async throws {
        let (_, old) = try await signIn()
        let dir = URL.temporaryDirectory.appending(path: "courier-reauth-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "x", directory: dir, client: JMAPClient(sessionURL: session, credentials: Credentials(old, transport: server), transport: server))
        server.state.withLock { $0.revoked = true; $0.access = "gone" }
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(await ctx.status == .signedOut)

        server.state.withLock { $0.revoked = false; $0.access = "fresh" }
        let other = AccountModel(record: AccountRecord(id: "x", sessionURL: session, username: "someone@example.test", name: "n"), context: ctx)
        await #expect(throws: OAuth.Failure.otherAccount("me@example.test")) {
            try await AppState.adopt(Credential(accessToken: "fresh"), for: other, transport: server)
        }
        #expect(await ctx.client.credentials.current.accessToken != "fresh")

        let model = AccountModel(record: AccountRecord(id: "x", sessionURL: session, username: "me@example.test", name: "n"), context: ctx)
        try await AppState.adopt(Credential(accessToken: "fresh"), for: model, transport: server)
        #expect(await ctx.client.credentials.current.accessToken == "fresh")
        #expect(await ctx.status != .signedOut)
        await ctx.stop()
    }

    @Test func aRefusedWebSocketRefreshesOnceThenCountsAsRevoked() async throws {
        let (_, c) = try await signIn()
        let creds = Credentials(c, transport: server)
        server.state.withLock { $0.access = "rotated" }
        #expect(await PushConnection.afterRefusal(token: c.accessToken, credentials: creds, refreshedLast: false) == .refreshed)
        #expect(await creds.current.accessToken != c.accessToken)
        // Refused again right after a refresh: the grant is gone.
        #expect(await PushConnection.afterRefusal(token: await creds.current.accessToken, credentials: creds, refreshedLast: true) == .revoked)
        // Nothing to refresh with.
        let pasted = Credentials(Credential.decode("pasted-token"), transport: server)
        #expect(await PushConnection.afterRefusal(token: "pasted-token", credentials: pasted, refreshedLast: false) == .revoked)
        // A revoked grant fails the refresh.
        server.state.withLock { $0.revoked = true }
        #expect(await PushConnection.afterRefusal(token: await creds.current.accessToken, credentials: creds, refreshedLast: false) == .revoked)
    }

    @Test func aPastedTokenNeverRefreshes() async throws {
        let creds = Credentials(Credential.decode("pasted-token"), transport: server)
        #expect(await creds.current.isOAuth == false)
        #expect(try await creds.afterUnauthorized("pasted-token") == nil)
        #expect(Credential(accessToken: "pasted-token").encoded == "pasted-token")
    }

    @Test func removingAnAccountSignsThisDeviceOutAtTheServer() async throws {
        let (_, c) = try await signIn()
        let dir = URL.temporaryDirectory.appending(path: "courier-signin-\(UUID().uuidString)")
        let client = JMAPClient(sessionURL: session, credentials: Credentials(c, transport: server), transport: server)
        let ctx = try AccountContext(id: "x", directory: dir, client: client)
        #expect(try await ctx.devices().map(\.clientId) == ["client-1"])
        await ctx.signOutThisDevice()
        #expect(server.state.withLock { $0.grants }.isEmpty)
    }

    @Test func anAddressFindsItsSession() throws {
        #expect(try SessionAddress.resolve("me@mail.example.test").absoluteString == "https://mail.example.test/.well-known/jmap")
        #expect(try SessionAddress.resolve(" mail.example.test ").absoluteString == "https://mail.example.test/.well-known/jmap")
        #expect(try SessionAddress.resolve("https://mail.example.test").absoluteString == "https://mail.example.test/.well-known/jmap")
        #expect(try SessionAddress.resolve("http://127.0.0.1:8799/.well-known/jmap").absoluteString == "http://127.0.0.1:8799/.well-known/jmap")
        #expect(throws: JMAPError.self) { try SessionAddress.resolve("a/b") }
    }
}
