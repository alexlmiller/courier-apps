import Foundation
import GRDB

/// Teaching the server's triage (cf-mail-server `docs/extensions/triage.md`, "TriageCorrection" and
/// "TriageSuggestion"): moving a message to another lane corrects its category, for that message or for its sender,
/// and the server's proposed sender rules are accepted or dismissed. Read and written live, like the server's
/// settings: the correction comes back as an `Email` change, which the sync this starts brings here and places.

/// The triage a lane stands for: what a correction sets so the server's verdict puts mail there.
public struct TriageMove: Sendable, Equatable {
    public var category: String?
    public var importance: String?

    public init(category: String? = nil, importance: String? = nil) {
        self.category = category
        self.importance = importance
    }
}

extension Lane {
    /// Training-only virtual lane for newsletters (even when Newsletters is not shown as a visible split,
    /// users can still move messages to Newsletters to train the server classifier and routing rules).
    public static let newslettersTraining = Lane(id: "newsletters", name: "Newsletters", rule: "category:newsletter", kind: .category)

    /// The correction that moves mail here, or nil for a lane no triage verdict places mail in (Reply, or a rule
    /// that doesn't start with a category and has no contextual description). Important is the server's `high`
    /// importance; a category lane is the open category slug its rule starts with (or its canonical slug when
    /// configured contextually); Other is `other`.
    public var triageMove: TriageMove? {
        guard enabled else { return nil }
        if id == "important" { return TriageMove(importance: "high") }
        if id == Lane.other.id { return TriageMove(category: "other") }
        guard kind == .category else { return nil }
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("category:") {
            let value = String(trimmed.dropFirst("category:".count).prefix { !$0.isWhitespace && $0 != ")" }).lowercased()
            return Lane.isValidCategorySlug(value) ? TriageMove(category: value) : nil
        }
        if !(description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
           Lane.isValidCategorySlug(canonicalCategory) {
            return TriageMove(category: canonicalCategory)
        }
        return nil
    }
}

extension TriageMove {
    /// Built-in server triage categories (runtime `server.splits` may define additional valid slugs).
    public static let categories: Set<String> = ["person", "pitch", "code", "dev", "transactional", "newsletter", "marketing", "other"]
    /// Out of Important: the server's `normal` importance.
    public static let notImportant = TriageMove(importance: "normal")

    /// Effective move for a target: moving a thread out of Important (or out of Trash) into a category split
    /// also drops high importance so `$important` is cleared and the thread leaves Important cleanly.
    public func effective(for target: TriageTarget, defaultImportance: String? = nil) -> TriageMove {
        guard importance == nil, let cat = category, cat != "code",
              target.lanes.contains("important") || target.inTrash else { return self }
        let imp = defaultImportance ?? ((cat == "marketing" || cat == "newsletter") ? "low" : "normal")
        return TriageMove(category: cat, importance: imp)
    }
}

/// Captured pre-edit triage state of a thread so an optimistic local split move can roll back cleanly if the server refuses it.
public struct LocalTriageSnapshot: Sendable {
    struct EmailState: Sendable {
        var id: String
        var category: String?
        var importance: String?
        var rollupId: String?
        var keywords: Set<String>
        var mailboxes: Set<String>
    }
    var threadId: String
    var emails: [EmailState]
}

/// A sender rule the server proposes from what the user did (`TriageSuggestion`).
public struct TriageSuggestion: Sendable, Equatable, Identifiable {
    public var id: String
    public var sender: String
    public var category: String?
    public var importance: String?
    public var evidence: String
    public var createdAt: Date?

    public init(id: String, sender: String, category: String? = nil, importance: String? = nil, evidence: String = "",
                createdAt: Date? = nil) {
        self.id = id
        self.sender = sender
        self.category = category
        self.importance = importance
        self.evidence = evidence
        self.createdAt = createdAt
    }

    /// The suggestion as one line: "Newsletter", "Not important", "Important".
    public var verdict: String {
        let parts = [category.map(TriageSuggestion.categoryName), importance.map(TriageSuggestion.importanceName)].compactMap { $0 }
        return parts.isEmpty ? "No change" : parts.joined(separator: ", ")
    }

    public static func categoryName(_ c: String) -> String {
        switch c {
        case "transactional": "Commerce"
        case "newsletter": "Newsletters"
        case "pitch": "Pitches"
        case "dev": "Dev"
        default: c.prefix(1).uppercased() + c.dropFirst()
        }
    }

    public static func importanceName(_ i: String) -> String {
        switch i {
        case "high": "Important"
        case "low": "Low priority"
        default: "Not important"
        }
    }
}

public enum TriageLearningError: Error, Equatable, Sendable {
    /// The server doesn't advertise `Capability.triage`.
    case unsupported
    /// No stored message from the sender a suggestion names, which its acceptance needs.
    case noMessage
    case unsyncedSplits
    /// The server refused the call.
    case refused(type: String, description: String?)

    public var message: String {
        switch self {
        case .unsyncedSplits: "Sync or resolve the pending split changes before re-sorting."
        case .unsupported: "This server doesn't learn from corrections."
        case .noMessage: "There's no message from that sender on this device to teach from."
        case .refused("forbidden", _): "This sign-in can't teach the server."
        case .refused(_, let d?): "The server refused the change: \(d)."
        case .refused(let t, nil): "The server refused the change (\(t))."
        }
    }
}

/// A live read, scoped to this login and mailbox. The user's permission and deployment
/// availability are separate. A deployment can turn processing off without erasing consent.
public struct HostedProcessingConsent: Sendable, Equatable {
    static let key = "server.hostedProcessing"
    fileprivate let login: String
    fileprivate let account: String
    fileprivate let setting: String?
    fileprivate let state: String
    public let allowed: Bool
    public let available: Bool
}

extension AccountContext {
    public func hostedProcessingConsent() async throws -> HostedProcessingConsent {
        guard !closed, !isShared, try splitTemplates().version != nil else { throw ServerSettingsError.unsupported }
        let session = try await client.sessionIfNeeded()
        guard session.mailAccountHas(Capability.settings), session.mailAccountHas(Capability.triage),
              let account = session.mailAccountId else { throw ServerSettingsError.unsupported }
        var request = RequestBuilder()
        let query = request.add("Setting/query", ["accountId": .string(account), "filter": ["key": .string(HostedProcessingConsent.key)]])
        let get = request.add("Setting/get", ["accountId": .string(account), "#ids": query.ref("/ids")])
        let response = try await client.call(request)
        let result = try response.result(get)
        guard !closed, result["accountId"]?.string == account, let state = result["state"]?.string,
              let list = result["list"]?.array, list.count <= 1, result["notFound"]?.array?.isEmpty != false else {
            throw JMAPError.badResponse("missing processing consent")
        }
        let row = list.first
        if let row {
            guard row["key"]?.string == HostedProcessingConsent.key, row["id"]?.string != nil, row["value"]?.bool != nil else {
                throw JMAPError.badResponse("invalid processing consent")
            }
        }
        // Courier Server advertises its deployment switch on contextualImport.
        let available = session.selectedAccount?.accountCapabilities[Capability.triage]?["contextualImport"]?.bool == true
        return HostedProcessingConsent(login: id, account: account, setting: row?["id"]?.string, state: state,
                                       allowed: row?["value"]?.bool ?? false, available: available)
    }

    /// Only a deliberate action can change consent. Never replay an opt-in across a settings conflict.
    public func setHostedProcessing(_ allowed: Bool, replacing previous: HostedProcessingConsent) async throws {
        guard !closed, !isShared, previous.login == id, !allowed || previous.available,
              try await client.accountId() == previous.account else { throw ServerSettingsError.unsupported }
        guard allowed != previous.allowed else { return }
        var args: [String: JSONValue] = ["accountId": .string(previous.account), "ifInState": .string(previous.state)]
        if let setting = previous.setting {
            args["update"] = [setting: ["value": .bool(allowed)]]
        } else {
            args["create"] = ["consent": ["key": .string(HostedProcessingConsent.key), "value": .bool(allowed)]]
        }
        var request = RequestBuilder()
        let set = request.add("Setting/set", args)
        let result = try await client.call(request).result(set)
        let failure = result["notCreated"]?.object?.values.first ?? result["notUpdated"]?.object?.values.first
        if let failure {
            throw ServerSettingsError.refused(type: failure["type"]?.string ?? "unknown", description: failure["description"]?.string)
        }
        guard result["accountId"]?.string == previous.account,
              previous.setting.map({ result["updated"]?[$0] != nil }) ?? (result["created"]?["consent"]?["id"]?.string != nil) else {
            throw JMAPError.badResponse("unconfirmed processing consent")
        }
    }

    /// The server learns from corrections: it advertises triage.
    public func learnsTriage() async -> Bool {
        (try? await client.sessionIfNeeded().mailAccountHas(Capability.triage)) ?? false
    }

    /// Optimistically applies a split move in the local store so the thread moves immediately in the UI while
    /// `correctTriage` updates the server in the background. Returns a snapshot for `rollbackLocalTriage` on failure.
    public nonisolated func applyLocalTriage(threadId: String, emailId: String, move: TriageMove, restoreFromTrash: Bool = false) throws -> LocalTriageSnapshot {
        guard move.category != nil || move.importance != nil else {
            return LocalTriageSnapshot(threadId: threadId, emails: [])
        }
        let snapshot = try mail.write { db -> LocalTriageSnapshot in
            let rows = try Row.fetchAll(db, sql: "SELECT id, category, importance, rollup_id FROM email WHERE thread_id = ?", arguments: [threadId])
            var states: [LocalTriageSnapshot.EmailState] = []
            for r in rows {
                let eid: String = r["id"]
                states.append(.init(id: eid, category: r["category"], importance: r["importance"],
                                    rollupId: r["rollup_id"], keywords: try db.keywords(eid), mailboxes: try db.mailboxes(eid)))
            }
            if let c = move.category {
                try db.execute(sql: "UPDATE email SET category = ?, rollup_id = NULL WHERE id = ? AND category IS NOT ?", arguments: [c, emailId, c])
            }
            if let i = move.importance {
                try db.execute(sql: "UPDATE email SET importance = ? WHERE id = ?", arguments: [i, emailId])
                if i == "high" {
                    var kw = try db.keywords(emailId)
                    kw.insert("$important")
                    try db.setKeywords(emailId, kw)
                } else {
                    // Clear $important across every message in the thread so multi-message threads leave Important immediately.
                    for s in states {
                        if s.keywords.contains("$important") {
                            var kw = s.keywords
                            kw.remove("$important")
                            try db.setKeywords(s.id, kw)
                        }
                        if s.id != emailId, s.importance == "high" {
                            try db.execute(sql: "UPDATE email SET importance = ? WHERE id = ?", arguments: [i, s.id])
                        }
                    }
                }
            }
            if restoreFromTrash, let inbox = try db.mailboxId(role: "inbox") {
                let trash = try db.mailboxId(role: "trash")
                for s in states {
                    var boxes = s.mailboxes
                    if let trash, boxes.contains(trash) {
                        boxes.remove(trash)
                        boxes.insert(inbox)
                        try db.setMailboxes(s.id, boxes)
                    }
                }
            }
            try db.rebuildThreads([threadId])
            return LocalTriageSnapshot(threadId: threadId, emails: states)
        }
        hub.send(.threadsChanged([threadId]))
        return snapshot
    }

    /// Restores a thread's local triage state after a failed optimistic split move.
    public nonisolated func rollbackLocalTriage(_ snapshot: LocalTriageSnapshot) {
        guard !snapshot.emails.isEmpty else { return }
        try? mail.write { db in
            for s in snapshot.emails {
                try db.execute(sql: "UPDATE email SET category = ?, importance = ?, rollup_id = ? WHERE id = ?",
                               arguments: [s.category, s.importance, s.rollupId, s.id])
                try db.setKeywords(s.id, s.keywords)
                try db.setMailboxes(s.id, s.mailboxes)
            }
            try db.rebuildThreads([snapshot.threadId])
        }
        hub.send(.threadsChanged([snapshot.threadId]))
    }

    /// Corrects the triage of `emailId`, for that message alone or, with `.sender`, for all mail from its sender
    /// from now on. The server re-triages the message at once; the sync this starts brings it here.
    public func correctTriage(emailId: String, _ move: TriageMove, forSender: Bool) async throws {
        guard move.category != nil || move.importance != nil else { return }
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.triage) else { throw TriageLearningError.unsupported }
        var correction: [String: JSONValue] = ["emailId": .string(emailId), "scope": .string(forSender ? "sender" : "email")]
        if let c = move.category { correction["category"] = .string(c) }
        if let i = move.importance { correction["importance"] = .string(i) }
        var b = RequestBuilder()
        let set = b.add("TriageCorrection/set", ["accountId": .string(try await client.accountId()), "create": ["c": .object(correction)]])
        try Self.refusal(try await client.call(b).result(set), "notCreated")
        requestSync()
    }

    /// Tells the server a login code was copied or a login link was opened (`kind: "code-used"`), so it drops out
    /// of Important immediately and records a positive sender prior. Silently no-ops if unsupported or offline.
    public func reportCodeUsed(emailId: String) async {
        guard (try? await client.sessionIfNeeded().mailAccountHas(Capability.triage)) == true,
              let accountId = try? await client.accountId() else { return }
        var b = RequestBuilder()
        let set = b.add("TriageCorrection/set", [
            "accountId": .string(accountId),
            "create": ["c": ["emailId": .string(emailId), "kind": .string("code-used")]],
        ])
        if (try? await client.call(b).result(set)) != nil {
            requestSync()
        }
    }

    /// The server's pending sender suggestions, newest first.
    public func triageSuggestions() async throws -> [TriageSuggestion] {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.triage) else { throw TriageLearningError.unsupported }
        let session = try await client.sessionIfNeeded()
        let account = JSONValue.string(try await client.accountId())
        // Every page of the query, then each get within the server's limit.
        var ids: [String] = []
        while ids.count < 5_000 {
            var b = RequestBuilder()
            let q = b.add("TriageSuggestion/query", ["accountId": account, "position": .number(Double(ids.count)), "calculateTotal": true])
            let result = try await client.call(b).result(q)
            let page = result["ids"]?.array?.compactMap(\.string) ?? []
            ids += page
            let total = result["total"]?.int
            if page.isEmpty || total.map({ ids.count >= $0 }) ?? true { break }
        }
        // A suggestion made between pages shifts the next page back over one already listed: each is asked for once.
        var seen = Set<String>()
        ids = ids.filter { seen.insert($0).inserted }
        var list: [JSONValue] = []
        for chunk in ids.chunked(max(1, session.maxObjectsInGet)) {
            var b = RequestBuilder()
            let get = b.add("TriageSuggestion/get", ["accountId": account, "ids": .strings(chunk)])
            list += try await client.call(b).result(get)["list"]?.array ?? []
        }
        return list.compactMap { s -> TriageSuggestion? in
            guard let id = s["id"]?.string, let sender = s["sender"]?.string else { return nil }
            return TriageSuggestion(id: id, sender: sender, category: s["category"]?.string, importance: s["importance"]?.string,
                                    evidence: s["evidence"]?.string ?? "", createdAt: s["createdAt"]?.string.flatMap(JMAPDate.parse))
        }
        .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }

    /// Accepts a suggestion: a sender correction made on the newest stored message from its sender, which the server
    /// needs to name the sender, and which clears the suggestion.
    public func accept(_ s: TriageSuggestion) async throws {
        let sender = s.sender.lowercased()
        guard let emailId = try mail.read({ db in
            try String.fetchOne(db, sql: "SELECT id FROM email WHERE lower(from_email) = ? ORDER BY received_at DESC LIMIT 1",
                                arguments: [sender])
        }) else { throw TriageLearningError.noMessage }
        try await correctTriage(emailId: emailId, TriageMove(category: s.category, importance: s.importance), forSender: true)
    }

    /// Dismisses a suggestion. The server doesn't suggest the same again for 90 days.
    public func dismiss(_ s: TriageSuggestion) async throws {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.triage) else { throw TriageLearningError.unsupported }
        var b = RequestBuilder()
        let set = b.add("TriageSuggestion/set", ["accountId": .string(try await client.accountId()), "destroy": [.string(s.id)]])
        let result = try await client.call(b).result(set)
        // Already gone (accepted elsewhere, say) is what was asked for.
        if result["notDestroyed"]?.object?.values.first?["type"]?.string == "notFound" { return }
        try Self.refusal(result, "notDestroyed")
    }

    private static func refusal(_ result: JSONValue, _ key: String) throws {
        guard let r = result[key]?.object?.values.first else { return }
        throw TriageLearningError.refused(type: r["type"]?.string ?? "unknown", description: r["description"]?.string)
    }

    /// Dry-runs draft contextual split definitions against recent Inbox emails on the server (`Triage/previewSplits`)
    /// without changing stored classifications. Hosted previews are audited and count toward the daily budget.
    public func previewSplits(_ splits: [Lane], limit: Int = 15) async throws -> SplitPreviewResult {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.triage) else { throw TriageLearningError.unsupported }
        let encoded = try JSONEncoder.jmap.encode(splits)
        let splitsValue = try JSONDecoder.jmap.decode(JSONValue.self, from: encoded)
        var b = RequestBuilder()
        let call = b.add("Triage/previewSplits", [
            "accountId": .string(try await client.accountId()),
            "splits": splitsValue,
            "device": .string(SplitPreviewResult.device),
            "limit": .number(Double(max(1, min(25, limit)))),
        ])
        let res = try await client.call(b).result(call)
        let rawItems: [JSONValue] = res["items"]?.array ?? []
        let items = rawItems.compactMap { obj -> SplitPreviewItem? in
            guard let emailId = obj["emailId"]?.string else { return nil }
            return SplitPreviewItem(
                emailId: emailId,
                subject: obj["subject"]?.string ?? "(no subject)",
                from: obj["from"]?.string ?? "",
                currentCategory: obj["currentCategory"]?.string ?? "other",
                currentImportance: obj["currentImportance"]?.string ?? "normal",
                currentRollupId: obj["currentRollupId"]?.string,
                proposedCategory: obj["proposedCategory"]?.string ?? "other",
                proposedImportance: obj["proposedImportance"]?.string ?? "normal",
                proposedRollupId: obj["proposedRollupId"]?.string,
                confidence: obj["confidence"]?.double,
                actionRequired: obj["actionRequired"]?.bool ?? false,
                reason: obj["reason"]?.string ?? "",
                source: obj["source"]?.string ?? "stage0",
                changed: obj["changed"]?.bool ?? false,
                manuallyCorrected: obj["manuallyCorrected"]?.bool ?? false,
                matches: obj["matches"]?.array?.compactMap(\.string) ?? [],
                placements: obj["placements"]?.array?.compactMap { placement -> String? in
                    guard let name = placement["name"]?.string else { return nil }
                    return placement["rollup"]?.string.map { name + " · " + $0 } ?? name
                } ?? []
            )
        }
        return SplitPreviewResult(
            splitsVersion: res["splitsVersion"]?.string ?? "",
            model: res["model"]?.string ?? "",
            items: items,
            counts: res["counts"]?.object?.compactMapValues(\.int) ?? [:],
            overlap: res["overlap"]?.int
        )
    }

    /// Triggers a server-side background re-sort of Inbox mail using the active `server.splits` (`Triage/retriage`).
    public func retriageInbox(force: Bool = true, contextual: Bool = true) async throws -> RetriageResult {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.triage) else { throw TriageLearningError.unsupported }
        let account = try await client.accountId()
        // Saving splits persists locally first. Never spend the Inbox budget against stale server rules.
        guard try !hasSplitConflict() else { throw TriageLearningError.unsyncedSplits }
        if try mail.read({ try $0.meta(MetaKey.lanesPending) }) != nil {
            await syncLanesFromServer()
            guard try mail.read({ try $0.meta(MetaKey.lanesPending) }) == nil,
                  try !hasSplitConflict() else { throw TriageLearningError.unsyncedSplits }
        }
        var b = RequestBuilder()
        let call = b.add("Triage/retriage", [
            "accountId": .string(account),
            "force": .bool(force),
            "contextual": .bool(contextual),
        ])
        let res = try await client.call(b).result(call)
        requestSync()
        return RetriageResult(
            queued: res["queued"]?.bool ?? false,
            rulesVersion: res["rulesVersion"]?.int ?? 0,
            splitsVersion: res["splitsVersion"]?.string ?? ""
        )
    }
}

/// One message's before/after result from `Triage/previewSplits`.
public struct SplitPreviewItem: Sendable, Equatable, Identifiable {
    public var id: String { emailId }
    public var emailId: String
    public var subject: String
    public var from: String
    public var currentCategory: String
    public var currentImportance: String
    public var currentRollupId: String?
    public var proposedCategory: String
    public var proposedImportance: String
    public var proposedRollupId: String?
    public var confidence: Double?
    public var actionRequired: Bool
    public var reason: String
    public var source: String
    public var changed: Bool
    public var manuallyCorrected: Bool
    public var matches: [String]
    public var placements: [String]
}

public struct SplitPreviewResult: Sendable, Equatable {
    public var splitsVersion: String
    public var model: String
    public var items: [SplitPreviewItem]
    public var counts: [String: Int]
    public var overlap: Int?
    #if os(iOS)
    public static let device = "iPhone"
    #else
    public static let device = "mac"
    #endif
}

public struct RetriageResult: Sendable, Equatable {
    public var queued: Bool
    public var rulesVersion: Int
    public var splitsVersion: String
}

/// Where a thread's correction goes.
public struct TriageTarget: Sendable, Equatable {
    /// The message corrected: the newest inbox (or trashed) message someone else sent, not a draft.
    public var emailId: String
    public var threadId: String
    public var sender: String
    /// The lanes the thread is in now, by id.
    public var lanes: Set<String>
    /// True when the target lives in Trash (for reverse-training misclassified auto-routed mail).
    public var inTrash: Bool
    /// Current server triage category of `emailId`, if known.
    public var category: String?

    public init(emailId: String, threadId: String = "", sender: String, lanes: Set<String>, inTrash: Bool = false, category: String? = nil) {
        self.emailId = emailId
        self.threadId = threadId
        self.sender = sender
        self.lanes = lanes
        self.inTrash = inTrash
        self.category = category
    }
}

/// A lane a correction would move the thread to, and the correction.
public struct TriageOption: Sendable, Equatable {
    public var lane: Lane
    public var move: TriageMove
}

extension Database {
    /// Nil for a thread with no non-draft inbox or trash message from someone else.
    public func triageTarget(inThread threadId: String) throws -> TriageTarget? {
        func fetchIn(mailbox: String) throws -> Row? {
            try Row.fetchOne(self, sql: """
                SELECT e.id, e.from_email, e.category FROM email e
                WHERE e.thread_id = ? AND e.draft = 0 AND e.from_email IS NOT NULL AND e.from_email != ''
                  AND lower(e.from_email) NOT IN (SELECT lower(email) FROM identity)
                  AND EXISTS (SELECT 1 FROM email_mailbox m WHERE m.email_id = e.id AND m.mailbox_id = ?)
                ORDER BY e.received_at DESC LIMIT 1
                """, arguments: [threadId, mailbox])
        }
        if let inbox = try mailboxId(role: "inbox"), let r = try fetchIn(mailbox: inbox) {
            let lanes = try String.fetchAll(self, sql: "SELECT mailbox_id FROM thread_mailbox WHERE thread_id = ? AND mailbox_id LIKE 'lane:%'",
                                            arguments: [threadId])
            return TriageTarget(emailId: r["id"], threadId: threadId, sender: r["from_email"],
                                lanes: Set(lanes.map { String($0.dropFirst("lane:".count)) }),
                                inTrash: false, category: r["category"])
        }
        if let trash = try mailboxId(role: "trash"), let r = try fetchIn(mailbox: trash) {
            return TriageTarget(emailId: r["id"], threadId: threadId, sender: r["from_email"],
                                lanes: [], inTrash: true, category: r["category"])
        }
        return nil
    }

    /// The lanes the thread would move to if the target's triage were corrected to each lane's verdict, worked out
    /// with the lanes' own rules: a lane whose rule wants more than the verdict (a sender too, say), or a hidden one,
    /// isn't offered. A thread in Important can also be taken out of it. An enabled Newsletters split stays a training
    /// target even when hidden as a visible split, and trashed messages can be reverse-trained back into any visible split.
    public func triageOptions(for target: TriageTarget, inThread threadId: String) throws -> [TriageOption] {
        let allLanes = try lanes().filter(\.enabled)
        let trainNewsletters = allLanes.contains { $0.id == Lane.newslettersTraining.id && $0.canonicalCategory == "newsletter" }
        if target.inTrash {
            var out: [TriageOption] = []
            for lane in allLanes + [Lane.other] where lane.presentationHere != .hidden {
                guard let move = lane.triageMove else { continue }
                out.append(TriageOption(lane: lane, move: move))
            }
            if trainNewsletters, !out.contains(where: { $0.lane.id == Lane.newslettersTraining.id }), target.category != "newsletter" {
                out.append(TriageOption(lane: Lane.newslettersTraining, move: TriageMove(category: "newsletter", importance: "low")))
            }
            return out
        }
        guard let inbox = try mailboxId(role: "inbox") else { return [] }
        let compiled = try compiledLanes(), context = try ruleContext()
        let (facts, _) = try laneFacts(threadId, inbox: inbox, lanes: compiled)
        func placed(_ move: TriageMove) -> [String] {
            let demoting = move.importance != nil && move.importance != "high"
            return compiled.place(facts.map { f in
                var m = f.facts
                if f.id == target.emailId {
                    if let c = move.category { m.category = c }
                    if let i = move.importance {
                        m.importance = i
                        if i == "high" { m.keywords.insert("$important") } else { m.keywords.remove("$important") }
                    }
                } else if demoting {
                    m.keywords.remove("$important")
                    if m.importance == "high" { m.importance = move.importance }
                }
                return m
            }, context)
        }
        let notImportantLanes = target.lanes.contains("important") ? placed(.notImportant) : []
        var out: [TriageOption] = []
        for lane in allLanes + [Lane.other] where !target.lanes.contains(lane.id) {
            guard let rawMove = lane.triageMove else { continue }
            let move = rawMove.effective(for: target, defaultImportance: lane.defaultImportance)
            // When Not Important already drops this thread into Other (e.g. `person`), don't also offer Other
            // (which would overwrite its underlying category to `other`).
            if lane.id == Lane.other.id, notImportantLanes == [Lane.other.id] { continue }
            guard placed(move).contains(lane.id) else { continue }
            out.append(TriageOption(lane: lane, move: move))
        }
        if trainNewsletters, !out.contains(where: { $0.lane.id == Lane.newslettersTraining.id }), target.category != "newsletter" {
            out.append(TriageOption(lane: Lane.newslettersTraining, move: TriageMove(category: "newsletter", importance: "low")))
        }
        if target.lanes.contains("important"), let important = allLanes.first(where: { $0.id == "important" }),
           !placed(.notImportant).contains("important") {
            out.append(TriageOption(lane: important, move: .notImportant))
        }
        return out
    }
}
