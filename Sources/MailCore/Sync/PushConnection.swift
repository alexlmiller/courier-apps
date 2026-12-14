import Foundation

/// RFC 8887 push over the JMAP WebSocket. Every `StateChange` triggers a delta sync. The connection
/// reconnects with backoff; a reconnect also syncs, since changes may have been missed meanwhile.
/// A 401 on the upgrade or a close with 1008 (policy violation) means the server refused the token. An OAuth
/// token is refreshed once and the socket reconnects at once. If there is nothing to refresh with, or the
/// refreshed token is refused too, the grant is gone: the connection syncs once, which surfaces the sign-in
/// error over HTTP, and waits for `reconnectNow()` instead of retrying.
actor PushConnection {
    enum State: Sendable, Equatable { case connecting, connected, waiting, revoked }

    let client: JMAPClient
    /// Called for every change; true when it may include the calendar (a calendar type changed, or a reconnect).
    let onChange: @Sendable (Bool) async -> Void
    /// Called when a change names `PushDevice`: the server may have destroyed this device's registration.
    let onPushDevice: (@Sendable () async -> Void)?
    /// Called when a change names `Setting`: synced splits (`courier.lanes`) may have changed on another device.
    let onSetting: (@Sendable () async -> Void)?
    /// Called when a change names `MarketingDigest`: a new daily recap arrived or was dismissed.
    let onMarketingDigest: (@Sendable () async -> Void)?
    let urlSession = URLSessionTransport.ephemeral()
    private(set) var state: State = .waiting
    private var socket: URLSessionWebSocketTask?
    private var loop: Task<Void, Never>?
    private var delay: Duration = .seconds(1)
    private var wake: CheckedContinuation<Void, Never>?
    /// The backoff timer of the current wait. Cancelled whenever the wait ends another way, so an old
    /// timer can never end a later wait (a revoked one included).
    private var timer: Task<Void, Never>?
    private var stopped = false
    /// The last token was a fresh refresh: a refusal now means the grant is gone, not that the token expired.
    private var refreshedLast = false
    /// `reconnectNow()` came while no wait was open (during a callback): the next wait returns at once.
    private var wakePending = false
    /// How long a connection must stay up, without a frame, to count as working.
    static let settled: Duration = .seconds(60)

    init(client: JMAPClient,
         onPushDevice: (@Sendable () async -> Void)? = nil,
         onSetting: (@Sendable () async -> Void)? = nil,
         onMarketingDigest: (@Sendable () async -> Void)? = nil,
         onChange: @escaping @Sendable (Bool) async -> Void) {
        self.onPushDevice = onPushDevice
        self.onSetting = onSetting
        self.onMarketingDigest = onMarketingDigest
        self.client = client
        self.onChange = onChange
    }

    func start() {
        guard loop == nil, !stopped else { return }
        loop = Task { await self.run() }
    }

    func stop() {
        stopped = true
        loop?.cancel()
        loop = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        urlSession.invalidateAndCancel()
        resumeWake()
    }

    /// Ends the backoff wait (or a revoked one) and connects again at once. A connected socket is left
    /// alone: a network change that kept the connection must not tear it down.
    func reconnectNow() {
        guard state != .connected && state != .connecting else { return }
        delay = .seconds(1)
        if wake == nil { wakePending = true }
        resumeWake()
    }

    /// Waits until `resumeWake()`, or `after` passes. Returns at once once stopped, so `stop()` during
    /// a callback never leaves a continuation behind.
    private func suspend(after: Duration?) async {
        guard !stopped, !Task.isCancelled else { return }
        if wakePending { wakePending = false; return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            wake = c
            if let after {
                timer = Task { [weak self] in
                    try? await Task.sleep(for: after)
                    if !Task.isCancelled { await self?.resumeWake() }
                }
            }
        }
    }

    private func run() async {
        while !Task.isCancelled {
            state = .connecting
            wakePending = false
            var token: String?
            // A server can accept the upgrade and close at once: only a frame, or a connection that stays up,
            // resets the backoff and the refresh.
            var working = false
            var connectedAt: ContinuousClock.Instant?
            // The session request was refused after its own refresh: the grant is gone, as with a 1008.
            var unauthorized = false
            do {
                let accountId = try await client.accountId()
                guard let (ws, t) = try await client.webSocketTask(session: urlSession) else {
                    state = .waiting
                    return // The server has no WebSocket; the 60 s poll covers it.
                }
                token = t
                socket = ws
                ws.resume()
                let enable: JSONValue = ["@type": "WebSocketPushEnable", "dataTypes": nil]
                try await ws.send(.string(String(decoding: try JSONEncoder.jmap.encode(enable), as: UTF8.self)))
                state = .connected
                connectedAt = .now
                await catchUp()
                var awaitingSubscription = true
                while !Task.isCancelled {
                    let message = try await ws.receive()
                    let data: Data
                    switch message {
                    case .string(let s): data = Data(s.utf8)
                    case .data(let d): data = d
                    @unknown default: continue
                    }
                    guard let v = try? JSONDecoder.jmap.decode(JSONValue.self, from: data), v["@type"]?.string != nil else { continue }
                    working = true
                    // Sending Enable can finish before the server processes it. Its first
                    // StateChange closes that gap, even if it names only personal mail.
                    await receive(v, accountId: accountId, firstChange: awaitingSubscription)
                    if v["@type"]?.string == "StateChange", v["changed"]?.object != nil {
                        awaitingSubscription = false
                    }
                }
            } catch JMAPError.unauthorized {
                unauthorized = true
            } catch {
                // Fall through to the backoff below.
            }
            if working || connectedAt.map({ ContinuousClock.now - $0 >= Self.settled }) == true {
                delay = .seconds(1)
                refreshedLast = false
            }
            let refused = socket?.closeCode == .policyViolation || (socket?.response as? HTTPURLResponse)?.statusCode == 401
            socket = nil
            if Task.isCancelled { break }
            let outcome = unauthorized ? .revoked : refused ? await Self.afterRefusal(token: token, credentials: client.credentials, refreshedLast: refreshedLast) : .none
            refreshedLast = outcome == .refreshed
            if outcome == .refreshed { continue }
            let revoked = outcome == .revoked
            state = revoked ? .revoked : .waiting
            if revoked {
                await onChange(true)
                await suspend(after: nil)
                continue
            }
            let wait = delay
            delay = min(delay * 2, .seconds(60))
            await suspend(after: wait)
        }
    }

    func catchUp() async {
        guard !stopped else { return }
        await client.wakeShares()
        if !stopped { await onChange(true) }
    }

    private static let mailTypes: Set<String> = ["Email", "Mailbox", "Thread", "Identity", "EmailSubmission", "Collaboration", "Activity"]

    /// A single frame can change several mailboxes. Only the primary account drives the
    /// login's calendar, settings, digest and registered device callbacks.
    func receive(_ frame: JSONValue, accountId: String, firstChange: Bool = false) async {
        guard !stopped, frame["@type"]?.string == "StateChange", let changed = frame["changed"]?.object else { return }
        let shares = Set(changed.compactMap { id, changes in
            id != accountId && changes.object?.keys.contains(where: Self.mailTypes.contains) == true ? id : nil
        })
        if firstChange { await client.wakeShares() }
        else if !shares.isEmpty { await client.wakeShares(shares) }
        guard !stopped, let personal = changed[accountId] else { return }
        let v: JSONValue = ["changed": .object([accountId: personal])]
        if Self.mentions(v, "PushDevice") { await onPushDevice?() }
        if Self.mentions(v, "Setting") { await onSetting?() }
        if Self.mentions(v, "MarketingDigest") { await onMarketingDigest?() }
        if Self.mentionsSyncable(v) { await onChange(Self.mentionsCalendar(v)) }
    }

    enum Refusal: Equatable { case none, refreshed, revoked }

    /// What a refused token means: refreshed (reconnect at once), revoked (wait for `reconnectNow()`), or none: the
    /// refresh failed for a reason that says nothing about the grant (offline, a busy or failing server), so the
    /// socket backs off and tries again.
    static func afterRefusal(token: String?, credentials: Credentials, refreshedLast: Bool) async -> Refusal {
        guard !refreshedLast, let token else { return .revoked }
        do {
            guard let fresh = try await credentials.afterUnauthorized(token), fresh != token else { return .revoked }
            return .refreshed
        } catch JMAPError.unauthorized {
            return .revoked
        } catch {
            return .none
        }
    }

    private func resumeWake() {
        timer?.cancel()
        timer = nil
        wake?.resume()
        wake = nil
    }

    /// `changed` maps account ids to the types that changed (RFC 8620 section 7.1).
    static func mentions(_ v: JSONValue, _ type: String) -> Bool {
        v["changed"]?.object?.values.contains { $0.object?[type] != nil } ?? false
    }

    static func mentionsCalendar(_ v: JSONValue) -> Bool {
        guard let accounts = v["changed"]?.object else { return false }
        return accounts.values.contains {
            ($0.object?.keys).map { $0.contains("Calendar") || $0.contains("CalendarEvent") || $0.contains("CalendarFeed") } ?? false
        }
    }

    /// True when a `StateChange` names at least one type beyond the dedicated setting/device/digest callbacks,
    /// so setting-only pushes don't kick off a redundant mail delta sync.
    static func mentionsSyncable(_ v: JSONValue) -> Bool {
        guard let accounts = v["changed"]?.object else { return false }
        let handledSeparately: Set<String> = ["PushDevice", "Setting", "MarketingDigest"]
        return accounts.values.contains { account in
            guard let keys = account.object?.keys else { return false }
            return keys.contains { !handledSeparately.contains($0) }
        }
    }
}
