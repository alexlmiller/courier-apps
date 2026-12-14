import Foundation

/// Action the server takes on the local copy after a routing rule forwards a message (or immediately
/// when `forwardTo` is nil).
public enum RoutingDispose: String, Sendable, Codable, CaseIterable, Identifiable {
    case trash
    case archive
    case keep

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .trash: "Move to Trash"
        case .archive: "Archive"
        case .keep: "Keep in Inbox"
        }
    }
}

/// A server-side inbound routing rule stored in JMAP Setting `server.routingRules`
/// (cf-mail-server `src/account/routing.ts`). Evaluated at ingest after triage; when `onlyNewsletters`
/// is true (the default), login links, sign-in codes, receipts, and high-importance mail are never
/// forwarded or disposed.
public struct RoutingRule: Sendable, Codable, Hashable, Identifiable {
    public static let settingKey = "server.routingRules"

    public var id: String
    public var name: String
    public var enabled: Bool
    public var from: [String]?
    public var to: [String]?
    public var categories: [String]?
    public var excludeFrom: [String]?
    public var onlyNewsletters: Bool?
    public var forwardTo: String?
    public var dispose: RoutingDispose

    public init(
        id: String = "rule-\(UUID().uuidString.prefix(8).lowercased())",
        name: String,
        enabled: Bool = true,
        from: [String]? = nil,
        to: [String]? = nil,
        categories: [String]? = nil,
        excludeFrom: [String]? = nil,
        onlyNewsletters: Bool? = true,
        forwardTo: String? = nil,
        dispose: RoutingDispose = .keep
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.from = from?.isEmpty == true ? nil : from
        self.to = to?.isEmpty == true ? nil : to
        self.categories = categories?.isEmpty == true ? nil : categories
        self.excludeFrom = excludeFrom?.isEmpty == true ? nil : excludeFrom
        self.onlyNewsletters = onlyNewsletters
        self.forwardTo = forwardTo?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true ? nil : forwardTo
        self.dispose = dispose
    }

    public var protectsLoginAndImportant: Bool { onlyNewsletters ?? true }

    public var hasCriteria: Bool {
        !(from ?? []).isEmpty || !(to ?? []).isEmpty || !(categories ?? []).isEmpty
    }

    /// Parses a comma/newline-separated list of addresses or `@domains` into normalized lowercased tokens.
    public static func parsePatterns(_ raw: String) -> [String] {
        raw.split { $0 == "," || $0 == "\n" || $0 == ";" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    /// Validates an address or `@domain` pattern against the server's `PATTERN` check.
    public static func isValidPattern(_ s: String) -> Bool {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.wholeMatch(
            of: /(?:@[a-z0-9-]{1,63}(?:\.[a-z0-9-]{1,63})+|[a-z0-9._%+-]{1,64}@[a-z0-9-]{1,63}(?:\.[a-z0-9-]{1,63})+)/
        ) != nil
    }
}

extension AccountContext {
    /// Reads the server's `server.routingRules` Setting. Returns empty array if unset.
    public func routingRules() async throws -> [RoutingRule] {
        try await fetchRoutingRulesWithId().rules
    }

    private func fetchRoutingRulesWithId() async throws -> (id: String?, rules: [RoutingRule], state: String) {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.settings) else {
            throw ServerSettingsError.unsupported
        }
        let account = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let q = b.add("Setting/query", ["accountId": account, "filter": ["key": .string(RoutingRule.settingKey)]])
        let g = b.add("Setting/get", ["accountId": account, "#ids": q.ref("/ids"), "properties": ["id", "key", "value"]])
        let r = try await client.call(b)
        _ = try r.result(q)
        let get = try r.result(g)
        guard let state = get["state"]?.string, let list = get["list"]?.array else {
            throw JMAPError.badResponse("missing routing settings")
        }
        for item in list where item["key"]?.string == RoutingRule.settingKey {
            guard let id = item["id"]?.string, let val = item["value"] else {
                throw JMAPError.badResponse("invalid routing setting")
            }
            let data = try JSONEncoder.jmap.encode(val)
            let decoded = try JSONDecoder.jmap.decode([RoutingRule].self, from: data)
            guard Set(decoded.map(\.id)).count == decoded.count else { throw JMAPError.badResponse("duplicate routing rule") }
            return (id, decoded, state)
        }
        return (nil, [], state)
    }

    /// Saves `rules` to the server's `server.routingRules` Setting.
    @discardableResult
    public func saveRoutingRules(_ rules: [RoutingRule], replacing previous: [RoutingRule]? = nil) async throws -> [RoutingRule] {
        let encoded = try JSONDecoder.jmap.decode(JSONValue.self, from: try JSONEncoder.jmap.encode(rules))
        for attempt in 0..<2 {
            let current = try await fetchRoutingRulesWithId()
            let account = JSONValue.string(try await client.accountId())
            if let previous, previous != current.rules {
                throw ServerSettingsError.refused(type: "conflict", description: "Routing rules changed on another device. Reload before editing.")
            }
            var args: [String: JSONValue] = ["accountId": account, "ifInState": .string(current.state)]
            if let id = current.id {
                args["update"] = [id: ["value": encoded]]
            } else {
                args["create"] = ["r": ["key": .string(RoutingRule.settingKey), "value": encoded]]
            }
            var b = RequestBuilder()
            let set = b.add("Setting/set", args)
            let res: JSONValue
            do {
                res = try await client.call(b).result(set)
            } catch JMAPError.method(type: "stateMismatch", _) where attempt == 0 { continue }
            let failed = (res["notCreated"]?.object ?? [:]).values.first
                ?? (res["notUpdated"]?.object ?? [:]).values.first
            if let failed {
                let type = failed["type"]?.string ?? "error"
                if attempt == 0, type == "notFound" || type == "alreadyExists" { continue }
                throw ServerSettingsError.refused(type: type, description: failed["description"]?.string)
            }
            guard current.id.map({ res["updated"]?[$0] != nil }) ?? (res["created"]?["r"]?["id"]?.string != nil) else {
                throw JMAPError.badResponse("unconfirmed routing update")
            }
            return rules
        }
        throw ServerSettingsError.refused(type: "conflict", description: "Reload before editing.")
    }
}
