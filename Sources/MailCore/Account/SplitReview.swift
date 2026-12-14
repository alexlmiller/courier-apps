import Foundation
import GRDB

/// A server-selected review batch. Prediction, confidence and the competing decision stay on the server.
public struct SplitReview: Codable, Sendable, Equatable {
    public struct Group: Codable, Identifiable, Sendable, Equatable {
        public let id: String
        public let name: String
    }
    public struct Choice: Codable, Identifiable, Sendable, Equatable {
        public let category: String
        public let name: String
        public let groups: [Group]
        public var id: String { category }
    }
    public struct Item: Codable, Identifiable, Sendable, Equatable {
        public let emailId: String
        public let revision: String
        public let day: Int
        public let cohort: String
        public let sender: String
        public let subject: String
        public let preview: String
        public let receivedAt: Int64
        public var id: String { emailId }
    }
    public struct Breakdown: Codable, Sendable, Equatable {
        public let name: String?
        public let total: Int
        public let correct: Int
    }
    public struct Stats: Codable, Sendable, Equatable {
        public let sampled, reviewed, correct, skipped, practice: Int
        public let missedImportant, importanceRated, groupsRated, wrongGroups: Int
        public let falseNewsletters, wrongForwards, wrongDisposals: Int
        public let bySplit, byModel, bySender: [Breakdown]
    }
    public struct Gate: Codable, Sendable, Equatable {
        public let total, days, wins, losses: Int
        public let active: Bool
    }
    public let accountId: String
    public let version: String
    public let today: Int
    public fileprivate(set) var choices: [Choice]
    public var items: [Item]
    public let stats: Stats
    public let gate: Gate
    public let groupGate: Gate?
}

public struct ReviewAnswer: Sendable, Codable {
    public let answerId: String
    let accountId, emailId, revision: String
    let day: Int
    let category, groupId: String?
    let groupRated: Bool
    let important: Bool?

    public init(accountId: String, item: SplitReview.Item, category: String?, groupId: String? = nil,
                groupRated: Bool = false, important: Bool? = nil) {
        self.accountId = accountId
        emailId = item.emailId
        day = item.day
        revision = item.revision
        answerId = UUID().uuidString
        self.category = category
        self.groupId = groupId
        self.groupRated = groupRated
        self.important = important
    }

    var arguments: [String: JSONValue] {
        var values: [String: JSONValue] = [
            "accountId": .string(accountId), "emailId": .string(emailId), "revision": .string(revision),
            "answerId": .string(answerId), "day": .number(Double(day)), "category": category.map(JSONValue.string) ?? .null,
        ]
        if groupRated { values["groupId"] = groupId.map(JSONValue.string) ?? .null }
        if let important { values["important"] = .bool(important) }
        return values
    }
}

private enum ReviewKeys {
    static let batch = "review.batch.v1"
    static let pending = "review.outbox.v1"
    static let conflicts = "review.conflicts.v1"
}

private extension Database {
    func reviewAnswers() throws -> [ReviewAnswer] {
        guard let raw = try meta(ReviewKeys.pending) else { return [] }
        return try JSONDecoder().decode([ReviewAnswer].self, from: Data(raw.utf8))
    }

    func setAnswers(_ answers: [ReviewAnswer]) throws {
        try setMeta(ReviewKeys.pending, answers.isEmpty ? nil : String(decoding: JSONEncoder().encode(answers), as: UTF8.self))
    }
}

extension AccountContext {
    public func supportsSplitReview() async -> Bool {
        guard !closed, let session = try? await client.sessionIfNeeded(), let id = session.mailAccountId else { return false }
        return session.mailAccountHas(Capability.triage) &&
            session.accounts[id]?.accountCapabilities[Capability.triage]?["splitReview"]?.bool == true
    }

    public func cachedReview() throws -> SplitReview? {
        guard !closed, let raw = try mail.read({ try $0.meta(ReviewKeys.batch) }) else { return nil }
        var batch = try JSONDecoder().decode(SplitReview.self, from: Data(raw.utf8))
        guard try work.serverAccountId() == batch.accountId else { return nil }
        let pending = try work.pool.read { try $0.reviewAnswers() }
        let queued = Set(pending.map(\.emailId))
        // A cached batch can outlive a local edit. Keep hidden categories available for training,
        // but never offer a disabled or deleted category or group on a versioned server.
        if let active = try mail.read({ db -> [Lane]? in
            guard try db.meta(LaneSync.starterVersion) != nil else { return nil }
            return try db.lanes().filter { $0.enabled && $0.kind == .category }
        }) {
            batch.choices = batch.choices.compactMap { choice in
                if choice.category == "other" { return choice }
                guard let lane = active.first(where: { $0.canonicalCategory == choice.category }) else { return nil }
                let groups = choice.groups.filter { group in lane.rollups.contains { $0.enabled && $0.id == group.id } }
                return SplitReview.Choice(category: choice.category, name: lane.name, groups: groups)
            }
        }
        batch.items.removeAll { queued.contains($0.emailId) }
        return batch
    }

    public func queueReviewAnswer(_ answer: ReviewAnswer) throws {
        guard !closed, try work.serverAccountId() == answer.accountId else { throw TriageLearningError.unsupported }
        // Only identifiers and labels belong in durable work. The preview stays in the disposable cache.
        try work.pool.write { db in
            var queue = try db.reviewAnswers()
            guard !queue.contains(where: { $0.emailId == answer.emailId }) else { throw JMAPError.method(type: "stateMismatch", description: nil) }
            queue.append(answer)
            try db.setAnswers(queue)
        }
        requestSyncIfAwake()
    }

    public func reviewPendingCount() throws -> Int { try work.pool.read { try $0.reviewAnswers().count } }

    public func takeReviewConflicts() throws -> Int {
        try work.pool.write { db in
            let count = Int(try db.meta(ReviewKeys.conflicts) ?? "") ?? 0
            if count > 0 { try db.setMeta(ReviewKeys.conflicts, nil) }
            return count
        }
    }

    /// One serial drain per account. A lost response retries the same answer ID.
    func flushReviewAnswers() async throws {
        guard !closed, !reviewFlushing, try reviewPendingCount() > 0 else { return }
        reviewFlushing = true
        defer { reviewFlushing = false }
        guard await supportsSplitReview() else { return }
        let id = try await client.accountId()
        while !closed, !Task.isCancelled, let next = try await work.pool.read({ try $0.reviewAnswers().first }) {
            guard next.accountId == id else { throw TriageLearningError.unsupported }
            var request = RequestBuilder()
            let ref = request.add("Triage/answer", next.arguments)
            var stale = false
            do {
                let reply = try await client.call(request).result(ref)
                guard reply["accountId"]?.string == id, reply["emailId"]?.string == next.emailId, reply["accepted"]?.bool == true
                else { throw JMAPError.badResponse("Unconfirmed split review") }
            } catch JMAPError.method(let type, _) where ["stateMismatch", "notFound", "invalidArguments"].contains(type) {
                stale = true
            }
            guard !closed else { return }
            reviewGeneration += 1
            try mail.write { db in
                if let raw = try db.meta(ReviewKeys.batch), var batch = try? JSONDecoder().decode(SplitReview.self, from: Data(raw.utf8)) {
                    batch.items.removeAll { $0.emailId == next.emailId }
                    try db.setMeta(ReviewKeys.batch, String(decoding: JSONEncoder().encode(batch), as: UTF8.self))
                }
            }
            try await work.pool.write { [stale] db in
                try db.setAnswers(db.reviewAnswers().filter { $0.answerId != next.answerId })
                if stale {
                    let n = Int(try db.meta(ReviewKeys.conflicts) ?? "") ?? 0
                    try db.setMeta(ReviewKeys.conflicts, String(n + 1))
                }
            }
        }
    }

    public func refreshReview() async throws -> SplitReview? {
        guard !closed, await supportsSplitReview() else { throw TriageLearningError.unsupported }
        try await recordServerAccount()
        try await flushReviewAnswers()
        guard !reviewFlushing else { return try cachedReview() }
        reviewGeneration += 1
        let generation = reviewGeneration
        let id = try await client.accountId()
        var request = RequestBuilder()
        let ref = request.add("Triage/review", ["accountId": .string(id)])
        let response = try await client.call(request).result(ref)
        let data = try JSONEncoder().encode(response)
        let batch = try JSONDecoder().decode(SplitReview.self, from: data)
        guard !closed, batch.accountId == id else { throw JMAPError.badResponse("Different review account") }
        guard generation == reviewGeneration else { return try cachedReview() }
        try mail.write { try $0.setMeta(ReviewKeys.batch, String(decoding: data, as: UTF8.self)) }
        return try cachedReview()
    }
}

#if DEBUG
extension SplitReview {
    public static let sample = SplitReview(
        accountId: "acct", version: "demo", today: 100,
        choices: [
            Choice(category: "dev", name: "Dev", groups: [Group(id: "ci", name: "Builds")]),
            Choice(category: "admin", name: "Admin", groups: []),
            Choice(category: "transactional", name: "Receipts", groups: []),
            Choice(category: "marketing", name: "Marketing", groups: []),
            Choice(category: "pitch", name: "Pitches", groups: []),
            Choice(category: "newsletter", name: "Newsletters", groups: []),
            Choice(category: "other", name: "Other", groups: [])
        ],
        items: [
            Item(emailId: "test-1", revision: "r1", day: 99, cohort: "random", sender: "Builds <notifications@ci.example>",
                 subject: "Trail Log · Build 184 succeeded", preview: "All checks passed on main. The new build is ready for internal testing.", receivedAt: 0),
            Item(emailId: "test-2", revision: "r2", day: 99, cohort: "practice", sender: "Notes <editor@weekly.example>",
                 subject: "This week in design", preview: "A closer look at the typography of trail maps.", receivedAt: 0)
        ],
        stats: Stats(sampled: 60, reviewed: 58, correct: 55, skipped: 1, practice: 9, missedImportant: 0, importanceRated: 5,
                     groupsRated: 7, wrongGroups: 1, falseNewsletters: 0, wrongForwards: 0, wrongDisposals: 0,
                     bySplit: [], byModel: [], bySender: []),
        gate: Gate(total: 58, days: 4, wins: 3, losses: 0, active: false),
        groupGate: Gate(total: 7, days: 3, wins: 1, losses: 0, active: false)
    )
}
#endif
