import Foundation
import GRDB
import Synchronization

/// Optional deterministic rule overrides for a contextual split: `always` places matching mail without
/// waiting for AI; `never` vetoes the AI from assigning this split.
public struct SplitOverrides: Sendable, Codable, Hashable {
    public var always: String?
    public var never: String?

    public init(always: String? = nil, never: String? = nil) {
        self.always = always
        self.never = never
    }

    public var isEmpty: Bool {
        (always?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) &&
        (never?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }
}

/// A runtime-configurable rollup inside a split: matching threads collapse into one group inside
/// the split's rollup card instead of crowding the main list. Synced with `Lane` via `server.splits`.
public struct RollupRule: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var rule: String
    /// Plain-English description for contextual server-side rollup assignment.
    public var description: String?
    /// Optional prefix shown before the rollup name (e.g. "GitHub" → "GitHub · Comments").
    public var groupLabel: String?
    public var enabled: Bool

    public init(id: String, name: String, rule: String = "", description: String? = nil, groupLabel: String? = nil, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.rule = rule
        self.description = description
        self.groupLabel = groupLabel
        self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, rule, description, groupLabel, enabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        rule = try c.decodeIfPresent(String.self, forKey: .rule) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description)
        groupLabel = try c.decodeIfPresent(String.self, forKey: .groupLabel)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    /// Why a rollup rule is invalid, or nil when valid. Unlike a split, an empty rollup rule is refused when
    /// no contextual description is provided so a newly added rollup doesn't swallow every thread in the split.
    public static func ruleProblem(_ rule: String) -> String? {
        if rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a rule" }
        return Lane.ruleProblem(rule)
    }

    /// Why this rollup definition is incomplete or invalid, or nil when savable.
    public static func definitionProblem(rule: String, description: String?) -> String? {
        let hasRule = !rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasDesc = !(description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if !hasRule && !hasDesc { return "Describe what goes in this roll-up or enter a rule" }
        if hasRule { return Lane.ruleProblem(rule) }
        return nil
    }
}

/// A lane: a name, a rule and how each device shows it (design.md "Lanes").
public struct Lane: Sendable, Codable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Codable {
        /// Attention view (Important, Reply): no category can remove a thread from it, and Important displays
        /// exclusively over category splits while preserving each message's underlying server category.
        case attention
        case category
    }

    public enum Presentation: String, Sendable, Codable {
        case list, tab, stack, hidden
    }

    public var id: String
    public var name: String
    public var rule: String
    public var kind: Kind
    /// Whether this split participates in sorting. Presentation is independent per device.
    public var enabled: Bool
    /// A category that claims its threads: they show in no other category.
    public var onlyHere: Bool
    public var mac: Presentation
    public var iPhone: Presentation
    /// Plain-English description of what mail belongs in this split (used by server contextual classifier).
    public var description: String?
    /// Plain-English description of what mail should stay out of this split.
    public var exclude: String?
    /// Optional deterministic `always` / `never` rule overrides.
    public var overrides: SplitOverrides?
    /// Default importance for mail placed here (`"normal"` or `"low"`).
    public var defaultImportance: String?
    /// Whether high-confidence `actionRequired` mail in this split may promote to Important.
    public var allowActionRequired: Bool?
    /// When true, mail in this split is protected from newsletter auto-forwarding / auto-disposal.
    public var protectFromRouting: Bool?
    /// Collections ("rollups") inside this split, evaluated in order; the first matching enabled rollup claims a thread.
    public var rollups: [RollupRule]

    public init(id: String, name: String, rule: String, kind: Kind = .category, enabled: Bool = true, onlyHere: Bool = false,
                mac: Presentation = .tab, iPhone: Presentation = .stack,
                description: String? = nil, exclude: String? = nil, overrides: SplitOverrides? = nil,
                defaultImportance: String? = nil, allowActionRequired: Bool? = nil, protectFromRouting: Bool? = nil,
                rollups: [RollupRule] = []) {
        self.id = id
        self.name = name
        self.rule = rule
        self.kind = kind
        self.enabled = enabled
        self.onlyHere = onlyHere
        self.mac = mac
        self.iPhone = iPhone
        self.description = description
        self.exclude = exclude
        self.overrides = overrides
        self.defaultImportance = defaultImportance
        self.allowActionRequired = allowActionRequired
        self.protectFromRouting = protectFromRouting
        self.rollups = rollups
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, rule, kind, enabled, onlyHere, mac, iPhone
        case description, exclude, overrides, defaultImportance, allowActionRequired, protectFromRouting
        case rollups
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        rule = try c.decode(String.self, forKey: .rule)
        kind = try c.decode(Kind.self, forKey: .kind)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        onlyHere = try c.decode(Bool.self, forKey: .onlyHere)
        mac = try c.decode(Presentation.self, forKey: .mac)
        iPhone = try c.decode(Presentation.self, forKey: .iPhone)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        exclude = try c.decodeIfPresent(String.self, forKey: .exclude)
        overrides = try c.decodeIfPresent(SplitOverrides.self, forKey: .overrides)
        defaultImportance = try c.decodeIfPresent(String.self, forKey: .defaultImportance)
        allowActionRequired = try c.decodeIfPresent(Bool.self, forKey: .allowActionRequired)
        protectFromRouting = try c.decodeIfPresent(Bool.self, forKey: .protectFromRouting)
        rollups = try c.decodeIfPresent([RollupRule].self, forKey: .rollups) ?? []
    }

    /// Valid server triage category slug (`[a-z0-9][a-z0-9_-]{0,39}`).
    public static func isValidCategorySlug(_ slug: String) -> Bool {
        slug.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,39}/) != nil
    }

    /// Canonical server `triage.category` slug for this split (matches server `splitCategory`).
    public var canonicalCategory: String {
        if kind == .attention { return id }
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("category:") {
            let slug = String(trimmed.dropFirst("category:".count).prefix { !$0.isWhitespace && $0 != ")" })
            if Self.isValidCategorySlug(slug), !["other", "code", "person"].contains(slug) { return slug }
        }
        switch id {
        case "receipts": return "transactional"
        case "pitches": return "pitch"
        case "newsletters": return "newsletter"
        default: return id
        }
    }

    public var isVisible: Bool { enabled && presentationHere != .hidden }

    /// How this device shows the lane.
    public var presentationHere: Presentation {
        #if os(iOS)
        iPhone
        #else
        mac
        #endif
    }

    /// The list key of a lane in `thread_mailbox`, beside real mailbox ids.
    public var listId: String { Self.listId(id) }
    public static func listId(_ id: String) -> String { "lane:\(id)" }
    /// The inbox threads no category claims.
    public static let other = Lane(id: "other", name: "Other", rule: "", kind: .category)

    /// What `is:important` falls back to for a message the server didn't triage, such as mail from before triage
    /// was turned on: someone you've written to, even on a list. Automated mail with no bulk headers (a bank's
    /// alert, a shipping notice) stays out, and so does a stranger until the server rates them.
    public static let localImportantRule = "from:known"

    /// On a plain JMAP server or before first sync, start with Important and the computed Other.
    public static let defaults = [
        Lane(id: "important", name: "Important", rule: "is:important", kind: .attention,
             iPhone: .list, defaultImportance: "normal", allowActionRequired: true, protectFromRouting: true)
    ]

    static let defaultsVersion = "10"
    static let placementVersion = "17"
}

/// What a rule can see of one message.
struct MessageFacts {
    var from: String
    var fromName: String = ""
    var recipients: [String]
    var cc: [String]
    var mailboxes: Set<String>
    var keywords: Set<String>
    var listId: String?
    var hasUnsubscribe: Bool
    var precedence: String?
    var autoSubmitted: String?
    var isReply: Bool
    /// The server's triage importance, or nil where it gave none.
    var importance: String? = nil
    /// The server's triage category (`person`, `code`, `dev`, `alert`, `bulk`, `other`), or nil where it gave none.
    var category: String? = nil
    /// It carries a sign-in code (`SignInCode.resolve`, as the beacon and the reader decide it).
    var hasCode = false
    /// Message subject, for `subject:` terms in splits and rollups.
    var subject: String = ""
    /// Server triage reason, for `reason:` terms in splits and rollups.
    var importanceReason: String = ""
    var rollupId: String? = nil
}

/// What a rule needs from the account: names, roles, its own addresses and the people it has written to.
struct RuleContext {
    var mailboxNames: [String: String]
    /// Full paths, `Work/Receipts`, as the mailbox pickers show a name two mailboxes share.
    var mailboxPaths: [String: String] = [:]
    var mailboxRoles: [String: String]
    var identities: [String]

    /// The mailboxes an `in:` operand names: the one with that exact id; else those with that full path
    /// (`Work/Receipts`); else those with that name or role. More than one is an ambiguous operand.
    func mailboxes(for v: String) -> Set<String> {
        if mailboxNames[v] != nil { return [v] }
        let l = v.lowercased()
        let byPath = Set(mailboxPaths.filter { $0.value.lowercased() == l && $0.value.contains("/") }.keys)
        if !byPath.isEmpty { return byPath }
        return Set(mailboxNames.keys.filter { mailboxNames[$0]?.lowercased() == l || mailboxRoles[$0] == l })
    }
    var known: (String) -> Bool
}

/// The work app's split expressions over courier's four kinds of term: `and`, `or`, `not`, parentheses, and
/// adjacent terms joined by `and`.
indirect enum LaneRule: Equatable, Sendable {
    case term(String, String)
    case not(LaneRule)
    case and(LaneRule, LaneRule)
    case or(LaneRule, LaneRule)
    case always

    enum ParseError: Error, Equatable { case unexpected(String), unbalanced, empty }

    static func parse(_ text: String) throws -> LaneRule {
        var tokens = try tokenize(text)
        if tokens.isEmpty { return .always }
        let rule = try parseOr(&tokens)
        if let t = tokens.first { throw ParseError.unexpected(t) }
        return rule
    }

    private static func tokenize(_ s: String) throws -> [String] {
        var out: [String] = [], cur = ""
        var inQuotes = false
        var escaped = false
        for c in s {
            if escaped {
                cur.append(c)
                escaped = false
                continue
            }
            if c == "\\", inQuotes {
                escaped = true
                continue
            }
            if c == "\"" {
                inQuotes.toggle()
                continue
            }
            if !inQuotes, (c == "(" || c == ")") {
                if !cur.isEmpty { out.append(cur); cur = "" }
                out.append(String(c))
            } else if !inQuotes, c.isWhitespace {
                if !cur.isEmpty { out.append(cur); cur = "" }
            } else {
                cur.append(c)
            }
        }
        if inQuotes { throw ParseError.unbalanced }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    private static func parseOr(_ t: inout [String]) throws -> LaneRule {
        var l = try parseAnd(&t)
        while t.first?.lowercased() == "or" { t.removeFirst(); l = .or(l, try parseAnd(&t)) }
        return l
    }

    private static func parseAnd(_ t: inout [String]) throws -> LaneRule {
        var l = try parseNot(&t)
        while let n = t.first, n != ")", n.lowercased() != "or" {
            if n.lowercased() == "and" { t.removeFirst() }
            l = .and(l, try parseNot(&t))
        }
        return l
    }

    private static func parseNot(_ t: inout [String]) throws -> LaneRule {
        guard let n = t.first else { throw ParseError.empty }
        if n.lowercased() == "not" { t.removeFirst(); return .not(try parseNot(&t)) }
        if n.hasPrefix("-"), n.count > 1 { t[0] = String(n.dropFirst()); return .not(try parseNot(&t)) }
        // `-(…)`: the parenthesis is its own token.
        if n == "-", t.count > 1 { t.removeFirst(); return .not(try parseNot(&t)) }
        if n == "(" {
            t.removeFirst()
            let r = try parseOr(&t)
            guard t.first == ")" else { throw ParseError.unbalanced }
            t.removeFirst()
            return r
        }
        if n == ")" || ["and", "or"].contains(n.lowercased()) { throw ParseError.unexpected(n) }
        t.removeFirst()
        let parts = n.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[1].isEmpty else { throw ParseError.unexpected(n) }
        // An `in:` operand keeps its case: a mailbox id is opaque, and `Ab3` and `ab3` may be two mailboxes.
        let key = parts[0].lowercased()
        return .term(key, key == "in" ? parts[1] : parts[1].lowercased())
    }

    private static let known: [String: Set<String>?] = [
        "in": nil, "keyword": nil,
        // Open triage category slugs: any built-in or runtime `server.splits` category slug (`Lane.isValidCategorySlug`).
        "category": nil,
        "importance": ["high", "normal", "low"],
        "from": nil, "sender": nil, "to": nil, "cc": nil, "identity": nil, "list": nil,
        "subject": nil, "reason": nil,
        "is": ["starred", "flagged", "unread", "read", "triaged", "important"],
        "fact": ["list", "unsubscribe", "bulk", "auto", "reply", "code", "dev"],
    ]

    /// Labels of letters, digits and inner hyphens, joined by dots.
    static func isDomain<S: StringProtocol>(_ d: S) -> Bool {
        let ok = CharacterSet.lowercaseLetters.union(.decimalDigits).union(CharacterSet(charactersIn: "-"))
        let labels = d.split(separator: ".", omittingEmptySubsequences: false)
        return !labels.isEmpty && labels.allSatisfy { l in
            !l.isEmpty && l.count <= 63 && !l.hasPrefix("-") && !l.hasSuffix("-") && l.unicodeScalars.allSatisfy(ok.contains)
        }
    }

    /// A `not` over a term naming people, mailboxes or keywords: a typo or a renamed mailbox there turns the split into
    /// the whole inbox, so such a split never clears at once.
    public func negatesOperand() -> Bool {
        func operands(_ r: LaneRule) -> Bool {
            switch r {
            case .always: return false
            case .not(let x): return operands(x)
            case .and(let a, let b), .or(let a, let b): return operands(a) || operands(b)
            case .term(let k, _): return ["from", "to", "cc", "identity", "list", "in", "keyword"].contains(k)
            }
        }
        switch self {
        case .always, .term: return false
        case .not(let r): return operands(r)
        case .and(let a, let b), .or(let a, let b): return a.negatesOperand() || b.negatesOperand()
        }
    }

    /// The operands of every `key:` term.
    func values(_ key: String) -> [String] {
        switch self {
        case .always: return []
        case .not(let r): return r.values(key)
        case .and(let a, let b), .or(let a, let b): return a.values(key) + b.values(key)
        case .term(let k, let v): return k == key ? [v] : []
        }
    }

    /// The first term with a key, or an `is:`/`fact:` value, that `term` doesn't read.
    func unknownTerm() -> String? {
        switch self {
        case .always: return nil
        case .not(let r): return r.unknownTerm()
        case .and(let a, let b), .or(let a, let b): return a.unknownTerm() ?? b.unknownTerm()
        case .term(let k, let v):
            guard let values = Self.known[k] else { return "\(k):\(v)" }
            if k == "category" {
                return Lane.isValidCategorySlug(v) ? nil : "\(k):\(v)"
            }
            // An address with nothing to match, such as `from:@`, matches no one, so its `not` matches everyone.
            if ["from", "to", "cc", "identity", "list"].contains(k),
               v.hasSuffix("@") || v.trimmingCharacters(in: CharacterSet(charactersIn: "@.")).isEmpty { return "\(k):\(v)" }
            // An address or `@domain` that could match someone: one `@`, a local part, and a domain of valid labels;
            // else one of the key's own words. Anything else matches no one, so its `not` would match everyone.
            let words = ["from": ["known", "me", "noreply"], "to": ["me"], "cc": ["me"]]
            if let w = words[k], !v.contains("@") { return w.contains(v) ? nil : "\(k):\(v)" }
            if words[k] != nil {
                let parts = v.split(separator: "@", omittingEmptySubsequences: false)
                let local = parts.count == 2 ? parts[0] : "", domain = parts.count == 2 ? parts[1] : ""
                if parts.count != 2 || (!v.hasPrefix("@") && local.isEmpty) || !Self.isDomain(domain) { return "\(k):\(v)" }
            }
            // `identity:` is a whole address or a bare domain (`identity:example.test`), never `@domain`.
            if k == "identity" {
                let parts = v.split(separator: "@", omittingEmptySubsequences: false)
                let ok = parts.count == 1 ? Self.isDomain(v) : parts.count == 2 && !parts[0].isEmpty && Self.isDomain(parts[1])
                if !ok { return "\(k):\(v)" }
            }
            if let values, !values.contains(v) { return "\(k):\(v)" }
            return nil
        }
    }

    func uses(_ key: String, _ value: String) -> Bool {
        switch self {
        case .always: return false
        case .not(let r): return r.uses(key, value)
        case .and(let a, let b), .or(let a, let b): return a.uses(key, value) || b.uses(key, value)
        case .term(let k, let v): return k == key && v == value
        }
    }

    func matches(_ m: MessageFacts, _ c: RuleContext) -> Bool {
        switch self {
        case .always: return true
        case .not(let r): return !r.matches(m, c)
        case .and(let a, let b): return a.matches(m, c) && b.matches(m, c)
        case .or(let a, let b): return a.matches(m, c) || b.matches(m, c)
        case .term(let key, let value): return Self.term(key, value, m, c)
        }
    }

    private static let localImportant = (try? parse(Lane.localImportantRule)) ?? .always

    /// The part after the last `@`; nil for an address without one or with nothing after it.
    private static func domain(_ address: String) -> String? {
        guard let at = address.lastIndex(of: "@") else { return nil }
        let d = address[address.index(after: at)...]
        return d.isEmpty ? nil : String(d)
    }

    /// `domain` is `d` or one of its subdomains.
    private static func inDomain(_ address: String, _ d: String) -> Bool {
        guard !d.isEmpty, let own = domain(address) else { return false }
        return own == d || own.hasSuffix("." + d)
    }

    private static func term(_ key: String, _ v: String, _ m: MessageFacts, _ c: RuleContext) -> Bool {
        switch key {
        case "in":
            // An operand that is a mailbox's id names that mailbox only, a path only the mailbox there.
            let named = c.mailboxes(for: v)
            return m.mailboxes.contains { named.contains($0) }
        case "is":
            switch v {
            case "starred", "flagged": return m.keywords.contains("$flagged")
            case "unread": return !m.keywords.contains("$seen")
            case "read": return m.keywords.contains("$seen")
            case "triaged": return m.category != nil
            case "important":
                // `$important` (RFC 8457) is the server's `high` and the user's corrections. A message the server
                // triaged without it isn't important; one it didn't triage gets the local rule.
                if m.keywords.contains("$important") { return true }
                if m.importance != nil || m.category != nil { return false }
                return localImportant.matches(m, c)
            default: return false
            }
        case "keyword":
            return m.keywords.contains { $0.lowercased() == v }
        case "category":
            return m.category == v
        case "importance":
            return m.importance == v
        case "subject":
            return m.subject.lowercased().contains(v)
        case "reason":
            return m.importanceReason.lowercased().contains(v)
        case "sender":
            return m.fromName.lowercased().contains(v) || m.from.lowercased().contains(v)
        case "fact":
            switch v {
            case "list": return m.listId != nil
            case "unsubscribe": return m.hasUnsubscribe
            case "bulk":
                return m.listId != nil || m.hasUnsubscribe || ["bulk", "list", "junk"].contains(m.precedence ?? "")
                    || (m.autoSubmitted.map { $0 != "no" } ?? false)
            case "auto": return m.autoSubmitted.map { $0 != "no" } ?? false
            case "reply": return m.isReply || m.subject.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("re:")
            case "code": return m.hasCode
            case "dev": return m.category == "dev"
            default: return false
            }
        case "from":
            switch v {
            case "known": return c.known(m.from)
            case "me": return c.identities.contains(m.from)
            case "noreply":
                let local = m.from.split(separator: "@").first.map(String.init) ?? ""
                return ["noreply", "no-reply", "donotreply", "do-not-reply", "notifications", "notification"].contains { local.contains($0) }
            default:
                if v.hasPrefix("@") { return inDomain(m.from, String(v.dropFirst())) }
                return m.from == v
            }
        case "to":
            if v == "me" { return m.recipients.contains { c.identities.contains($0) } }
            if v.hasPrefix("@") { return m.recipients.contains { inDomain($0, String(v.dropFirst())) } }
            return m.recipients.contains(v)
        case "cc":
            if v == "me" { return m.cc.contains { c.identities.contains($0) } }
            if v.hasPrefix("@") { return m.cc.contains { inDomain($0, String(v.dropFirst())) } }
            return m.cc.contains(v)
        case "identity":
            // Mail addressed to one of my identities at this domain, or that exact identity.
            return (m.recipients + m.cc).contains { a in c.identities.contains(a) && (a == v || (domain(a) != nil && domain(a) == v)) }
        case "list":
            return m.listId?.lowercased().contains(v) ?? false
        default:
            return false
        }
    }
}

/// Lanes compiled once per definition, then evaluated per thread inside the write that changed it.
struct CompiledLanes: Sendable {
    let lanes: [(lane: Lane, rule: LaneRule)]
    /// A rule reads `fact:code`, so placing a message looks for a sign-in code in it.
    let readsCode: Bool

    init(_ lanes: [Lane]) {
        // A typo in any part of a stored rule must not broaden the result, especially under negation.
        func parse(_ text: String) -> LaneRule? {
            guard let rule = try? LaneRule.parse(text), rule.unknownTerm() == nil else { return nil }
            return rule
        }
        self.lanes = lanes.compactMap { lane in
            guard lane.isVisible, var rule = parse(lane.rule) else { return nil }
            if let always = lane.overrides?.always, !always.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let include = parse(always) else { return nil }
                rule = .or(include, rule)
            }
            if let never = lane.overrides?.never, !never.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let exclude = parse(never) else { return nil }
                rule = .and(.not(exclude), rule)
            }
            return (lane, rule)
        }
        readsCode = self.lanes.contains { $0.rule.uses("fact", "code") || $0.lane.rollups.contains { $0.enabled && $0.rule.contains("fact:code") } }
    }

    /// The lanes a thread's inbox messages place it in: `Important` is an orthogonal determination (the email
    /// keeps its underlying server category such as `dev` or `transactional`), but displays exclusively in
    /// `Important` (never duplicated into category splits or `Other`). Other attention lanes (e.g. `Reply`)
    /// still overlap; among non-important threads, claiming (`onlyHere`) categories take the thread from other
    /// categories, and a thread in no category falls back to `Other`. A lane hidden on this device holds and
    /// claims nothing. Empty if no message is in the inbox.
    func place(_ messages: [MessageFacts], _ c: RuleContext) -> [String] {
        guard !messages.isEmpty else { return [] }
        var attention: [String] = [], categories: [(id: String, only: Bool)] = []
        for (lane, rule) in lanes where messages.contains(where: { rule.matches($0, c) }) {
            if lane.kind == .attention { attention.append(lane.id) } else { categories.append((lane.id, lane.onlyHere)) }
        }
        if attention.contains("important") { return attention }
        let claimed = categories.filter(\.only)
        let cats = (claimed.isEmpty ? categories : claimed).map(\.id)
        let fallback = cats.isEmpty ? [Lane.other.id] : cats
        return attention + fallback
    }
}

extension MetaKey {
    static let lanes = "lanes"
    /// Set in the same transaction as a local edit of the splits, cleared once the server has that edit: until then
    /// the local splits win over the server's, and every sync sends them again.
    static let lanesPending = "lanes.pending"
    /// The `Lane.defaultsVersion` this store's lanes were last placed with.
    static let laneDefaults = "lanes.defaults"
    /// The `Lane.placementVersion` this store's threads were last placed with.
    static let lanePlacement = "lanes.placement"
}

private let laneCache = Mutex<(String, CompiledLanes)?>(nil)

extension Database {
    /// The account's lanes: the stored definitions, or the defaults.
    public func lanes() throws -> [Lane] {
        guard let text = try meta(MetaKey.lanes),
              let lanes = try? JSONDecoder.jmap.decode([Lane].self, from: Data(text.utf8)) else { return Lane.defaults }
        return lanes
    }

    /// Rebuild derived placements on upgrade. Saved rules and order belong to the account.
    func upgradeDefaultLanes() throws {
        let defaults = try meta(MetaKey.laneDefaults)
        let placement = try meta(MetaKey.lanePlacement)
        guard defaults != Lane.defaultsVersion || placement != Lane.placementVersion else { return }
        try rebuildLanes()
        try setMeta(MetaKey.laneDefaults, Lane.defaultsVersion)
        try setMeta(MetaKey.lanePlacement, Lane.placementVersion)
    }

    func compiledLanes() throws -> CompiledLanes {
        let text = try meta(MetaKey.lanes) ?? ""
        if let hit = laneCache.withLock({ $0 }), hit.0 == text { return hit.1 }
        let compiled = CompiledLanes(try lanes())
        laneCache.withLock { $0 = (text, compiled) }
        return compiled
    }

    /// A split-wide delete must account for the same visible rules as placement.
    public func clearable(lane: Lane) throws -> Bool {
        guard lane.isVisible, try clearable(rule: lane.rule) else { return false }
        for rule in [lane.overrides?.always, lane.overrides?.never].compactMap({ $0 }) {
            if !rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, try !clearable(rule: rule) { return false }
        }
        return true
    }

    /// Whether `rule` may clear at once here: it reads, names only mailboxes this account has, negates no person or
    /// mailbox, and the first sync has finished placing threads (until then a sender's earlier mail may be missing).
    public func clearable(rule: String) throws -> Bool {
        guard Lane.ruleProblem(rule) == nil, let parsed = try? LaneRule.parse(rule), !parsed.negatesOperand() else { return false }
        if try meta(MetaKey.firstSyncCursor) != nil || meta(MetaKey.firstSyncState("Email")) != nil { return false }
        return try unresolvedMailbox(inRule: rule) == nil
    }

    /// The first `in:` operand of `rule` that names no mailbox here, or more than one, by id, path, name or role.
    public func unresolvedMailbox(inRule rule: String) throws -> String? {
        guard let parsed = try? LaneRule.parse(rule) else { return nil }
        // A name two mailboxes share counts too: Delete would take mail from both.
        let c = try ruleContext()
        return parsed.values("in").first { c.mailboxes(for: $0).count != 1 }
    }

    func ruleContext() throws -> RuleContext {
        var names: [String: String] = [:], roles: [String: String] = [:], parents: [String: String] = [:]
        for r in try Row.fetchAll(cachedStatement(sql: "SELECT id, name, role, parent_id FROM mailbox")) {
            names[r["id"]] = r["name"]
            if let role: String = r["role"] { roles[r["id"]] = role }
            if let p: String = r["parent_id"] { parents[r["id"]] = p }
        }
        var paths: [String: String] = [:]
        for (id, name) in names {
            var parts = [name], seen: Set<String> = [id], next = parents[id]
            while let p = next, !seen.contains(p), let n = names[p] { parts.insert(n, at: 0); seen.insert(p); next = parents[p] }
            paths[id] = parts.joined(separator: "/")
        }
        let identities = try String.fetchAll(cachedStatement(sql: "SELECT lower(email) FROM identity"))
        let db = self
        return RuleContext(mailboxNames: names, mailboxPaths: paths, mailboxRoles: roles, identities: identities) { address in
            (try? Bool.fetchOne(db.cachedStatement(sql: "SELECT EXISTS (SELECT 1 FROM known_address WHERE email = ?)"),
                                arguments: [address])) ?? false
        }
    }

    /// Places one thread in its lanes, from its inbox messages. Called by `rebuildThreads`.
    func placeInLanes(_ threadId: String, inbox: String, lanes: CompiledLanes, context: RuleContext) throws {
        let (facts, latest) = try laneFacts(threadId, inbox: inbox, lanes: lanes)
        guard !facts.isEmpty else { return }
        for id in lanes.place(facts.map(\.facts), context) {
            try cachedStatement(sql: "INSERT OR REPLACE INTO thread_mailbox (mailbox_id, thread_id, latest_at) VALUES (?, ?, ?)")
                .execute(arguments: [Lane.listId(id), threadId, latest])
        }
    }

    /// What the rules see of a thread's inbox messages, by email id, and its newest message's time.
    func laneFacts(_ threadId: String, inbox: String, lanes: CompiledLanes) throws -> (facts: [(id: String, facts: MessageFacts)], latest: Double) {
        let rows = try Row.fetchAll(cachedStatement(sql: """
            SELECT e.id, e.received_at, e.from_email, e.from_name, e.to_json, e.cc_json, e.keywords, e.list_id, e.has_list_unsubscribe,
                   e.precedence, e.auto_submitted, e.is_reply, e.importance, e.importance_reason, e.category, e.subject, e.rollup_id, e.key_code, e.key_code_confidence
            FROM email e WHERE e.thread_id = ?
            AND EXISTS (SELECT 1 FROM list_membership m WHERE m.email_id = e.id AND m.mailbox_id = ?)
            """), arguments: [threadId, inbox])
        guard !rows.isEmpty else { return ([], 0) }
        let facts = try rows.map { r in
            (id: r["id"] as String, facts: try messageFacts(r, readsCode: lanes.readsCode))
        }
        return (facts, rows.map { $0["received_at"] as Double }.max() ?? 0)
    }

    /// Split placement and roll-up display/actions evaluate the same Inbox facts.
    func messageFacts(_ r: Row, readsCode: Bool) throws -> MessageFacts {
        MessageFacts(
            from: (r["from_email"] as String? ?? "").lowercased(),
            fromName: r["from_name"] ?? "",
            recipients: Self.addresses(r["to_json"]), cc: Self.addresses(r["cc_json"]),
            mailboxes: try mailboxes(r["id"]),
            keywords: Set((try? JSONDecoder().decode([String].self, from: Data(((r["keywords"] as String?) ?? "[]").utf8))) ?? []),
            listId: r["list_id"], hasUnsubscribe: r["has_list_unsubscribe"], precedence: r["precedence"],
            autoSubmitted: r["auto_submitted"], isReply: r["is_reply"], importance: r["importance"], category: r["category"],
            hasCode: readsCode && !SignInCode.isProbable(r["key_code_confidence"]) && SignInCode.resolve(fact: r["key_code"]) != nil,
            subject: r["subject"] ?? "",
            importanceReason: r["importance_reason"] ?? "",
            rollupId: r["rollup_id"])
    }

    static func addresses(_ json: String?) -> [String] {
        guard let json, let list = try? JSONDecoder.jmap.decode([EmailAddress].self, from: Data(json.utf8)) else { return [] }
        return list.map { $0.email.lowercased() }
    }

    /// Places every inbox thread again: after the lanes change, or after a migration.
    func rebuildLanes() throws {
        try execute(sql: "DELETE FROM thread_mailbox WHERE mailbox_id LIKE 'lane:%'")
        guard let inbox = try mailboxId(role: "inbox") else { return }
        let lanes = try compiledLanes(), context = try ruleContext()
        for t in try String.fetchAll(self, sql: "SELECT thread_id FROM thread_mailbox WHERE mailbox_id = ?", arguments: [inbox]) {
            try placeInLanes(t, inbox: inbox, lanes: lanes, context: context)
        }
    }

    /// What `in:` terms read: each mailbox's name and role.
    func mailboxNaming() throws -> [String: String] {
        var out: [String: String] = [:]
        // The parent too: a folder moved under another changes what its `Work/Receipts` path names.
        for r in try Row.fetchAll(self, sql: "SELECT id, name, role, parent_id FROM mailbox") {
            out[r["id"]] = "\(r["name"] as String? ?? "")|\(r["role"] as String? ?? "")|\(r["parent_id"] as String? ?? "")"
        }
        return out
    }

    /// What `to:me`, `from:me` and `identity:` terms read: this account's own addresses.
    func identityAddresses() throws -> Set<String> {
        Set(try String.fetchAll(self, sql: "SELECT lower(email) FROM identity"))
    }

    /// Remembers who this account has written to, for `from:known`. Returns the addresses not known before.
    @discardableResult
    func learnRecipients(_ e: EmailDTO) throws -> Set<String> {
        guard let sent = try mailboxId(role: "sent"), e.mailboxIds?[sent] == true else { return [] }
        return try learn(((e.to ?? []) + (e.cc ?? []) + (e.bcc ?? [])).map { $0.email.lowercased() })
    }

    /// The same for a stored message that moved into Sent, such as a draft a standard server files there on send.
    func learnRecipients(ofStored id: String) throws -> Set<String> {
        guard let r = try Row.fetchOne(cachedStatement(sql: "SELECT to_json, cc_json, bcc_json FROM email WHERE id = ?"), arguments: [id])
        else { return [] }
        return try learn(Self.addresses(r["to_json"]) + Self.addresses(r["cc_json"]) + Self.addresses(r["bcc_json"]))
    }

    private func learn(_ addresses: [String]) throws -> Set<String> {
        var new = Set<String>()
        for a in addresses {
            try cachedStatement(sql: "INSERT OR IGNORE INTO known_address (email) VALUES (?)").execute(arguments: [a])
            if changesCount > 0 { new.insert(a) }
        }
        return new
    }

    /// Inbox threads with a message from one of `addresses`: placed again when those become known.
    func inboxThreads(from addresses: Set<String>) throws -> Set<String> {
        guard !addresses.isEmpty, let inbox = try mailboxId(role: "inbox") else { return [] }
        var out = Set<String>()
        for chunk in Array(addresses).chunked(500) {
            out.formUnion(try String.fetchAll(self, sql: """
                SELECT DISTINCT e.thread_id FROM email e JOIN email_mailbox m ON m.email_id = e.id
                WHERE m.mailbox_id = ? AND e.from_email IN (\(databaseQuestionMarks(count: chunk.count)))
                """, arguments: StatementArguments([inbox] + chunk)))
        }
        return out
    }
}

extension AccountContext {
    /// Replaces the account's lanes and places every inbox thread again. When `sync` is true (default),
    /// pushes the updated definitions to the server's `Setting` `server.splits` asynchronously so Mac & iPhone match.
    public func setLanes(_ lanes: [Lane], sync: Bool = true) throws {
        let text = String(decoding: try JSONEncoder.jmap.encode(lanes), as: UTF8.self)
        // A member's display preferences belong only to that member's local cache.
        let publish = sync && !isShared && !isSample
        try mail.write { db in
            try db.setMeta(MetaKey.lanes, text)
            if publish { try db.setMeta(MetaKey.lanesPending, "1") }
            try db.rebuildLanes()
        }
        emit(.lanesChanged)
        if publish {
            Task { await self.pushLanesToServer(lanes) }
        }
    }
}
