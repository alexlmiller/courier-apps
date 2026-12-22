import Foundation
import Synchronization

/// Sends HTTP requests. `URLSession` in the app, an in-memory server in tests.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// Writes the response body to a new temporary file the caller owns, without holding it in memory.
    func download(_ request: URLRequest) async throws -> (URL, HTTPURLResponse)
}

extension HTTPTransport {
    public func download(_ request: URLRequest) async throws -> (URL, HTTPURLResponse) {
        let (data, http) = try await send(request)
        let url = FileManager.default.temporaryDirectory.appending(path: "courier-dl-\(UUID().uuidString)")
        try data.write(to: url, options: [.withoutOverwriting])
        return (url, http)
    }
}

public struct URLSessionTransport: HTTPTransport {
    let session: URLSession
    /// Each transport has its own ephemeral session: no disk cache, cookies or stored credentials shared
    /// between accounts or left behind after one is removed, and redirects only within the same origin.
    public init(session: URLSession? = nil) { self.session = session ?? Self.ephemeral() }

    public static func ephemeral() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: SameOriginRedirects(), delegateQueue: nil)
    }
    /// Cancels requests in flight and releases the session; the transport is unusable afterwards.
    public func invalidate() { session.invalidateAndCancel() }

    public func download(_ request: URLRequest) async throws -> (URL, HTTPURLResponse) {
        let (temp, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse else { try? FileManager.default.removeItem(at: temp); throw URLError(.badServerResponse) }
        // URLSession deletes its file when this returns: move it somewhere the caller owns.
        let url = FileManager.default.temporaryDirectory.appending(path: "courier-dl-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: temp, to: url)
        return (url, http)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

/// Follows a redirect only to the same scheme, host and port, so the Authorization header never reaches
/// another origin or travels over plain HTTP after HTTPS.
final class SameOriginRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let original = task.originalRequest, let from = original.url, let to = request.url,
              from.scheme?.lowercased() == to.scheme?.lowercased(),
              from.host?.lowercased() == to.host?.lowercased(),
              Endpoints.port(from) == Endpoints.port(to), to.user == nil, to.password == nil else { return nil }
        var next = request
        // URLSession drops the token on a redirect, and turns a WebDAV method into GET on 301 and 302.
        // On the same origin, send the same request again (RFC 6764 section 5). A 303 means GET, except from a
        // `/.well-known/` path, which RFC 6764 section 5 lets redirect with it.
        if let auth = original.value(forHTTPHeaderField: "Authorization") { next.setValue(auth, forHTTPHeaderField: "Authorization") }
        if let cfId = original.value(forHTTPHeaderField: AccessCredential.clientIdHeader) {
            next.setValue(cfId, forHTTPHeaderField: AccessCredential.clientIdHeader)
        }
        if let cfSecret = original.value(forHTTPHeaderField: AccessCredential.clientSecretHeader) {
            next.setValue(cfSecret, forHTTPHeaderField: AccessCredential.clientSecretHeader)
        }
        let seeOther = response.statusCode == 303 && !from.path().hasPrefix("/.well-known/")
        if let method = original.httpMethod, !["GET", "HEAD", "POST"].contains(method), !seeOther {
            next.httpMethod = method
            next.httpBody = original.httpBody
            for (k, v) in original.allHTTPHeaderFields ?? [:] where next.value(forHTTPHeaderField: k) == nil { next.setValue(v, forHTTPHeaderField: k) }
        }
        return next
    }
}

public enum JMAPError: Error, Sendable, Equatable {
    /// The request may or may not have reached the server. A non-idempotent call must not be retried on this.
    case transport(String)
    /// No connection to the server could be made (no network, no route, the name or the host not found): the
    /// request never left this device, so making it again is safe.
    case noConnection(String)
    case unauthorized
    /// A request-level problem (RFC 8620 section 3.6.1), or any other non-200 answer.
    case request(status: Int, type: String?)
    /// A method-level error (RFC 8620 section 3.6.2).
    case method(type: String, description: String?)
    case badResponse(String)
    /// 429 or 503: the server asked the client to wait, for `retryAfter` seconds when it said.
    case busy(retryAfter: Int?)

    public var isMethod: Bool { if case .method = self { return true }; return false }

    /// The server refused the request as too large (413, or the `limit` request error, RFC 8620 section 3.6.1):
    /// nothing in it ran.
    public var isTooLarge: Bool {
        if case let .request(status, type) = self { return status == 413 || type == "urn:ietf:params:jmap:error:limit" }
        return false
    }

    /// A method error that says the same call may work later (RFC 8620 section 3.6.2): a resource was unavailable, or
    /// only some of the changes were made.
    public var isTransientMethod: Bool {
        if case let .method(type, _) = self { return type == "serverUnavailable" || type == "serverPartialFail" }
        return false
    }

    /// The server wasn't reached, or may not have been: the account is offline.
    public var isOffline: Bool {
        switch self {
        case .transport, .noConnection: true
        default: false
        }
    }

    /// URL loading errors raised before any byte of the request went out.
    static let neverSent: Set<URLError.Code> = [
        .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
        .dataNotAllowed, .internationalRoamingOff, .callIsActive,
    ]

    /// A transport's error as a JMAPError.
    static func wrapping(_ error: Error) -> JMAPError {
        if let e = error as? JMAPError { return e }
        if let e = error as? URLError, neverSent.contains(e.code) { return .noConnection(String(describing: error)) }
        return .transport(String(describing: error))
    }
}

/// A `Retry-After` header (RFC 9110 section 10.2.3): a number of seconds, or an HTTP-date.
enum RetryAfter {
    /// The seconds to wait from `now`, never negative; nil when the header is absent or unreadable.
    static func seconds(_ header: String?, now: Date = Date()) -> Int? {
        guard let value = header?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let n = Int(value) { return max(0, n) }
        // IMF-fixdate, then the obsolete RFC 850 and asctime forms a recipient must also accept (RFC 9110 section 5.6.7).
        for format in ["EEE, dd MMM yyyy HH:mm:ss 'GMT'", "EEEE, dd-MMM-yy HH:mm:ss 'GMT'", "EEE MMM d HH:mm:ss yyyy"] {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "GMT")
            f.dateFormat = format
            if let date = f.date(from: value.replacingOccurrences(of: "  ", with: " ")) {
                return max(0, Int(date.timeIntervalSince(now).rounded(.up)))
            }
        }
        return nil
    }
}

/// A reference to the result of an earlier call in the same request (RFC 8620 section 3.7).
public struct CallRef: Sendable {
    public let id: String
    public let name: String
    public func ref(_ path: String) -> JSONValue {
        ["resultOf": .string(id), "name": .string(name), "path": .string(path)]
    }
}

/// Server answer to a JMAP blob upload (RFC 8620 section 6.1).
public struct UploadResponse: Sendable, Codable, Equatable {
    public var accountId: String
    public var blobId: String
    public var type: String
    public var size: Int
}

/// Builds one JMAP request out of several method calls.
public struct RequestBuilder: Sendable {
    public private(set) var calls: [(name: String, args: [String: JSONValue], id: String)] = []
    public var using: Set<String> = [Capability.core, Capability.mail]
    private(set) var collaborationMemberId: String?

    /// A login can refresh its Session independently of the shared account's sync.
    mutating func requireCollaboration(member: String) {
        using.insert(Capability.collaboration)
        collaborationMemberId = member
    }

    public init() {}

    @discardableResult
    public mutating func add(_ name: String, _ args: [String: JSONValue]) -> CallRef {
        let id = "c\(calls.count)"
        calls.append((name, args, id))
        if name.hasPrefix("EmailSubmission/") || name.hasPrefix("Identity/") { using.insert(Capability.submission) }
        if name.hasPrefix("ThreadNote/") { using.insert(Capability.threadNotes) }
        if name.hasPrefix("Activity/") { using.insert(Capability.activity) }
        if name.hasPrefix("Collaboration/") { using.insert(Capability.collaboration) }
        if name.hasPrefix("Setting/") { using.insert(Capability.settings) }
        if name.hasPrefix("PushDevice/") { using.insert(Capability.apns) }
        if name.hasPrefix("EventAlert/") || name.hasPrefix("CalendarFeed/") { using.insert(Capability.calendar) }
        if name == "Email/unsubscribe" { using.insert(Capability.unsubscribe) }
        if name.hasPrefix("TrackingEvent/") { using.insert(Capability.tracking) }
        if name.hasPrefix("Snooze/") { using.insert(Capability.snooze) }
        if name.hasPrefix("SpamRule/") { using.insert(Capability.spam) }
        if name.hasPrefix("VacationResponse/") { using.insert(Capability.vacationResponse) }
        if name.hasPrefix("Triage/") || name.hasPrefix("TriageCorrection/") || name.hasPrefix("TriageSuggestion/") || name.hasPrefix("MarketingDigest/") {
            using.insert(Capability.triage)
        }
        // An extension's properties exist only in a request that uses its capability (RFC 8620 section 3.3).
        let properties = args["properties"]?.array?.compactMap(\.string) ?? []
        if properties.contains("triage") { using.insert(Capability.triage) }
        if properties.contains("authResult") || properties.contains("duplicateOf") || properties.contains("calendarEvent") { using.insert(Capability.facts) }
        return CallRef(id: id, name: name)
    }

    /// The same capabilities and no calls.
    func emptyCopy() -> RequestBuilder {
        var b = RequestBuilder()
        b.using = using
        b.collaborationMemberId = collaborationMemberId
        return b
    }

    /// Adds a call under the id it had in another builder.
    mutating func append(_ name: String, _ args: [String: JSONValue], id: String) {
        calls.append((name, args, id))
    }

    var body: JSONValue {
        [
            "using": .strings(using.sorted()),
            "methodCalls": .array(calls.map { .array([.string($0.name), .object($0.args), .string($0.id)]) }),
        ]
    }
}

/// The method responses of one request, by call id.
public struct JMAPResponse: Sendable {
    public let responses: [(name: String, args: JSONValue, id: String)]
    public let sessionState: String?

    /// The first response to a call. Throws its method error, if any.
    public func result(_ ref: CallRef) throws -> JSONValue {
        guard let r = responses.first(where: { $0.id == ref.id }) else {
            throw JMAPError.badResponse("no response for \(ref.name)")
        }
        if r.name == "error" {
            throw JMAPError.method(type: r.args["type"]?.string ?? "unknown", description: r.args["description"]?.string)
        }
        return r.args
    }

    public func result<T: Decodable>(_ ref: CallRef, as type: T.Type) throws -> T {
        try result(ref).decode(T.self)
    }

    /// Every response to a call, including implicit ones such as `onSuccessUpdateEmail`'s `Email/set`.
    public func all(_ ref: CallRef) -> [(name: String, args: JSONValue)] {
        responses.filter { $0.id == ref.id }.map { ($0.name, $0.args) }
    }
}

/// A JMAP client for one account on one server. Stateless apart from the cached session.
public actor JMAPClient {
    public let sessionURL: URL
    public let credentials: Credentials
    let transport: HTTPTransport
    public private(set) var session: JMAPSession?
    // A login owns the refreshing credential and Session document. A share has its own transport
    // and selects its account from the login's latest document on every use.
    private let login: JMAPClient?
    // Account IDs are only unique within a login. Shares register with their own login's
    // socket and keep their HTTP transports, stores and sync queues independent.
    private nonisolated let shareListeners = Mutex<[ObjectIdentifier: (id: String, wake: @Sendable () async -> Void)]>([:])
    nonisolated let sharedAccountId: String?
    nonisolated let usesAppPassword: Bool
    nonisolated var mailOnly: Bool { usesAppPassword || sharedAccountId != nil }
    private let expectedUsername: String?
    private nonisolated let sessions = AsyncStream.makeStream(of: JMAPSession.self, bufferingPolicy: .bufferingNewest(1))
    nonisolated var loginSessions: AsyncStream<JMAPSession> { sessions.stream }
    private var generation = 0
    private var lastPublished: JMAPSession?
    private var ended = false
    /// The server's mail account the local store mirrors: from the store (`pin(accountId:)`), or else the first
    /// session read. A session whose primary mail account is another one is refused, so nothing is sent or stored
    /// against it.
    private nonisolated let pinnedAccount = Mutex<String?>(nil)

    public init(sessionURL: URL, credentials: Credentials, transport: HTTPTransport = URLSessionTransport(),
                username: String? = nil, mailOnly: Bool = false) {
        self.sessionURL = sessionURL
        self.credentials = credentials
        self.transport = transport
        self.login = nil
        self.sharedAccountId = nil
        self.expectedUsername = username
        self.usesAppPassword = mailOnly
    }

    init(login: JMAPClient, sharedAccountId: String, transport: HTTPTransport) {
        self.login = login
        self.sharedAccountId = sharedAccountId
        self.sessionURL = login.sessionURL
        self.credentials = login.credentials
        self.transport = transport
        self.expectedUsername = nil
        self.usesAppPassword = login.usesAppPassword
        pin(accountId: sharedAccountId)
    }

    func endSession() {
        ended = true
        generation += 1
        session = nil
        shareListeners.withLock { $0.removeAll() }
        sessions.continuation.finish()
    }

    /// Synchronous with the context's start/stop. An old share closing cannot detach its replacement.
    nonisolated func listenForChanges(_ wake: (@Sendable () async -> Void)?) {
        guard let login, let sharedAccountId, !usesAppPassword else { return }
        login.shareListeners.withLock { $0[ObjectIdentifier(self)] = wake.map { (sharedAccountId, $0) } }
    }

    /// A reconnect catches up all active shares. A push only schedules work for the IDs it names.
    /// Each share rechecks current membership and rights over HTTP before syncing.
    func wakeShares(_ ids: Set<String>? = nil) async {
        guard !ended, let membership = session ?? lastPublished else { return }
        let shares = membership.sharedMailboxes
        for listener in shareListeners.withLock({ Array($0.values) }) {
            guard !ended, !Task.isCancelled else { return }
            if shares[listener.id] != nil, ids?.contains(listener.id) ?? true { await listener.wake() }
        }
    }

    func invalidateSession(republish: Bool = true) {
        generation += 1
        session = nil
        if republish { lastPublished = nil }
    }

    func publishLoginSession() {
        guard !ended, let session else { return }
        lastPublished = session
        sessions.continuation.yield(session)
    }

    /// A pasted token, which never refreshes.
    public init(sessionURL: URL, token: String, transport: HTTPTransport = URLSessionTransport()) {
        self.init(sessionURL: sessionURL, credentials: Credentials(Credential(accessToken: token), transport: transport), transport: transport)
    }

    /// The account's id on the server, fetching the session first if needed.
    public func accountId() async throws -> String {
        let s = try await sessionIfNeeded()
        guard let id = s.mailAccountId else { throw JMAPError.badResponse("no mail account") }
        return id
    }

    public func sessionIfNeeded() async throws -> JMAPSession {
        guard !ended else { throw CancellationError() }
        if let login, let sharedAccountId {
            return try pinned(await login.sessionIfNeeded().selectingShare(sharedAccountId))
        }
        if let session { return try pinned(session) }
        return try await fetchSession()
    }

    /// Binds this client to the server account a store mirrors (`pinnedAccount`).
    public nonisolated func pin(accountId: String) { pinnedAccount.withLock { $0 = accountId } }

    /// The account this client is bound to, if any yet.
    public nonisolated var pinnedAccountId: String? { pinnedAccount.withLock { $0 } }

    /// `s`, if its primary mail account is the pinned one; the first session read pins its own.
    private func pinned(_ s: JMAPSession) throws -> JMAPSession {
        let pinned = pinnedAccount.withLock { p in
            if p == nil { p = s.mailAccountId }
            return p
        }
        guard pinned == nil || s.mailAccountId == pinned else {
            throw JMAPError.badResponse("the server's mail account is not the one this account's mail came from")
        }
        return s
    }

    @discardableResult
    public func fetchSession() async throws -> JMAPSession {
        guard !ended else { throw CancellationError() }
        if let login, let sharedAccountId {
            return try pinned(await login.fetchSession().selectingShare(sharedAccountId))
        }
        try Endpoints.checkSession(sessionURL)
        let before = generation
        let req = URLRequest(url: sessionURL)
        let (data, http) = try await sendAuthorized(req)
        try check(http, data)
        // Concurrent fetches must not publish an older membership after a newer one or a new grant.
        guard before == generation else {
            if let session { return try pinned(session) }
            throw CancellationError()
        }
        var s = try JSONDecoder.jmap.decode(JMAPSession.self, from: data)
        _ = try Endpoints.check(s.apiUrl, session: sessionURL)
        if let ws = s.webSocketURL { _ = try Endpoints.check(ws.absoluteString, session: sessionURL, websocket: true) }
        if usesAppPassword {
            // The protocol origin serves standard mail methods and shared activity. Some versions
            // also list personal capabilities whose methods the app password cannot use.
            let allowed = [Capability.core, Capability.mail, Capability.submission, Capability.outbound, Capability.activity, Capability.collaboration]
            s.capabilities = s.capabilities.filter { allowed.contains($0.key) }
        }
        generation += 1
        // A refused session isn't kept.
        session = nil
        if let expectedUsername, expectedUsername.lowercased() != s.username.lowercased() {
            throw OAuth.Failure.otherAccount(s.username)
        }
        session = try pinned(s)
        if lastPublished != s { publishLoginSession() }
        return s
    }

    /// Sends the calls of `builder`. More calls than the server takes in one request (`maxCallsInRequest`, RFC 8620
    /// section 2) go as consecutive requests in the same order, each within the limit: a back-reference to a call in an
    /// earlier request is resolved here from its result, and one to a failed call is answered `invalidResultReference`
    /// without being sent, as the server would (RFC 8620 section 3.7).
    public func call(_ builder: RequestBuilder) async throws -> JMAPResponse {
        let limit = try await sessionIfNeeded().maxCallsInRequest
        guard builder.calls.count > limit else { return try await callOne(builder) }
        var responses: [(name: String, args: JSONValue, id: String)] = []
        var sessionState: String?
        var rest = builder.calls[...]
        while !rest.isEmpty {
            var part = builder.emptyCopy()
            for c in rest.prefix(limit) {
                if let args = Self.resolvingReferences(c.args, from: responses) {
                    part.append(c.name, args, id: c.id)
                } else {
                    responses.append((name: "error", args: ["type": "invalidResultReference"], id: c.id))
                }
            }
            rest = rest.dropFirst(limit)
            guard !part.calls.isEmpty else { continue }
            let r = try await callOne(part)
            responses += r.responses
            sessionState = r.sessionState ?? sessionState
        }
        return JMAPResponse(responses: responses, sessionState: sessionState)
    }

    /// `args` with each back-reference to a call in `earlier` replaced by the value it names. A reference to a call
    /// not in `earlier` is left for the server. Nil when a referenced call failed or its result lacks the path.
    static func resolvingReferences(_ args: [String: JSONValue], from earlier: [(name: String, args: JSONValue, id: String)]) -> [String: JSONValue]? {
        var out = args
        for (key, value) in args where key.hasPrefix("#") {
            guard let of = value["resultOf"]?.string, let name = value["name"]?.string, let path = value["path"]?.string,
                  earlier.contains(where: { $0.id == of }) else { continue }
            guard let r = earlier.first(where: { $0.id == of && $0.name == name }), let resolved = pointer(path, in: r.args) else { return nil }
            out[key] = nil
            out[String(key.dropFirst())] = resolved
        }
        return out
    }

    /// Evaluates a JSON Pointer with JMAP's `*` over arrays (RFC 8620 section 3.7).
    static func pointer(_ path: String, in value: JSONValue) -> JSONValue? {
        var tokens = path.split(separator: "/", omittingEmptySubsequences: false).map {
            $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        }
        guard tokens.first == "" else { return nil }
        tokens.removeFirst()
        func walk(_ v: JSONValue, _ t: ArraySlice<String>) -> JSONValue? {
            guard let head = t.first else { return v }
            if head == "*", let items = v.array {
                var all: [JSONValue] = []
                for item in items {
                    guard let r = walk(item, t.dropFirst()) else { return nil }
                    if let a = r.array { all += a } else { all.append(r) }
                }
                return .array(all)
            }
            if let o = v.object { return o[head].flatMap { walk($0, t.dropFirst()) } }
            if let a = v.array, let i = Int(head), a.indices.contains(i) { return walk(a[i], t.dropFirst()) }
            return nil
        }
        return walk(value, tokens[...])
    }

    private func callOne(_ builder: RequestBuilder) async throws -> JMAPResponse {
        let s = try await sessionIfNeeded()
        if let member = builder.collaborationMemberId {
            guard s.isShared, s.mailAccountHas(Capability.collaboration),
                  s.selectedAccount?.accountCapabilities[Capability.collaboration]?["memberId"]?.string == member else {
                throw JMAPError.method(type: "forbidden", description: nil)
            }
        }
        if let sharedAccountId, builder.calls.contains(where: { $0.args["accountId"]?.string != sharedAccountId }) {
            throw JMAPError.badResponse("a request names another mailbox")
        }
        let url = try Endpoints.check(s.apiUrl, session: sessionURL)
        var builder = builder
        // Submission states, the idempotency key and the Sent copy (outbound) belong to every submission call where the
        // mail account has them.
        if s.mailAccountHas(Capability.outbound), builder.calls.contains(where: { $0.name.hasPrefix("EmailSubmission/") }) {
            builder.using.insert(Capability.outbound)
        }
        // `track` and `trackingState` exist only in a request that names tracking.
        if s.mailAccountHas(Capability.tracking), builder.calls.contains(where: { $0.name.hasPrefix("EmailSubmission/") }) {
            builder.using.insert(Capability.tracking)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder.jmap.encode(builder.body)
        req.timeoutInterval = 30
        let (data, http) = try await sendAuthorized(req)
        try check(http, data)
        let body = try JSONDecoder.jmap.decode(JSONValue.self, from: data)
        guard let list = body["methodResponses"]?.array else { throw JMAPError.badResponse("methodResponses") }
        let parsed: [(String, JSONValue, String)] = try list.map { item in
            guard let a = item.array, a.count == 3, let name = a[0].string, let id = a[2].string else {
                throw JMAPError.badResponse("invocation")
            }
            if let sharedAccountId, let account = a[1]["accountId"]?.string, account != sharedAccountId {
                throw JMAPError.badResponse("the response belongs to another mailbox")
            }
            return (name, a[1], id)
        }
        let state = body["sessionState"]?.string
        if let state, state != s.state { _ = try? await fetchSession() }
        return JMAPResponse(responses: parsed.map { (name: $0.0, args: $0.1, id: $0.2) }, sessionState: state)
    }

    /// Downloads a blob through the session's `downloadUrl` template (RFC 8620 section 6.2). The URL must be on
    /// the session's origin, as every endpoint is, so the token never goes anywhere else.
    /// Downloads a blob to a temporary file the caller owns, streamed rather than held in memory.
    public func download(blobId: String, type: String, name: String) async throws -> URL {
        let s = try await sessionIfNeeded()
        guard let account = s.mailAccountId else { throw JMAPError.badResponse("no mail account") }
        let raw = Self.expand(s.downloadUrl, ["accountId": account, "blobId": blobId, "type": type, "name": name])
        let base = URLRequest(url: try Endpoints.check(raw, session: sessionURL), timeoutInterval: 120)
        let transport = transport
        let access = await credentials.accessHeaders()
        func get(_ token: String) async throws -> (URL, HTTPURLResponse) {
            var req = base
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            access?.apply(to: &req)
            do { return try await transport.download(req) } catch { throw JMAPError.wrapping(error) }
        }
        let token = try await credentials.bearer()
        var (file, http) = try await get(token)
        if http.statusCode == 401 {
            let fresh: String?
            do { fresh = try await credentials.afterUnauthorized(token) } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
            if let fresh {
                try? FileManager.default.removeItem(at: file)
                (file, http) = try await get(fresh)
            }
        }
        guard http.statusCode == 200 else {
            // An error body is small: read it for the error type, then drop the file.
            let data = (try? Data(contentsOf: file, options: .alwaysMapped)).map { Data($0.prefix(64 * 1024)) } ?? Data()
            try? FileManager.default.removeItem(at: file)
            try check(http, data)
            throw JMAPError.request(status: http.statusCode, type: nil)
        }
        return file
    }

    /// Uploads raw bytes to the account's JMAP upload endpoint (RFC 8620 section 6.1) and returns its blobId.
    public func upload(data: Data, contentType: String) async throws -> UploadResponse {
        let s = try await sessionIfNeeded()
        guard data.count <= s.maxSizeUpload else {
            let maxMB = max(1, s.maxSizeUpload / (1024 * 1024))
            throw JMAPError.badResponse("File is larger than the server's \(maxMB) MB upload limit")
        }
        let acct = try await accountId()
        let url = try Endpoints.check(Self.expand(s.uploadUrl, ["accountId": acct]), session: sessionURL)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        req.timeoutInterval = 120
        let (body, http) = try await sendAuthorized(req)
        // RFC 8620 section 6.1: blob uploads return 201 Created (some servers return 200 OK).
        if http.statusCode != 201 { try check(http, body) }
        let uploaded = try JSONDecoder.jmap.decode(UploadResponse.self, from: body)
        guard uploaded.accountId == acct else { throw JMAPError.badResponse("the upload belongs to another mailbox") }
        return uploaded
    }

    /// RFC 6570 level 1 expansion: each value percent-encoded as an unreserved-only string.
    static func expand(_ template: String, _ values: [String: String]) -> String {
        var out = template
        for (k, v) in values {
            out = out.replacingOccurrences(of: "{\(k)}", with: v.addingPercentEncoding(withAllowedCharacters: .unreservedASCII) ?? "")
        }
        return out
    }

    /// Opens the RFC 8887 WebSocket, with the token it carries so a refused upgrade can refresh it. The caller owns the task.
    public func webSocketTask(session urlSession: URLSession) async throws -> (task: URLSessionWebSocketTask, token: String)? {
        // A login refresh can invalidate the Session between accountId() and this call.
        // Only a loaded Session without a WebSocket should leave us polling indefinitely.
        guard !mailOnly, let raw = try await sessionIfNeeded().webSocketURL else { return nil }
        let url = try Endpoints.check(raw.absoluteString, session: sessionURL, websocket: true)
        var req = URLRequest(url: url)
        req.setValue("jmap", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let token = try await credentials.bearer()
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        await credentials.accessHeaders()?.apply(to: &req)
        return (urlSession.webSocketTask(with: req), token)
    }

    /// Sends with the bearer token. A 401 refreshes an OAuth token once and sends again: the server refused the
    /// request before doing anything, so even a send is safe to repeat.
    private func sendAuthorized(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var req = request
        let token = try await credentials.bearer()
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        await credentials.accessHeaders()?.apply(to: &req)
        let (data, http) = try await send(req)
        guard http.statusCode == 401, let fresh = try await credentials.afterUnauthorized(token) else { return (data, http) }
        req.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
        return try await send(req)
    }

    /// This account's signed-in devices and connected agents (cf-mail-server's `/grants/`).
    public func grants() async throws -> [DeviceGrant] {
        let (data, http) = try await sendAuthorized(URLRequest(url: try grantsURL("")))
        try check(http, data)
        return try JSONDecoder().decode([DeviceGrant].self, from: data)
    }

    /// Mints or rotates a per-device Cloudflare Access Service Token (`POST /grants/access-token`).
    public func provisionAccessToken() async throws -> AccessCredential {
        var req = URLRequest(url: try grantsURL("access-token"))
        req.httpMethod = "POST"
        let (data, http) = try await sendAuthorized(req)
        try check(http, data)
        let decoded = try JSONDecoder().decode(AccessCredential.self, from: data)
        guard decoded.isConfigured else { throw JMAPError.badResponse("empty access credential") }
        return decoded
    }

    /// Signs a device out: the server deletes its grant and every token of it.
    public func revoke(grantId: String) async throws {
        // A grant id from the server names one grant: never an empty path, a dot segment or anything to encode.
        guard !grantId.isEmpty, grantId != ".", grantId != "..",
              grantId.unicodeScalars.allSatisfy({ CharacterSet.unreservedASCII.contains($0) || $0 == ":" }) else {
            throw JMAPError.badResponse("grant id")
        }
        var req = URLRequest(url: try grantsURL(grantId))
        req.httpMethod = "DELETE"
        let (data, http) = try await sendAuthorized(req)
        guard http.statusCode == 204 || http.statusCode == 200 else { try check(http, data); return }
    }

    private func grantsURL(_ id: String) throws -> URL {
        guard !mailOnly else { throw JMAPError.badResponse("manage devices from your personal sign-in") }
        var c = URLComponents(url: sessionURL, resolvingAgainstBaseURL: false)!
        c.percentEncodedPath = "/grants/" + id
        c.query = nil
        return try Endpoints.check(c.url!.absoluteString, session: sessionURL)
    }

    private func send(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(req)
        } catch {
            throw JMAPError.wrapping(error)
        }
    }

    private func check(_ http: HTTPURLResponse, _ data: Data) throws {
        if http.statusCode == 401 || http.statusCode == 403 || AccessCredential.isAccessChallenge(http) {
            throw JMAPError.unauthorized
        }
        if http.statusCode == 429 || http.statusCode == 503 {
            throw JMAPError.busy(retryAfter: RetryAfter.seconds(http.value(forHTTPHeaderField: "Retry-After")))
        }
        guard http.statusCode == 200 else {
            let type = (try? JSONDecoder.jmap.decode(JSONValue.self, from: data))?["type"]?.string
            throw JMAPError.request(status: http.statusCode, type: type)
        }
    }
}

/// Plain words for every screen that shows a JMAP error (design.md "Feedback"): what happened, never the type's name.
extension JMAPError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .noConnection: "Couldn't reach the server."
        case .transport: "The connection to the server was lost."
        case .unauthorized: "Sign-in expired."
        case .busy: "The server is busy. Try again in a moment."
        case .request(let status, _) where status == 404: "The server doesn't offer this."
        case .request(let status, _) where status >= 500: "The server had a problem."
        case .request: "The server refused the request."
        case .method(let type, _) where type == "unknownMethod" || type == "unknownCapability" || type == "accountNotSupportedByMethod":
            "The server doesn't offer this."
        case .method(_, let description): description.map { "The server refused the change: \($0)" } ?? "The server refused the change."
        case .badResponse: "The server's answer couldn't be read."
        }
    }
}

extension TriageError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .noMailbox(let role): "This account has no \(role == "junk" ? "Spam" : role.capitalized) mailbox."
        }
    }
}
