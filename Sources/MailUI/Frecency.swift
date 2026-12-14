import Foundation

/// What was run or opened recently and often on this device (design.md "Layout": ranked first rows). ⌘K, `/` and
/// the iPhone's search field rank by it after the text match, so `Return` on the first row is the likely action.
/// Kept in UserDefaults, per device: the last 20 uses of each key, at most 400 keys.
public final class Frecency: @unchecked Sendable {
    public static let shared = Frecency(defaults: .standard)

    /// A use counts half as much after this long.
    static let halfLife: TimeInterval = 3 * 86_400
    static let usesKept = 20
    static let keysKept = 400
    private static let storeKey = "frecency.v1"

    private let defaults: UserDefaults
    private let lock = NSLock()
    /// Key → use times (seconds since 1970), oldest first.
    private var uses: [String: [Double]]

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        uses = defaults.dictionary(forKey: Self.storeKey) as? [String: [Double]] ?? [:]
    }

    /// The key a command is ranked by.
    public static func command(_ id: String) -> String { "cmd:\(id)" }
    /// An event opened from search (design.md "Search"), by its series and occurrence, per account.
    public static func event(_ id: String, account: String) -> String { "event:\(account):\(id)" }
    /// The key a conversation is ranked by, per account.
    public static func thread(_ id: String, account: String) -> String { "thread:\(account):\(id)" }

    public func record(_ key: String, at now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        var list = uses[key] ?? []
        list.append(now.timeIntervalSince1970)
        uses[key] = Array(list.suffix(Self.usesKept))
        if uses.count > Self.keysKept {
            // Drop the keys last used longest ago.
            let keep = uses.sorted { ($0.value.last ?? 0) > ($1.value.last ?? 0) }.prefix(Self.keysKept)
            uses = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        defaults.set(uses, forKey: Self.storeKey)
    }

    /// Each use is worth 1 when it happens and half that every `halfLife` after; 0 for a key never used.
    public func score(_ key: String, at now: Date = Date()) -> Double {
        lock.lock(); defer { lock.unlock() }
        let t = now.timeIntervalSince1970
        return (uses[key] ?? []).reduce(0) { $0 + pow(0.5, max(0, t - $1) / Self.halfLife) }
    }

    /// The best of `keys` by score, if any was used at all.
    public func best(_ keys: [String], at now: Date = Date()) -> Int? {
        var best: (Int, Double)?
        for (i, k) in keys.enumerated() {
            let s = score(k, at: now)
            if s > 0, s > (best?.1 ?? 0) { best = (i, s) }
        }
        return best?.0
    }
}
