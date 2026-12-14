import CryptoKit
import Foundation

/// Cloudflare Access Service Token headers (`CF-Access-Client-Id` / `CF-Access-Client-Secret`) sent
/// to the account's exact origin so native apps pass Cloudflare Access without occupying the VPN slot.
public struct AccessCredential: Sendable, Codable, Equatable {
    public static let clientIdHeader = "CF-Access-Client-Id"
    public static let clientSecretHeader = "CF-Access-Client-Secret"

    public var clientId: String
    public var clientSecret: String

    public init(clientId: String, clientSecret: String) {
        self.clientId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.clientSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isConfigured: Bool { !clientId.isEmpty && !clientSecret.isEmpty }

    public func apply(to request: inout URLRequest) {
        guard isConfigured else { return }
        request.setValue(clientId, forHTTPHeaderField: Self.clientIdHeader)
        request.setValue(clientSecret, forHTTPHeaderField: Self.clientSecretHeader)
    }

    /// True when an HTTP response is a Cloudflare Access login redirect (`302` to `*.cloudflareaccess.com`
    /// or carrying a `Cloudflare-Access` `WWW-Authenticate` header), meaning the request needs a valid
    /// Service Token or browser `/enroll` sign-in.
    public static func isAccessChallenge(_ http: HTTPURLResponse) -> Bool {
        guard http.statusCode == 302 else { return false }
        let location = (http.value(forHTTPHeaderField: "Location") ?? "").lowercased()
        if location.contains(".cloudflareaccess.com/") { return true }
        let wwwAuth = (http.value(forHTTPHeaderField: "WWW-Authenticate") ?? "").lowercased()
        return wwwAuth.contains("cloudflare-access")
    }
}

/// What the Keychain item of an account holds (design.md "Accounts"): a pasted app token, or this device's
/// OAuth grant, optionally paired with a per-device Cloudflare Access Service Token.
public struct Credential: Sendable, Codable, Equatable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?
    /// The client this device registered; the server lists and revokes grants by it.
    public var clientId: String?
    public var tokenEndpoint: URL?
    /// Optional Cloudflare Access Service Token (`CF-Access-Client-Id` / `CF-Access-Client-Secret`).
    public var accessClientId: String?
    public var accessClientSecret: String?

    public init(
        accessToken: String,
        refreshToken: String? = nil,
        expiresAt: Date? = nil,
        clientId: String? = nil,
        tokenEndpoint: URL? = nil,
        accessClientId: String? = nil,
        accessClientSecret: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.clientId = clientId
        self.tokenEndpoint = tokenEndpoint
        let cid = accessClientId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let csec = accessClientSecret?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.accessClientId = (cid?.isEmpty == false) ? cid : nil
        self.accessClientSecret = (csec?.isEmpty == false) ? csec : nil
    }

    public var isOAuth: Bool { refreshToken != nil && clientId != nil && tokenEndpoint != nil }

    public var accessCredential: AccessCredential? {
        guard let cid = accessClientId, let csec = accessClientSecret, !cid.isEmpty, !csec.isEmpty else { return nil }
        return AccessCredential(clientId: cid, clientSecret: csec)
    }

    /// A plain string is a pasted token (and the format before OAuth); JSON is a grant or token+Access pair.
    public static func decode(_ stored: String) -> Credential {
        if stored.hasPrefix("{"), let c = try? JSONDecoder().decode(Credential.self, from: Data(stored.utf8)) { return c }
        return Credential(accessToken: stored)
    }

    public var encoded: String {
        (isOAuth || accessCredential != nil) ? String(decoding: (try? JSONEncoder().encode(self)) ?? Data(), as: UTF8.self) : accessToken
    }
}

/// Hands out the bearer token and refreshes it: before it expires, and once after a 401. One refresh at a
/// time; a new pair is saved before it is used, since the old refresh token stops working.
public actor Credentials {
    public private(set) var current: Credential
    let transport: HTTPTransport
    let save: @Sendable (Credential) throws -> Void
    private var refreshing: Task<Credential, Error>?
    /// Bumped by each new sign-in: a refresh begun before it ends without saving or using its pair.
    private var generation = 0
    /// The account is being removed: nothing is stored again.
    private var closed = false
    /// A refreshed pair in use whose save failed (the Keychain locked, say): saved again before each use while it is
    /// still the current one, since the refresh token on disk no longer works.
    private var unsaved: Credential?

    public init(_ credential: Credential, transport: HTTPTransport, save: @escaping @Sendable (Credential) throws -> Void = { _ in }) {
        current = credential
        self.transport = transport
        self.save = save
    }

    /// A new sign-in for the same account: stored first, then used. A refresh still out is dropped.
    public func replace(with next: Credential) throws {
        guard !closed else { throw CancellationError() }
        try save(next)
        current = next
        unsaved = nil
        generation += 1
        // Its answer, a pair or a refusal, is for the grant this one replaces: it is not waited on or used.
        refreshing?.cancel()
        refreshing = nil
    }

    /// Before the account's Keychain item is deleted: no sign-in or refresh stores one again, and a refresh still out
    /// is cancelled.
    public func close() {
        closed = true
        unsaved = nil
        generation += 1
        refreshing?.cancel()
        refreshing = nil
    }

    /// Saves again a pair whose save failed, while it is still the one in use. A failure leaves it for the next try.
    private func saveUnsaved() {
        guard !closed, let pair = unsaved else { return }
        guard pair == current else { unsaved = nil; return }
        if (try? save(pair)) != nil { unsaved = nil }
    }

    /// Current Cloudflare Access Service Token headers, if configured for this account.
    public func accessHeaders() -> AccessCredential? {
        guard !closed else { return nil }
        return current.accessCredential
    }

    /// Updates or clears this account's Cloudflare Access Service Token immediately and saves to Keychain.
    public func setAccessCredential(_ access: AccessCredential?) throws {
        guard !closed else { throw CancellationError() }
        var next = current
        if let access, access.isConfigured {
            next.accessClientId = access.clientId
            next.accessClientSecret = access.clientSecret
        } else {
            next.accessClientId = nil
            next.accessClientSecret = nil
        }
        try save(next)
        current = next
        unsaved = nil
    }

    /// The token to send. Refused once the account is closed, whatever kind of token it is.
    public func bearer(now: Date = Date()) async throws -> String {
        guard !closed else { throw CancellationError() }
        saveUnsaved()
        if current.isOAuth, let exp = current.expiresAt, exp.timeIntervalSince(now) < 60 {
            return try await refresh(rejected: current.accessToken).accessToken
        }
        return current.accessToken
    }

    /// After the server refused `rejected`: a new token, or nil if there is nothing to refresh with.
    public func afterUnauthorized(_ rejected: String) async throws -> String? {
        guard !closed else { throw CancellationError() }
        saveUnsaved()
        // A new sign-in replaced the refused token meanwhile, maybe with a pasted one: try that.
        if current.accessToken != rejected, !current.accessToken.isEmpty { return current.accessToken }
        guard current.isOAuth else { return nil }
        return try await refresh(rejected: rejected).accessToken
    }

    /// Fails with a `JMAPError`, as the request that needed the token would. A token request cut off on the way is
    /// `noConnection`, not `transport`: the request waiting on the token has not gone out, so it is safe to make again.
    private func refresh(rejected: String) async throws -> Credential {
        // A removed account refreshes nothing, so nothing is stored again after its Keychain item is deleted.
        guard !closed else { throw CancellationError() }
        if current.accessToken != rejected { return current }
        if let refreshing { return try await refreshing.value }
        let c = current, transport = transport, save = save, started = generation
        // Saving and switching happen inside the one refresh, so no waiter sees the new pair before it is stored.
        let task = Task { () async throws -> Credential in
            let next: Credential
            do {
                next = try await OAuth.refresh(c, transport: transport)
            } catch {
                // A new sign-in or the account's removal came meanwhile: the refusal (or failure) is the replaced
                // grant's, and does not sign the new one out.
                if self.closed { throw CancellationError() }
                if self.generation != started { return self.current }
                if case JMAPError.transport(let why) = error { throw JMAPError.noConnection(why) }
                throw error
            }
            // A new sign-in or the account's removal came meanwhile: this pair belongs to a grant that is gone.
            if self.closed { throw CancellationError() }
            guard self.generation == started else { return self.current }
            // Preserve any Cloudflare Access Service Token saved concurrently while this OAuth refresh was in flight.
            var merged = next
            if merged.accessCredential == nil, let liveAccess = self.current.accessCredential {
                merged.accessClientId = liveAccess.clientId
                merged.accessClientSecret = liveAccess.clientSecret
            }
            // The old refresh token no longer works: use the new pair this launch even if storing it failed,
            // and report the failure, since the next launch will have to sign in again.
            defer { self.current = merged }
            do {
                try save(merged)
            } catch {
                // Saved again before the next use (`saveUnsaved`), so a Keychain that comes back keeps it.
                self.unsaved = merged
                throw error
            }
            return merged
        }
        refreshing = task
        // Only this refresh's own slot: a new sign-in may have started another since.
        defer { if refreshing == task { refreshing = nil } }
        return try await task.value
    }
}

/// OAuth 2.1 sign-in for a native app (RFC 8252): authorization server metadata (RFC 8414), dynamic client
/// registration (RFC 7591), the authorization code with PKCE S256 (RFC 7636), and refresh. cf-mail-server's
/// contract: scope `jmap offline_access`, one grant per device.
public enum OAuth {
    public static let scope = "jmap offline_access"
    /// A private-use URI scheme (RFC 8252 section 7.1), registered by both apps.
    public static let callbackScheme = CourierBuild.baseID
    public static let redirectURI = "\(callbackScheme):/oauth/callback"

    public struct Metadata: Sendable, Codable, Equatable {
        public var issuer: String
        public var authorization_endpoint: URL
        public var token_endpoint: URL
        public var registration_endpoint: URL?
        public var code_challenge_methods_supported: [String]?
    }

    /// One sign-in in progress: what the browser opens and what the callback must match.
    public struct Request: Sendable {
        public var url: URL
        public var state: String
        public var verifier: String
        public var clientId: String
        public var metadata: Metadata
    }

    /// One browser-enrolled sign-in behind Cloudflare Access (`/enroll`): carries an ephemeral in-memory
    /// P-256 ECDH private key so the server can seal the newly minted Access Service Token + OAuth code.
    public struct EnrollRequest: @unchecked Sendable {
        public var url: URL
        public var sessionURL: URL
        public var state: String
        public var verifier: String
        public var privateKey: P256.KeyAgreement.PrivateKey
    }

    /// Decrypted payload returned from `/enroll` via the registered callback.
    public struct SealedEnrollPayload: Sendable, Codable, Equatable {
        public var code: String
        public var oauthClientId: String
        public var tokenEndpoint: URL
        public var accessClientId: String?
        public var accessClientSecret: String?

        public var accessCredential: AccessCredential? {
            guard let cid = accessClientId, let csec = accessClientSecret, !cid.isEmpty, !csec.isEmpty else { return nil }
            return AccessCredential(clientId: cid, clientSecret: csec)
        }
    }

    public enum Failure: Error, LocalizedError, Equatable, Sendable {
        case accessRequired
        case unsupported(String)
        case denied(String)
        case badCallback
        case server(Int, String?)
        /// Signing in again reached a different account than the one that was signed out.
        case otherAccount(String)

        public var errorDescription: String? {
            switch self {
            case .accessRequired: "Open the server’s sign-in page to authorize this device."
            case .unsupported(let why): why
            case .denied(let why): "Sign-in was denied: \(why)"
            case .badCallback: "The sign-in callback could not be verified."
            case .server(_, "access_propagating"):
                "Cloudflare Access hasn’t let this device through yet. Wait a moment and sign in again. If it happens again, ask your admin to check device enrollment."
            case .server(let status, let code):
                if let code, !code.isEmpty { "Server returned HTTP \(status) (\(code))." } else { "Server returned HTTP \(status)." }
            case .otherAccount(let who): "Signed into a different account (\(who))."
            }
        }
    }

    /// The authorization server's metadata, from the session URL's origin. The endpoints must be on that
    /// origin too: the token and the account token typed on the consent page go nowhere else.
    public static func discover(sessionURL: URL, transport: HTTPTransport, access: AccessCredential? = nil) async throws -> Metadata {
        try Endpoints.checkSession(sessionURL)
        var c = URLComponents(url: sessionURL, resolvingAgainstBaseURL: false)!
        c.path = "/.well-known/oauth-authorization-server"
        c.query = nil
        var req = URLRequest(url: c.url!)
        access?.apply(to: &req)
        let (data, http) = try await transport.send(req)
        if AccessCredential.isAccessChallenge(http) || http.statusCode == 401 || http.statusCode == 403 {
            throw Failure.accessRequired
        }
        guard http.statusCode == 200 else { throw Failure.unsupported("this server has no OAuth sign-in (\(http.statusCode))") }
        let m = try JSONDecoder().decode(Metadata.self, from: data)
        // RFC 8414 section 3.3: the issuer is the origin the metadata was read from.
        guard let issuer = URL(string: m.issuer), (try? Endpoints.check(m.issuer, session: sessionURL)) != nil,
              issuer.path().isEmpty || issuer.path() == "/", issuer.query == nil else { throw Failure.unsupported("issuer does not match the server") }
        for u in [m.authorization_endpoint, m.token_endpoint] + (m.registration_endpoint.map { [$0] } ?? []) {
            _ = try Endpoints.check(u.absoluteString, session: sessionURL)
        }
        guard m.code_challenge_methods_supported?.contains("S256") == true else { throw Failure.unsupported("no PKCE S256") }
        guard m.registration_endpoint != nil else { throw Failure.unsupported("no client registration") }
        return m
    }

    /// Registers this device as a public client and returns its id.
    public static func register(_ m: Metadata, deviceName: String, transport: HTTPTransport, access: AccessCredential? = nil) async throws -> String {
        guard let endpoint = m.registration_endpoint else { throw Failure.unsupported("no client registration") }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        access?.apply(to: &req)
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_name": "courier on \(deviceName)", "redirect_uris": [redirectURI],
            "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
            "token_endpoint_auth_method": "none", "scope": scope,
        ])
        let (data, http) = try await transport.send(req)
        guard http.statusCode == 200 || http.statusCode == 201,
              let id = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["client_id"] as? String else {
            throw Failure.server(http.statusCode, errorCode(data))
        }
        return id
    }

    public static func begin(_ m: Metadata, clientId: String) throws -> Request {
        let verifier = try random(32)
        let state = try random(16)
        var c = URLComponents(url: m.authorization_endpoint, resolvingAgainstBaseURL: false)!
        c.queryItems = (c.queryItems ?? []) + [
            .init(name: "response_type", value: "code"), .init(name: "client_id", value: clientId),
            .init(name: "redirect_uri", value: redirectURI), .init(name: "scope", value: scope),
            .init(name: "state", value: state), .init(name: "code_challenge", value: challenge(verifier)),
            .init(name: "code_challenge_method", value: "S256"),
        ]
        return Request(url: c.url!, state: state, verifier: verifier, clientId: clientId, metadata: m)
    }

    /// Starts a browser-based `/enroll` sign-in behind Cloudflare Access: generates PKCE + an ephemeral
    /// in-memory P-256 ECDH keypair so the server can mint & seal a per-device Access Service Token.
    public static func beginEnroll(sessionURL: URL, deviceName: String) throws -> EnrollRequest {
        try Endpoints.checkSession(sessionURL)
        let verifier = try random(32)
        let state = try random(16)
        let privateKey = P256.KeyAgreement.PrivateKey()
        let pubB64 = base64url(privateKey.publicKey.x963Representation)
        var c = URLComponents(url: sessionURL, resolvingAgainstBaseURL: false)!
        c.path = "/enroll"
        c.queryItems = [
            .init(name: "device", value: deviceName),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: challenge(verifier)),
            .init(name: "pub", value: pubB64),
        ]
        if callbackScheme != CourierBuild.officialID {
            c.queryItems?.append(.init(name: "redirect_uri", value: redirectURI))
        }
        return EnrollRequest(url: c.url!, sessionURL: sessionURL, state: state, verifier: verifier, privateKey: privateKey)
    }

    /// Decrypts the `sealed` payload from `/enroll`'s redirect callback using the ephemeral P-256 key.
    public static func unsealEnroll(from callback: URL, for r: EnrollRequest) throws -> SealedEnrollPayload {
        guard callback.scheme == callbackScheme, callback.host() == nil, callback.path() == "/oauth/callback",
              let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems else { throw Failure.badCallback }
        func v(_ n: String) -> String? { items.first { $0.name == n }?.value }
        guard v("state") == r.state else { throw Failure.badCallback }
        if let e = v("error") { throw Failure.denied(v("error_description") ?? e) }
        guard let sealedB64 = v("sealed"), let raw = decodeBase64url(sealedB64), raw.count >= 65 + 12 + 16, raw[0] == 0x04 else {
            throw Failure.badCallback
        }
        let serverPubRaw = raw.prefix(65)
        let nonceData = raw.dropFirst(65).prefix(12)
        let body = raw.dropFirst(65 + 12)
        let ct = body.dropLast(16)
        let tag = body.suffix(16)
        do {
            let serverPub = try P256.KeyAgreement.PublicKey(x963Representation: serverPubRaw)
            let shared = try r.privateKey.sharedSecretFromKeyAgreement(with: serverPub)
            let key = shared.hkdfDerivedSymmetricKey(
                using: SHA256.self,
                salt: Data("courier-access-enroll-v1".utf8),
                sharedInfo: Data(r.state.utf8),
                outputByteCount: 32
            )
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonceData), ciphertext: ct, tag: tag)
            let plain = try AES.GCM.open(box, using: key, authenticating: Data(r.state.utf8))
            return try JSONDecoder().decode(SealedEnrollPayload.self, from: plain)
        } catch {
            throw Failure.badCallback
        }
    }

    /// Exchanges the PKCE code from `/enroll` using the newly minted Access Service Token, retrying while
    /// Cloudflare Access propagates the updated device policy to the edge (~3–15s).
    public static func exchangeEnrolled(
        _ payload: SealedEnrollPayload,
        for r: EnrollRequest,
        transport: HTTPTransport,
        now: Date = Date(),
        delaysMs: [UInt64] = [1000, 1500, 2000, 2500, 3000, 3000, 3000, 4000]
    ) async throws -> Credential {
        let tokenURL = try Endpoints.check(payload.tokenEndpoint.absoluteString, session: r.sessionURL)
        let form = [
            "grant_type": "authorization_code",
            "code": payload.code,
            "redirect_uri": redirectURI,
            "client_id": payload.oauthClientId,
            "code_verifier": r.verifier,
        ]
        var lastError: Error?
        for delay in delaysMs {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            do {
                return try await token(
                    tokenURL,
                    form,
                    clientId: payload.oauthClientId,
                    previous: nil,
                    access: payload.accessCredential,
                    transport: transport,
                    now: now
                )
            } catch Failure.server(let status, _) where status == 403 || status == 302 {
                lastError = Failure.server(status, "access_propagating")
                continue
            } catch {
                throw error
            }
        }
        throw lastError ?? Failure.server(403, "access_denied")
    }

    /// The code from the callback, after checking it answers this request.
    public static func code(from callback: URL, for r: Request) throws -> String {
        guard callback.scheme == callbackScheme, callback.host() == nil, callback.path() == "/oauth/callback",
              let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems else { throw Failure.badCallback }
        func v(_ n: String) -> String? { items.first { $0.name == n }?.value }
        guard v("state") == r.state else { throw Failure.badCallback }
        if let e = v("error") { throw Failure.denied(v("error_description") ?? e) }
        guard let code = v("code"), !code.isEmpty else { throw Failure.badCallback }
        return code
    }

    public static func exchange(code: String, for r: Request, transport: HTTPTransport, access: AccessCredential? = nil, now: Date = Date()) async throws -> Credential {
        try await token(r.metadata.token_endpoint, [
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirectURI,
            "client_id": r.clientId, "code_verifier": r.verifier,
        ], clientId: r.clientId, previous: nil, access: access, transport: transport, now: now)
    }

    /// A refused grant is `unauthorized` (sign in again); out of reach, rate limited or any other answer is the
    /// `JMAPError` a request would get, so the account waits and retries instead of failing.
    static func refresh(_ c: Credential, transport: HTTPTransport, now: Date = Date()) async throws -> Credential {
        guard let endpoint = c.tokenEndpoint, let refresh = c.refreshToken, let clientId = c.clientId else { throw JMAPError.unauthorized }
        do {
            return try await token(endpoint, ["grant_type": "refresh_token", "refresh_token": refresh, "client_id": clientId],
                                   clientId: clientId, previous: c, access: c.accessCredential, transport: transport, now: now, busy: true)
        } catch Failure.server(400, _), Failure.server(401, _) {
            // The grant was revoked (this device was signed out elsewhere) or expired: sign in again.
            throw JMAPError.unauthorized
        } catch let Failure.server(status, code) {
            throw JMAPError.request(status: status, type: code)
        } catch let error as JMAPError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw JMAPError.wrapping(error)
        }
    }

    /// `busy`: a 429 or 503 is `JMAPError.busy`, with the server's `Retry-After`.
    private static func token(_ endpoint: URL, _ form: [String: String], clientId: String, previous: Credential?,
                              access: AccessCredential?, transport: HTTPTransport, now: Date, busy: Bool = false) async throws -> Credential {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let activeAccess = access ?? previous?.accessCredential
        activeAccess?.apply(to: &req)
        req.httpBody = Data(formBody(form).utf8)
        let (data, http) = try await transport.send(req)
        if busy, http.statusCode == 429 || http.statusCode == 503 {
            throw JMAPError.busy(retryAfter: RetryAfter.seconds(http.value(forHTTPHeaderField: "Retry-After"), now: now))
        }
        if busy, AccessCredential.isAccessChallenge(http) {
            throw JMAPError.unauthorized
        }
        guard http.statusCode == 200, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = o["access_token"] as? String else { throw Failure.server(http.statusCode, errorCode(data)) }
        let expires = (o["expires_in"] as? NSNumber).map { now.addingTimeInterval($0.doubleValue) }
        return Credential(
            accessToken: accessToken,
            refreshToken: (o["refresh_token"] as? String) ?? previous?.refreshToken,
            expiresAt: expires,
            clientId: clientId,
            tokenEndpoint: endpoint,
            accessClientId: activeAccess?.clientId,
            accessClientSecret: activeAccess?.clientSecret
        )
    }

    static func formBody(_ form: [String: String]) -> String {
        form.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .unreservedASCII) ?? "")" }.joined(separator: "&")
    }

    static func errorCode(_ data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
    }

    static func challenge(_ verifier: String) -> String {
        base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func random(_ bytes: Int) throws -> String {
        var b = [UInt8](repeating: 0, count: bytes)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes, &b) == errSecSuccess else { throw Failure.unsupported("no secure random numbers") }
        return base64url(Data(b))
    }

    static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decodeBase64url(_ s: String) -> Data? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b.count % 4
        if rem != 0 { b += String(repeating: "=", count: 4 - rem) }
        return Data(base64Encoded: b)
    }
}

/// This account's signed-in devices (cf-mail-server `/grants/`), for the device list.
public struct DeviceGrant: Sendable, Codable, Hashable, Identifiable {
    public var grantId: String
    public var clientId: String
    public var kind: String
    public var clientName: String?
    public var createdAt: String
    public var id: String { grantId }
}

extension AccountContext {
    /// This account's signed-in devices. Empty on a server without device sign-in.
    public func devices() async throws -> [DeviceGrant] {
        try await client.grants().filter { $0.kind == "device" }
    }

    /// The grant this device signed in with, if it signed in with OAuth.
    public func thisDeviceClientId() async -> String? {
        await client.credentials.current.clientId
    }

    /// Current Cloudflare Access Service Token for this account, if configured.
    public func accessCredential() async -> AccessCredential? {
        await client.credentials.accessHeaders()
    }

    /// Updates or clears this account's Cloudflare Access Service Token in Keychain immediately.
    public func setAccessCredential(_ access: AccessCredential?) async throws {
        try await client.credentials.setAccessCredential(access)
    }

    /// Asks the server (`POST /grants/access-token`) to mint or rotate a per-device Cloudflare Access
    /// Service Token for this signed-in device and saves it straight to the shared device Keychain.
    @discardableResult
    public func provisionAccessToken() async throws -> AccessCredential {
        let minted = try await client.provisionAccessToken()
        try await client.credentials.setAccessCredential(minted)
        return minted
    }

    /// Tests live JMAP session connectivity with the current credentials and Access headers.
    public func verifySessionReachable() async throws -> String {
        try await client.fetchSession().username
    }

    public func signOut(device grantId: String) async throws {
        try await client.revoke(grantId: grantId)
    }

    /// Before removing the account: revokes this device's grant at the server. Best effort, since the account
    /// is removed here either way; the device list shows a grant that survived.
    public func signOutThisDevice() async {
        await client.signOutThisDevice()
    }
}

extension JMAPClient {
    /// Revokes the grant of the OAuth client `clientId` (this client's own by default) at the server. Best effort.
    public func signOutThisDevice(clientId: String? = nil) async {
        guard let mine = await clientIdOrCurrent(clientId),
              let grant = try? await grants().first(where: { $0.clientId == mine }) else { return }
        try? await revoke(grantId: grant.grantId)
    }

    private func clientIdOrCurrent(_ id: String?) async -> String? {
        if let id { return id }
        return await credentials.current.clientId
    }
}

/// What the user types to add an account: an address, a host, or a session URL.
public enum SessionAddress {
    /// Only the bare HTTPS origin printed in Apps. Never carry a scanned path, token or query into enrollment.
    public static func scannedOrigin(_ input: String) -> String? {
        guard input.hasPrefix("https://"), input.utf8.count <= 261 else { return nil }
        let host = input.dropFirst(8)
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ label in
            label.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/) != nil
        }), labels.last?.wholeMatch(of: /[a-z]{2,63}/) != nil else { return nil }
        return input
    }

    public static func resolve(_ input: String) throws -> URL {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.lowercased().hasPrefix("https://") || t.lowercased().hasPrefix("http://") {
            guard let u = URL(string: t), u.host() != nil else { throw JMAPError.badResponse("not a URL") }
            if u.path().isEmpty || u.path() == "/" { return u.appending(path: ".well-known/jmap") }
            return u
        }
        let host = t.contains("@") ? String(t.split(separator: "@").last ?? "") : t
        guard !host.isEmpty, !host.contains("/"), let u = URL(string: "https://\(host)/.well-known/jmap"), u.host() == host.lowercased() || u.host() == host
        else { throw JMAPError.badResponse("not an address") }
        return u
    }
}

extension CharacterSet {
    /// RFC 3986 unreserved characters, ASCII only. `alphanumerics` also admits letters and digits of other scripts.
    static let unreservedASCII = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}
