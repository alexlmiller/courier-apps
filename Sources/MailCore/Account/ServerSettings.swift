import Foundation
import GRDB

/// The account's configuration that the server keeps as reserved Settings, so it changes without a deploy
/// (cf-mail-server `docs/extensions/settings.md`, "Server keys"): the addresses it sends as and the app bundle ids
/// that may register for push. Read and written live, as the device list is: it is the server's configuration, not
/// mail, so it has no local copy and no outbox.
public struct ServerSettings: Sendable, Equatable {
    public static let sendAsKey = "server.sendAs"
    public static let bundleIdsKey = "server.apnsBundleIds"
    public static let keys = [sendAsKey, bundleIdsKey]
    public static let maxSendAs = 50
    public static let maxBundleIds = 20

    /// The addresses the account may send as, the primary first. Nil while the key doesn't exist: the server then
    /// uses its deploy default, which it doesn't publish.
    public var sendAs: [String]?
    /// The bundle ids a push device may register. Nil while the key doesn't exist (the deploy default); empty
    /// allows any well-formed id.
    public var bundleIds: [String]?
    /// Each key's `Setting` id, for an update or a destroy.
    var settingIds: [String: String] = [:]

    public init(sendAs: [String]? = nil, bundleIds: [String]? = nil) {
        self.sendAs = sendAs
        self.bundleIds = bundleIds
    }

    public func value(_ key: String) -> [String]? { key == Self.sendAsKey ? sendAs : bundleIds }

    mutating func set(_ key: String, _ value: [String]?) {
        if key == Self.sendAsKey { sendAs = value } else { bundleIds = value }
    }

    // The server's own checks (cf-mail-server `src/account/config.ts`), so a bad entry is caught as it is typed.

    /// A typed address as the server stores it, lowercased, or nil if the server would refuse it.
    public static func address(_ typed: String) -> String? {
        let a = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return a.wholeMatch(of: /[a-z0-9._%+-]{1,64}@[a-z0-9-]{1,63}(?:\.[a-z0-9-]{1,63})+/) != nil ? a : nil
    }

    /// A typed reverse-DNS bundle id, or nil if the server would refuse it.
    public static func bundleId(_ typed: String) -> String? {
        let b = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return b.wholeMatch(of: /[A-Za-z0-9-]{1,63}(?:\.[A-Za-z0-9-]{1,63}){1,10}/) != nil ? b : nil
    }
}

public enum ServerSettingsError: Error, Equatable, Sendable {
    /// The server doesn't advertise `Capability.settings`.
    case unsupported
    /// `Setting/set` refused the change: `forbidden` for an agent's sign-in, `invalidProperties` for a value the
    /// server's checks refuse.
    case refused(type: String, description: String?)

    /// What the settings screen says.
    public var message: String {
        switch self {
        case .unsupported: "This server doesn't keep its settings in sync."
        case .refused("forbidden", _): "This sign-in can't change the server's settings."
        case .refused(_, let d?): "The server refused the change: \(d)."
        case .refused(let t, nil): "The server refused the change (\(t))."
        }
    }
}

extension AccountContext {
    /// The server keys as the server has them now. Throws `ServerSettingsError.unsupported` on a server without
    /// settings.
    public func serverSettings() async throws -> ServerSettings {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.settings) else { throw ServerSettingsError.unsupported }
        let account = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        var gets: [(key: String, query: CallRef, ref: CallRef)] = []
        for key in ServerSettings.keys {
            let q = b.add("Setting/query", ["accountId": account, "filter": ["key": .string(key)]])
            gets.append((key, q, b.add("Setting/get", ["accountId": account, "#ids": q.ref("/ids"), "properties": ["id", "key", "value"]])))
        }
        let r = try await client.call(b)
        var out = ServerSettings()
        for (key, query, ref) in gets {
            // The query's own error, not the reference failure it leaves the get with.
            _ = try r.result(query)
            for s in try r.result(ref)["list"]?.array ?? [] where s["key"]?.string == key {
                out.settingIds[key] = s["id"]?.string
                out.set(key, s["value"]?.array?.compactMap(\.string) ?? [])
            }
        }
        // The primary address orders the identities, so new mail goes out from it. The server's Identity/get does not
        // say which it is.
        let primary = out.sendAs?.first
        let changed = try mail.write { db in
            guard try db.meta(Database.primaryIdentityKey) != primary else { return false }
            try db.setMeta(Database.primaryIdentityKey, primary)
            return true
        }
        if changed { emit(.identitiesChanged) }
        return out
    }

    /// Saves one server key: creates it, replaces its value, or, for nil, destroys it so the server goes back to its
    /// deploy default. Returns the settings as the server then has them. A new send-as address gets an `Identity`
    /// at the server, which the sync this starts brings here.
    @discardableResult
    public func saveServerSetting(_ key: String, _ value: [String]?) async throws -> ServerSettings {
        precondition(ServerSettings.keys.contains(key))
        // The id is read first so the change goes to the key as it is now; another device creating or destroying it
        // in between costs one more round.
        for attempt in 0..<2 {
            let current = try await serverSettings()
            let account = JSONValue.string(try await client.accountId())
            var args: [String: JSONValue] = ["accountId": account]
            switch (current.settingIds[key], value) {
            case (nil, nil): return current
            case (let id?, nil): args["destroy"] = [.string(id)]
            case (let id?, let v?): args["update"] = [id: ["value": .strings(v)]]
            case (nil, let v?): args["create"] = ["k": ["key": .string(key), "value": .strings(v)]]
            }
            var b = RequestBuilder()
            let set = b.add("Setting/set", args)
            let result = try await client.call(b).result(set)
            let refusal = ["notCreated", "notUpdated", "notDestroyed"].lazy.compactMap { result[$0]?.object?.values.first }.first
            if let refusal {
                let type = refusal["type"]?.string ?? "unknown"
                if attempt == 0, type == "alreadyExists" || type == "notFound" { continue }
                throw ServerSettingsError.refused(type: type, description: refusal["description"]?.string)
            }
            if key == ServerSettings.sendAsKey { requestSync() }
            return try await serverSettings()
        }
        throw ServerSettingsError.refused(type: "conflict", description: "another device kept changing it")
    }
}
