import Foundation

/// Which new mail raises an alert on this device, per account (cf-mail-server `docs/extensions/apns.md`, "Levels").
/// The server decides which messages fit a level. `off` is the client's own: this device has no `PushDevice` there.
public enum AlertLevel: String, Sendable, Codable, CaseIterable, Identifiable {
    case off, codes, important, all

    public static let `default` = AlertLevel.important
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: "Off"
        case .codes: "Sign-in codes and links"
        case .important: "Important"
        case .all: "Everything"
        }
    }

    public var detail: String {
        switch self {
        case .off: "No alerts from this account on this device."
        case .codes: "Only sign-in codes and sign-in links."
        case .important: "Sign-in codes and links, people you write to, mail triage marks important, senders set to alert, and snoozed mail coming back."
        case .all: "Every new message, apart from senders set to quiet."
        }
    }
}

/// This device's APNs registration, the same for every account.
public struct PushToken: Sendable, Equatable, Codable {
    /// The APNs device token in lowercase hex.
    public var deviceToken: String
    public var bundleId: String
    /// `production` or `sandbox`: which APNs host the server sends through. A development-signed build gets a
    /// sandbox token.
    public var environment: String
    /// Shown in the server's device list.
    public var name: String
    public var route: String? = nil
    public var publicKey: String? = nil

    public init(deviceToken: Data, bundleId: String, environment: String, name: String) {
        self.deviceToken = deviceToken.map { String(format: "%02x", $0) }.joined()
        self.bundleId = bundleId
        self.environment = environment
        var name = name
        while name.utf8.count > 200 { name.removeLast() }
        self.name = name
    }
}

/// This device's `PushDevice` at an account's server.
public struct PushRegistration: Sendable, Equatable, Codable {
    public var id: String
    public var deviceToken: String
    public var alertLevel: AlertLevel
    /// Whether the server sends this device event alerts; nil where it doesn't offer them.
    public var eventAlerts: Bool?
}

public enum PushDeviceError: Error, Equatable, Sendable {
    /// The server doesn't advertise `Capability.apns`.
    case unsupported
    /// `PushDevice/set` refused the change, such as `invalidProperties` for a bundle id the server doesn't allow.
    case refused(type: String, description: String?)

    public var message: String {
        switch self {
        case .unsupported: "This server doesn't send notifications."
        case .refused("invalidProperties", _): "The server doesn't accept this app for notifications. Check Settings → Mailbox → Notification Apps in your personal account."
        case .refused(let t, let d): "The server refused the notification setting (\(d ?? t))."
        }
    }
}

extension MetaKey {
    static let pushDevice = "push.device"
    /// A token being registered: written before `PushDevice/set`, so a registration the app quit before saving is
    /// still found and removed.
    static let pushAttempt = "push.attempt"
}

extension AccountContext {
    /// Whether the account's server can send this device alerts: it advertises `Capability.apns`, and `enabled`
    /// once its APNs key is set. Nil while the session is unknown.
    public func pushAvailability() async -> (supported: Bool, enabled: Bool)? {
        guard let session = try? await client.sessionIfNeeded() else { return nil }
        guard session.mailAccountHas(Capability.apns) else { return (false, false) }
        return Self.pushAvailability(session, mode: CourierBuild.pushMode, environment: CourierBuild.pushEnvironment)
    }

    static func pushAvailability(_ session: JMAPSession, mode: String, environment: String?) -> (supported: Bool, enabled: Bool) {
        guard let cap = session.selectedAccount?.accountCapabilities[Capability.apns] else { return (false, false) }
        // Older direct servers have only enabled. A release build requires encrypted delivery.
        if mode == "relay" {
            return (cap["encrypted"]?.bool == true && cap["relay"] != nil,
                    environment == "production" && cap["relay"]?.bool == true && cap["encrypted"]?.bool == true)
        }
        if mode == "direct" {
            return (cap["encrypted"]?.bool == true, environment != nil && cap["direct"]?.bool == true && cap["encrypted"]?.bool == true)
        }
        return (true, cap["enabled"]?.bool ?? false)
    }

    /// Whether the account's server sends event alerts (`Capability.calendar` with `eventAlerts`). Nil while the
    /// session is unknown.
    public func offersEventAlerts() async -> Bool? {
        guard let session = try? await client.sessionIfNeeded() else { return nil }
        return Self.offersEventAlerts(session)
    }

    static func offersEventAlerts(_ session: JMAPSession) -> Bool {
        guard session.mailAccountHas(Capability.calendar), let id = session.mailAccountId else { return false }
        return session.accounts[id]?.accountCapabilities[Capability.calendar]?["eventAlerts"]?.bool ?? false
    }

    /// The registration the account last made for this device, as saved after the server answered.
    public nonisolated func pushRegistration() throws -> PushRegistration? {
        try mail.read { db in
            try db.meta(MetaKey.pushDevice).flatMap { try? JSONDecoder.jmap.decode(PushRegistration.self, from: Data($0.utf8)) }
        }
    }

    /// Whether the server still has the `PushDevice` `id`.
    public func hasPushDevice(_ id: String) async throws -> Bool {
        var b = RequestBuilder()
        let get = b.add("PushDevice/get", ["accountId": .string(try await client.accountId()), "ids": .strings([id]), "properties": ["id"]])
        return try await client.call(b).result(get)["list"]?.array?.isEmpty == false
    }

    /// Makes this device's `PushDevice` at the server match `level`: creates it, changes its level, or destroys it
    /// for `.off`. A device token that changed replaces the old registration, and a registration lost with the local
    /// cache is found again by its token, so the server never keeps two for one device. With no token yet (the user
    /// hasn't allowed notifications) only `.off` does anything. `eventAlerts` is sent only to a server that offers
    /// them. Returns the registration the server now has.
    @discardableResult
    public func registerPush(_ token: PushToken?, level: AlertLevel, eventAlerts: Bool = true) async throws -> PushRegistration? {
        let session = try await client.sessionIfNeeded()
        guard session.mailAccountHas(Capability.apns) else { throw PushDeviceError.unsupported }
        let secure = session.selectedAccount?.accountCapabilities[Capability.apns]?["encrypted"]?.bool == true
        if level != .off, let token {
            if let route = token.route {
                guard secure, ["relay", "direct"].contains(route), token.publicKey != nil,
                      route == "direct" || Self.pushAvailability(session, mode: route, environment: token.environment).enabled else {
                    throw PushDeviceError.unsupported
                }
            } else if secure || session.isShared { throw PushDeviceError.unsupported }
        }
        let events: Bool? = Self.offersEventAlerts(session) ? eventAlerts : nil
        // The server account is on record before a registration exists, so the extension's list can name this
        // account even before its first sync finishes.
        try? await recordServerAccount()
        // Nothing to register until APNs gives a token; what was saved still holds.
        if token == nil, level != .off { return try pushRegistration() }
        for attempt in 0..<2 {
            let account = JSONValue.string(try await client.accountId())
            var b = RequestBuilder()
            let get = b.add("PushDevice/get", ["accountId": account, "ids": .null, "properties": .strings(["id", "deviceToken", "alertLevel", "name"] + (events == nil ? [] : ["eventAlerts"]) + (secure ? ["route", "publicKey"] : []))])
            let devices = try await client.call(b).result(get)["list"]?.array ?? []
            func id(of hex: String?) -> String? {
                guard let hex else { return nil }
                return devices.first { $0["deviceToken"]?.string?.lowercased() == hex }?["id"]?.string
            }
            let saved = try pushRegistration()
            // Every token a create was tried for and not confirmed, comma-separated: one the app quit before saving
            // stays found across token changes until a set that destroys it succeeds.
            let attempted = (try mail.read { try $0.meta(MetaKey.pushAttempt) })?.split(separator: ",").map(String.init) ?? []
            let mine = level == .off ? nil : id(of: token?.deviceToken)
            var destroy: [String] = []
            // Registrations of a token APNs has since replaced, or every one of this device's when turning off.
            for old in ([saved?.deviceToken, level == .off ? token?.deviceToken : nil].compactMap { $0 } + attempted)
            where old != token?.deviceToken || level == .off {
                if let id = id(of: old), !destroy.contains(id) { destroy.append(id) }
            }
            var args: [String: JSONValue] = ["accountId": account]
            var next: PushRegistration?
            if level == .off {
            } else if let token {
                let current = devices.first { $0["id"]?.string == mine }
                if let mine {
                    // The server's default is true, so a missing value is on.
                    let eventsChanged = events.map { (current?["eventAlerts"]?.bool ?? true) != $0 } ?? false
                    let keyChanged = secure && (current?["publicKey"]?.string != token.publicKey || current?["route"]?.string != token.route)
                    if keyChanged || current?["alertLevel"]?.string != level.rawValue || current?["name"]?.string != token.name || eventsChanged {
                        var patch: [String: JSONValue] = ["alertLevel": .string(level.rawValue), "name": .string(token.name)]
                        if let key = token.publicKey, let route = token.route {
                            patch["publicKey"] = .string(key)
                            patch["route"] = .string(route)
                        }
                        if let events { patch["eventAlerts"] = .bool(events) }
                        args["update"] = [mine: .object(patch)]
                    }
                    next = PushRegistration(id: mine, deviceToken: token.deviceToken, alertLevel: level, eventAlerts: events)
                } else {
                    var create: [String: JSONValue] = [
                        "deviceToken": .string(token.deviceToken), "bundleId": .string(token.bundleId),
                        "environment": .string(token.environment), "name": .string(token.name),
                        "alertLevel": .string(level.rawValue),
                    ]
                    if let key = token.publicKey, let route = token.route {
                        create["publicKey"] = .string(key)
                        create["route"] = .string(route)
                    }
                    if let events { create["eventAlerts"] = .bool(events) }
                    args["create"] = ["d": .object(create)]
                }
            }
            if !destroy.isEmpty { args["destroy"] = .strings(destroy) }
            if args["create"] != nil, let token, !attempted.contains(token.deviceToken) {
                try mail.write { try $0.setMeta(MetaKey.pushAttempt, (attempted + [token.deviceToken]).joined(separator: ",")) }
            }
            if args.count > 1 {
                var s = RequestBuilder()
                let set = s.add("PushDevice/set", args)
                let result = try await client.call(s).result(set)
                // A destroy that finds nothing is done already.
                let refusals = ["notCreated", "notUpdated"].compactMap { result[$0]?.object?.values.first }
                    + (result["notDestroyed"]?.object?.values.filter { $0["type"]?.string != "notFound" } ?? [])
                if let refusal = refusals.first {
                    let type = refusal["type"]?.string ?? "unknown"
                    // Another copy of the app registered or removed the same token in between: read again.
                    if attempt == 0, type == "alreadyExists" || type == "notFound" { continue }
                    throw PushDeviceError.refused(type: type, description: refusal["description"]?.string)
                }
                if let created = result["created"]?["d"]?["id"]?.string, let token {
                    next = PushRegistration(id: created, deviceToken: token.deviceToken, alertLevel: level, eventAlerts: events)
                }
            }
            let text = try next.map { String(decoding: try JSONEncoder.jmap.encode($0), as: UTF8.self) }
            try mail.write { db in
                try db.setMeta(MetaKey.pushDevice, text)
                try db.setMeta(MetaKey.pushAttempt, nil)
            }
            return next
        }
        throw PushDeviceError.refused(type: "conflict", description: "another copy of the app kept changing it")
    }
}
