import Foundation

/// The server owns starter splits, optional templates and any saved overrides.
public enum LaneSync {
    public static let settingKey = "server.splits"
    public static let legacySettingKey = "courier.lanes"
    static let starterVersion = "lanes.starterVersion"
    static let presets = "lanes.presets"

    struct Snapshot {
        let id: String?
        let state: String
        let lanes: [Lane]?
        let starter: Int?
        let presets: [Lane]
    }

    static func decode(_ value: JSONValue) throws -> [Lane] {
        let lanes = try JSONDecoder.jmap.decode([Lane].self, from: JSONEncoder.jmap.encode(value))
        guard Set(lanes.map(\.id)).count == lanes.count,
              lanes.allSatisfy({ $0.id != Lane.other.id && Set($0.rollups.map(\.id)).count == $0.rollups.count }) else {
            throw JMAPError.badResponse("invalid split definitions")
        }
        return lanes
    }
}

extension AccountContext {
    public func hasSplitConflict() throws -> Bool {
        try mail.read { try $0.meta(LaneSync.conflict) != nil }
    }

    /// The saved conflict is the exact remote snapshot the user is choosing between.
    /// Rebase a local choice on that snapshot so intervening changes still get a three-way merge.
    public func resolveSplitConflict(keepLocal: Bool) async throws {
        guard !closed else { return }
        let resolved = try mail.write { db -> Bool in
            guard let remote = try db.meta(LaneSync.conflict) else { return false }
            try db.setMeta(LaneSync.ancestor, remote)
            if !keepLocal {
                try db.setMeta(MetaKey.lanes, remote)
                try db.setMeta(MetaKey.lanesPending, nil)
                try db.rebuildLanes()
            }
            try db.setMeta(LaneSync.conflict, nil)
            return true
        }
        if resolved {
            emit(.lanesChanged)
            await syncLanesFromServer()
        }
    }

    public func splitTemplates() throws -> (version: Int?, presets: [Lane]) {
        try mail.read { db in
            let version = try db.meta(LaneSync.starterVersion).flatMap(Int.init)
            guard let raw = try db.meta(LaneSync.presets) else { return (version, []) }
            return (version, try JSONDecoder.jmap.decode([Lane].self, from: Data(raw.utf8)))
        }
    }

    /// Read both the editable Setting and the effective fallback. A saved empty list takes precedence.
    private func splitSnapshot(account: String, key: String) async throws -> LaneSync.Snapshot {
        let session = try await client.sessionIfNeeded()
        var b = RequestBuilder()
        func read(_ key: String) -> CallRef {
            let q = b.add("Setting/query", ["accountId": .string(account), "filter": ["key": .string(key)]])
            return b.add("Setting/get", ["accountId": .string(account), "#ids": q.ref("/ids")])
        }
        let current = read(key)
        let legacy = key == LaneSync.settingKey ? read(LaneSync.legacySettingKey) : nil
        let summary = session.mailAccountHas(Capability.triage)
            ? b.add("Triage/classifications", ["accountId": .string(account), "limit": 0]) : nil
        let response = try await client.call(b)
        let get = try response.result(current)
        guard let list = get["list"]?.array, let state = get["state"]?.string else {
            throw JMAPError.badResponse("missing split settings")
        }
        let server: JSONValue?
        do {
            server = try summary.map { try response.result($0) }
        } catch JMAPError.method(type: "unknownMethod", _) {
            // Older servers can expose triage without a classifications endpoint.
            guard try splitTemplates().version == nil else { throw JMAPError.badResponse("missing split configuration") }
            server = nil
        }
        let version = server?["starterVersion"]?.int
        let presets = try server?["presets"].map(LaneSync.decode) ?? []
        let effective: [Lane]?
        if let row = list.first {
            guard let value = row["value"], row["id"]?.string != nil else {
                throw JMAPError.badResponse("invalid split setting")
            }
            effective = try LaneSync.decode(value)
        } else if let legacy, let value = try response.result(legacy)["list"]?.array?.first?["value"] {
            effective = try LaneSync.decode(value)
        } else {
            effective = try server?["splits"].map(LaneSync.decode)
        }
        if version != nil && effective == nil { throw JMAPError.badResponse("missing starter configuration") }
        return LaneSync.Snapshot(id: list.first?["id"]?.string, state: state, lanes: effective,
                                 starter: version, presets: presets)
    }

    /// Never turn a read, a legacy list or an absent server setting into an edit.
    public func syncLanesFromServer() async {
        guard !closed, (try? await client.sessionIfNeeded().mailAccountHas(Capability.settings)) == true,
              let account = try? await client.accountId() else { return }
        if (try? mail.read({ try $0.meta(MetaKey.lanesPending) })) != nil {
            if let local = try? mail.read({ try $0.lanes() }) { await pushLanesToServer(local) }
            return
        }
        let previous = try? mail.read { try $0.meta(LaneSync.ancestor) }
        guard let remote = try? await splitSnapshot(account: account, key: LaneSync.settingKey), !closed,
              let lanes = remote.lanes, let data = try? JSONEncoder.jmap.encode(lanes),
              let presets = try? JSONEncoder.jmap.encode(remote.presets) else { return }
        let raw = String(decoding: data, as: UTF8.self)
        let changed = try? mail.write { db -> Bool in
            // A save may have completed while this read was in flight.
            guard try db.meta(MetaKey.lanesPending) == nil, try db.meta(LaneSync.ancestor) == previous else { return false }
            let version = remote.starter.map(String.init)
            let templates = String(decoding: presets, as: UTF8.self)
            let changed = try db.meta(LaneSync.starterVersion) != version || db.meta(LaneSync.presets) != templates
            try db.setMeta(LaneSync.ancestor, raw)
            try db.setMeta(LaneSync.starterVersion, version)
            try db.setMeta(LaneSync.presets, templates)
            guard try db.lanes() != lanes else { return changed }
            try db.setMeta(MetaKey.lanes, raw)
            try db.rebuildLanes()
            return true
        }
        if changed == true { emit(.lanesChanged) }
    }

    /// Preserve the common ancestor across relaunches. A stale writer never replaces another
    /// device's whole list, even on the first reconnect after an offline edit.
    @discardableResult
    public func pushLanesToServer(_ lanes: [Lane]) async -> Bool {
        guard !closed, (try? await client.sessionIfNeeded().mailAccountHas(Capability.settings)) == true,
              let account = try? await client.accountId() else { return false }
        var key = LaneSync.settingKey
        for _ in 0..<3 {
            guard let snapshot = try? await splitSnapshot(account: account, key: key), !closed else { return false }
            let local = try? mail.read { try $0.meta(MetaKey.lanes) }
            if let local, let stored = try? JSONDecoder.jmap.decode([Lane].self, from: Data(local.utf8)), stored != lanes { return false }
            let base = (try? mail.read { try $0.meta(LaneSync.ancestor) })
                .flatMap { try? JSONDecoder.jmap.decode([Lane].self, from: Data($0.utf8)) } ?? Lane.defaults
            var merged = lanes
            if let remote = snapshot.lanes {
                guard let result = LaneSync.merge(base, lanes, remote) else {
                    guard let raw = try? JSONEncoder.jmap.encode(remote) else { return false }
                    let snapshot = String(decoding: raw, as: UTF8.self)
                    if (try? mail.write({ db -> Bool in
                        guard try db.meta(LaneSync.conflict) != snapshot else { return false }
                        try db.setMeta(LaneSync.conflict, snapshot)
                        try db.setMeta(MetaKey.lanesPending, "1")
                        return true
                    })) == true { emit(.lanesChanged) }
                    return false
                }
                merged = result
            }
            guard let data = try? JSONEncoder.jmap.encode(merged),
                  let json = try? JSONDecoder.jmap.decode(JSONValue.self, from: data) else { return false }
            var args: [String: JSONValue] = ["accountId": .string(account), "ifInState": .string(snapshot.state)]
            if let id = snapshot.id {
                args["update"] = [id: ["value": json]]
            } else {
                args["create"] = ["lanes": ["key": .string(key), "value": json]]
            }
            var write = RequestBuilder()
            let op = write.add("Setting/set", args)
            let result: JSONValue
            do {
                result = try await client.call(write).result(op)
            } catch JMAPError.method(type: "stateMismatch", _) { continue }
              catch { return false }
            guard !closed else { return false }
            let refusal = ["notCreated", "notUpdated"].lazy.compactMap { result[$0]?.object?.values.first }.first
            if let refusal {
                let type = refusal["type"]?.string ?? ""
                if type == "alreadyExists" || type == "notFound" { continue }
                if key == LaneSync.settingKey && type == "invalidProperties",
                   refusal["description"]?.string?.lowercased().contains("unknown server key") == true {
                    key = LaneSync.legacySettingKey
                    continue
                }
                return false
            }
            guard snapshot.id.map({ result["updated"]?[$0] != nil }) ?? (result["created"]?["lanes"]?["id"]?.string != nil) else {
                return false
            }
            do {
                let changed = try mail.write { db -> Bool in
                    let text = String(decoding: data, as: UTF8.self)
                    try db.setMeta(LaneSync.ancestor, text)
                    guard try db.meta(MetaKey.lanes) == local else { return false }
                    let resolved = try db.meta(LaneSync.conflict) != nil
                    let version = snapshot.starter.map(String.init)
                    let templates = String(decoding: try JSONEncoder.jmap.encode(snapshot.presets), as: UTF8.self)
                    let changed = try db.meta(LaneSync.starterVersion) != version || db.meta(LaneSync.presets) != templates
                    try db.setMeta(LaneSync.starterVersion, version)
                    try db.setMeta(LaneSync.presets, templates)
                    try db.setMeta(LaneSync.conflict, nil)
                    try db.setMeta(MetaKey.lanesPending, nil)
                    if merged != lanes {
                        try db.setMeta(MetaKey.lanes, text)
                        try db.rebuildLanes()
                        return true
                    }
                    return resolved || changed
                }
                if changed { emit(.lanesChanged) }
                return true
            } catch { return false }
        }
        return false
    }
}

extension LaneSync {
    static let ancestor = "lanes.serverBase"
    static let conflict = "lanes.conflict"

    /// Merge independent IDs, including changes to distinct rollups in the same split.
    static func merge(_ base: [Lane], _ local: [Lane], _ remote: [Lane]) -> [Lane]? {
        mergeList(base, local, remote) { original, mine, theirs in
            guard let children = mergeList(original.rollups, mine.rollups, theirs.rollups, conflict: { _, _, _ in nil }) else { return nil }
            var a = original, b = mine, c = theirs
            a.rollups = []; b.rollups = []; c.rollups = []
            guard b == a || c == a || b == c else { return nil }
            var result = b == a ? c : b
            result.rollups = children
            return result
        }
    }

    private static func mergeList<T: Identifiable & Equatable>(_ base: [T], _ local: [T], _ remote: [T],
                                                               conflict: (T, T, T) -> T?) -> [T]? {
        if local == remote || base == remote { return local }
        if base == local { return remote }
        let old = base.map(\.id)
        let common = old.filter { id in local.contains { $0.id == id } && remote.contains { $0.id == id } }
        let mine = local.map(\.id).filter(common.contains), theirs = remote.map(\.id).filter(common.contains)
        guard mine == common || theirs == common || mine == theirs else { return nil }
        let primary = mine == common ? remote : local
        var seen = Set<T.ID>(), result = [T]()
        for item in primary + remote + local where seen.insert(item.id).inserted {
            let a = base.first { $0.id == item.id }, b = local.first { $0.id == item.id }, c = remote.first { $0.id == item.id }
            if b == c || c == a { if let b { result.append(b) } }
            else if b == a { if let c { result.append(c) } }
            else if let a, let b, let c, let merged = conflict(a, b, c) { result.append(merged) }
            else { return nil }
        }
        return result
    }
}
