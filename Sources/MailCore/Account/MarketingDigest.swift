import Foundation

/// One highlighted pick from the daily MarketingDigest ("what might actually be interesting").
public struct MarketingDigestHighlight: Sendable, Codable, Equatable, Identifiable {
    public var id: String { emailId }
    public var emailId: String
    public var threadId: String
    public var sender: String
    public var subject: String
    public var summary: String
    public var reason: String

    public init(emailId: String, threadId: String, sender: String, subject: String, summary: String, reason: String) {
        self.emailId = emailId
        self.threadId = threadId
        self.sender = sender
        self.subject = subject
        self.summary = summary
        self.reason = reason
    }
}

/// One plain-text summary entry in the daily MarketingDigest.
public struct MarketingDigestItem: Sendable, Codable, Equatable, Identifiable {
    public var id: String { emailId }
    public var emailId: String
    public var threadId: String
    public var sender: String
    public var subject: String
    public var summary: String

    public init(emailId: String, threadId: String, sender: String, subject: String, summary: String) {
        self.emailId = emailId
        self.threadId = threadId
        self.sender = sender
        self.subject = subject
        self.summary = summary
    }
}

/// Server-generated daily recap of marketing mail (cf-mail-server `docs/extensions/triage.md`).
public struct MarketingDigest: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var date: String
    public var windowStart: String
    public var windowEnd: String
    public var createdAt: String
    public var totalCount: Int
    public var eligibleCount: Int
    public var vetoedCount: Int
    public var aiUsed: Bool
    public var dismissed: Bool
    public var highlights: [MarketingDigestHighlight]
    public var items: [MarketingDigestItem]

    public init(
        id: String,
        date: String,
        windowStart: String,
        windowEnd: String,
        createdAt: String,
        totalCount: Int,
        eligibleCount: Int,
        vetoedCount: Int,
        aiUsed: Bool,
        dismissed: Bool,
        highlights: [MarketingDigestHighlight],
        items: [MarketingDigestItem]
    ) {
        self.id = id
        self.date = date
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.createdAt = createdAt
        self.totalCount = totalCount
        self.eligibleCount = eligibleCount
        self.vetoedCount = vetoedCount
        self.aiUsed = aiUsed
        self.dismissed = dismissed
        self.highlights = highlights
        self.items = items
    }

    static func decode(_ value: JSONValue) -> MarketingDigest? {
        guard let data = try? JSONEncoder.jmap.encode(value) else { return nil }
        return try? JSONDecoder.jmap.decode(MarketingDigest.self, from: data)
    }
}

extension AccountContext {
    /// Fetches the most recent MarketingDigest from the server, or nil when unsupported or none exists.
    public func latestMarketingDigest() async throws -> MarketingDigest? {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.triage) else { return nil }
        let account = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let q = b.add("MarketingDigest/query", [
            "accountId": account,
            "sort": [.object(["property": .string("created"), "isAscending": .bool(false)])],
            "limit": .number(1),
        ])
        let g = b.add("MarketingDigest/get", [
            "accountId": account,
            "#ids": q.ref("/ids"),
        ])
        let resp = try await client.call(b)
        _ = try resp.result(q)
        guard let first = try resp.result(g)["list"]?.array?.first else { return nil }
        return MarketingDigest.decode(first)
    }

    /// Asks the server to generate or refresh today's MarketingDigest now.
    public func generateMarketingDigest(windowHours: Int = 48) async throws -> MarketingDigest? {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.triage) else { return nil }
        let account = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let gen = b.add("MarketingDigest/generate", [
            "accountId": account,
            "windowHours": .number(Double(windowHours)),
        ])
        let resp = try await client.call(b)
        guard let value = try resp.result(gen)["digest"] else { return nil }
        return MarketingDigest.decode(value)
    }

    /// Marks a MarketingDigest dismissed on the server so all devices hide it.
    public func dismissMarketingDigest(id: String) async throws {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.triage) else { return }
        let account = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let set = b.add("MarketingDigest/set", [
            "accountId": account,
            "update": [id: ["dismissed": .bool(true)]],
        ])
        _ = try await client.call(b).result(set)
    }
}
