import Foundation
import GRDB

/// A saved action the user runs on a conversation in one tap, such as forwarding a receipt to an expenses address
/// from a chosen identity (design.md "Quick actions"). Stored per account, since its identity belongs to one.
public struct QuickAction: Sendable, Hashable, Identifiable, Codable {
    public enum Kind: String, Sendable, Codable, CaseIterable {
        /// Forwards the newest message, with its files, to `to`.
        case forward
        /// Replies to the newest message with `text`.
        case reply
    }

    public var id: String
    public var name: String
    public var kind: Kind
    /// Who a forward goes to. Unused by a reply.
    public var to: [EmailAddress]
    /// The identity it is sent from. Nil: the one the message was addressed to, as for a reply typed by hand.
    public var identityId: String?
    /// A forward's note above the forwarded message, or a reply's text.
    public var text: String
    /// Opens the message in the composer instead of sending it.
    public var review: Bool
    /// Marks the conversation done once the message is sent.
    public var thenDone: Bool

    public init(id: String = UUID().uuidString.lowercased(), name: String = "", kind: Kind = .forward, to: [EmailAddress] = [],
                identityId: String? = nil, text: String = "", review: Bool = false, thenDone: Bool = true) {
        self.id = id
        self.name = name
        self.kind = kind
        self.to = to
        self.identityId = identityId
        self.text = text
        self.review = review
        self.thenDone = thenDone
    }

    /// Complete enough to run: a name, and a recipient for a forward.
    /// A forward's recipients must each read as one plain address, as the editor now requires: one saved before that
    /// check, whose name passes for another address, never runs.
    public var isRunnable: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && (kind == .reply || (!to.isEmpty && to.allSatisfy(\.namesItsAddress)))
    }
}

/// Syncs Courier's quick actions (`[QuickAction]`) across Mac and iPhone via the server's JMAP
/// `Setting` object under key `"courier.quickActions"` (cf-mail-server `docs/extensions/settings.md`).
public enum QuickActionsSync {
    public static let settingKey = "courier.quickActions"
}

extension MetaKey {
    static let quickActions = "quick_actions"
    /// Set in the same transaction as a local edit of quick actions, cleared once the server has that edit:
    /// until then the local list wins over the server's, and each sync sends it again.
    static let quickActionsPending = "quick_actions.pending"
}

extension Database {
    /// The account's quick actions, in the order the user keeps them.
    public func quickActions() throws -> [QuickAction] {
        guard let text = try meta(MetaKey.quickActions) else { return [] }
        return (try? JSONDecoder.jmap.decode([QuickAction].self, from: Data(text.utf8))) ?? []
    }
}

extension AccountContext {
    /// Replaces the account's quick actions locally and, when `sync` is true (default), pushes them to
    /// the server's `Setting` `"courier.quickActions"` so every client stays in sync.
    public func setQuickActions(_ actions: [QuickAction], sync: Bool = true) throws {
        let sync = sync && !isSample
        let text = String(decoding: try JSONEncoder.jmap.encode(actions), as: UTF8.self)
        try mail.write { db in
            try db.setMeta(MetaKey.quickActions, text)
            if sync { try db.setMeta(MetaKey.quickActionsPending, "1") }
        }
        emit(.quickActionsChanged)
        if sync {
            Task { await self.pushQuickActionsToServer(actions) }
        }
    }

    /// Pulls `courier.quickActions` from the server if supported. Applies the remote list locally, or
    /// seeds the server with existing non-empty local quick actions when the server has none yet.
    public func syncQuickActionsFromServer() async {
        guard !closed else { return }
        guard (try? await client.sessionIfNeeded().mailAccountHas(Capability.settings)) == true else { return }
        guard let account = try? await client.accountId() else { return }
        // A local edit the server doesn't have yet goes out first, and the server's copy doesn't overwrite it.
        guard let before = try? mail.read({ try SettingSnapshot($0, key: MetaKey.quickActions, pending: MetaKey.quickActionsPending) }) else { return }
        if before.pending {
            if let local = try? mail.read({ try $0.quickActions() }) {
                await pushQuickActionsToServer(local)
            }
            return
        }
        var b = RequestBuilder()
        let q = b.add("Setting/query", ["accountId": .string(account), "filter": ["key": .string(QuickActionsSync.settingKey)]])
        let g = b.add("Setting/get", ["accountId": .string(account), "#ids": q.ref("/ids"), "properties": ["id", "key", "value"]])
        guard let resp = try? await client.call(b),
              let list = try? resp.result(g)["list"]?.array, !closed else { return }

        if let entry = list.first(where: { $0["key"]?.string == QuickActionsSync.settingKey }) {
            guard let value = entry["value"], let raw = try? JSONEncoder.jmap.encode(value),
                  let decoded = try? JSONDecoder.jmap.decode([QuickAction].self, from: raw),
                  decoded != (try? mail.read { try $0.quickActions() }) else { return }
            if (try? mail.write({ try before.apply(raw, to: $0) })) == true { emit(.quickActionsChanged) }
            return
        }

        // No remote quick actions yet: if this device has local quick actions, seed the server so other devices match.
        // An empty client doesn't seed `[]`, so it won't clobber another device that hasn't uploaded its local actions yet.
        if let text = before.text, (try? mail.read { try $0.meta(MetaKey.quickActions) }) == text,
           let local = try? JSONDecoder.jmap.decode([QuickAction].self, from: Data(text.utf8)), !local.isEmpty {
            await pushQuickActionsToServer(local)
        }
    }

    /// Writes `actions` to the server's `Setting` `"courier.quickActions"`. Best-effort: offline edits stay
    /// local and sync on the next save or reconnect.
    @discardableResult
    public func pushQuickActionsToServer(_ actions: [QuickAction]) async -> Bool {
        let landed = await sendQuickActions(actions)
        if landed {
            // Only clear pending when what landed still matches what is stored (compared as values, not JSON text).
            try? mail.write { db in
                let stored = try db.meta(MetaKey.quickActions).flatMap { try? JSONDecoder.jmap.decode([QuickAction].self, from: Data($0.utf8)) }
                if stored == actions { try db.setMeta(MetaKey.quickActionsPending, nil) }
            }
        }
        return landed
    }

    /// One `Setting/set` of quick actions; true once the server has them.
    private func sendQuickActions(_ actions: [QuickAction]) async -> Bool {
        guard !closed else { return false }
        guard (try? await client.sessionIfNeeded().mailAccountHas(Capability.settings)) == true else { return false }
        guard let account = try? await client.accountId() else { return false }
        guard let encoded = try? JSONEncoder.jmap.encode(actions),
              let jsonValue = try? JSONDecoder.jmap.decode(JSONValue.self, from: encoded) else { return false }

        for attempt in 0..<2 {
            var qB = RequestBuilder()
            let q = qB.add("Setting/query", ["accountId": .string(account), "filter": ["key": .string(QuickActionsSync.settingKey)]])
            guard let qResp = try? await client.call(qB),
                  let ids = try? qResp.result(q)["ids"]?.array?.compactMap(\.string) else { return false }

            var args: [String: JSONValue] = ["accountId": .string(account)]
            if let existingId = ids.first {
                args["update"] = [existingId: ["value": jsonValue]]
            } else {
                args["create"] = ["quickActions": ["key": .string(QuickActionsSync.settingKey), "value": jsonValue]]
            }
            var sB = RequestBuilder()
            let set = sB.add("Setting/set", args)
            guard let sResp = try? await client.call(sB),
                  let result = try? sResp.result(set) else { return false }
            let refusal = ["notCreated", "notUpdated"].lazy.compactMap { result[$0]?.object?.values.first }.first
            if let refusal {
                let type = refusal["type"]?.string ?? ""
                if attempt == 0, type == "alreadyExists" || type == "notFound" { continue }
                return false
            }
            return true
        }
        return false
    }
}
