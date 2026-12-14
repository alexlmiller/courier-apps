import Foundation
import GRDB

/// The rules most splits and roll-ups need, as fields: each field's values are joined with `or`, the fields with `and`.
/// A rule it can't show as fields stays text (Settings › Splits, "Advanced").
public struct RuleBuilder: Sendable, Equatable {
    public enum Field: String, CaseIterable, Sendable {
        case from, to, subject, list

        public var title: String {
            switch self {
            case .from: "From"
            case .to: "To"
            case .subject: "Subject contains"
            case .list: "List"
            }
        }

        public var example: String {
            switch self {
            case .from: "name@example.com, @example.com"
            case .to: "team@example.com"
            case .subject: "invoice, shipped"
            case .list: "news.example.com"
            }
        }
    }

    public var values: [Field: [String]] = [:]

    public init() {}

    /// The fields that make `rule`, or nil when it uses anything else (`not`, other terms, a field twice).
    public init?(rule: String) {
        guard let parsed = try? LaneRule.parse(rule) else { return nil }
        if parsed == .always { return }
        for group in Self.conjuncts(parsed) {
            guard let (field, vals) = Self.disjunction(group), values[field] == nil else { return nil }
            values[field] = vals
        }
    }

    public var isEmpty: Bool { values.values.allSatisfy(\.isEmpty) }

    /// A field's values as typed in one line.
    public func text(_ f: Field) -> String { (values[f] ?? []).joined(separator: ", ") }

    public mutating func setText(_ text: String, for f: Field) {
        values[f] = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    public var rule: String {
        let groups = Field.allCases.compactMap { f -> String? in
            let vals = values[f] ?? []
            guard !vals.isEmpty else { return nil }
            return vals.map { Self.term(f, $0) }.joined(separator: " or ")
        }
        return groups.count == 1 ? groups[0] : groups.map { $0.contains(" or ") ? "(\($0))" : $0 }.joined(separator: " and ")
    }

    static func term(_ f: Field, _ v: String) -> String {
        let plain = v.allSatisfy { !$0.isWhitespace && $0 != "(" && $0 != ")" && $0 != "\"" }
        return plain ? "\(f.rawValue):\(v)" : "\(f.rawValue):\"\(v.replacingOccurrences(of: "\"", with: "\\\""))\""
    }

    private static func conjuncts(_ r: LaneRule) -> [LaneRule] {
        if case .and(let a, let b) = r { return conjuncts(a) + conjuncts(b) }
        return [r]
    }

    private static func disjunction(_ r: LaneRule) -> (Field, [String])? {
        switch r {
        case .term(let k, let v):
            guard let f = Field(rawValue: k) else { return nil }
            return (f, [v])
        case .or(let a, let b):
            guard let (fa, va) = disjunction(a), let (fb, vb) = disjunction(b), fa == fb else { return nil }
            return (fa, va + vb)
        default:
            return nil
        }
    }
}

/// What a rule matches among the inbox's recent conversations, for the live line under a rule.
public struct RulePreview: Sendable, Equatable {
    public var matched: Int
    public var scanned: Int
    /// The newest few matching conversations' subjects.
    public var examples: [String]
}

extension Database {
    func rulePreview(_ rule: String, limit: Int) throws -> RulePreview? {
        guard Lane.ruleProblem(rule) == nil, let parsed = try? LaneRule.parse(rule), let inbox = try mailboxId(role: "inbox") else { return nil }
        let lanes = try compiledLanes(), context = try ruleContext()
        let threads = try String.fetchAll(self, sql: """
            SELECT thread_id FROM thread_mailbox WHERE mailbox_id = ? ORDER BY latest_at DESC LIMIT ?
            """, arguments: [inbox, limit])
        var out = RulePreview(matched: 0, scanned: threads.count, examples: [])
        for t in threads {
            let facts = try laneFacts(t, inbox: inbox, lanes: lanes).facts
            guard let hit = facts.first(where: { parsed.matches($0.facts, context) }) else { continue }
            out.matched += 1
            if out.examples.count < 3 { out.examples.append(hit.facts.subject.isEmpty ? "No subject" : hit.facts.subject) }
        }
        return out
    }
}

extension AccountContext {
    /// What `rule` matches among the newest `limit` inbox conversations; nil when it doesn't read.
    public nonisolated func rulePreview(_ rule: String, limit: Int = 300) -> RulePreview? {
        try? mail.read { try $0.rulePreview(rule, limit: limit) }
    }
}

extension Lane {
    /// A split that can be kept: it has a name, a valid rule (or contextual description / previously saved rule),
    /// and valid optional deterministic rule overrides.
    func isComplete(in saved: [Lane]) -> Bool {
        let named = !name.trimmingCharacters(in: .whitespaces).isEmpty
        let hasRule = !rule.trimmingCharacters(in: .whitespaces).isEmpty
        let hasDesc = !(description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let ruled = hasRule || hasDesc || saved.contains { $0.id == id }
        let alwaysOk = overrides?.always.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : Lane.ruleProblem($0) } == nil
        let neverOk = overrides?.never.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : Lane.ruleProblem($0) } == nil
        return named && ruled && Lane.ruleProblem(rule) == nil && alwaysOk && neverOk
    }

    /// What of `edited` can be saved over `saved`: every complete change. A split or roll-up still being written (no
    /// name, or a rule that doesn't read) keeps its saved version, or is left out when it is new.
    public static func savable(_ edited: [Lane], over saved: [Lane]) -> [Lane] {
        edited.compactMap { lane in
            let before = saved.first { $0.id == lane.id }
            guard lane.isComplete(in: saved) else { return before }
            var out = lane
            if let ov = out.overrides, ov.isEmpty { out.overrides = nil }
            out.rollups = lane.rollups.compactMap { r in
                let complete = !r.name.trimmingCharacters(in: .whitespaces).isEmpty
                    && RollupRule.definitionProblem(rule: r.rule, description: r.description) == nil
                return complete ? r : before?.rollups.first { $0.id == r.id }
            }
            return out
        }
    }
}
