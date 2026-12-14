import Foundation
import GRDB

/// A snapshot for the selected account only. The server rechecks each individual operation.
public struct MailboxAccess: Codable, Sendable, Equatable {
    public var writable: Bool
    public var mayMarkRead: Bool
    public var canDraft: Bool
    public var canSend: Bool
    public var primary: String?
    public var granted: [String]?
    var allowed: [String]?
    public var hasActivity: Bool
    // Optional fields keep existing mail.access snapshots readable across an upgrade.
    var shared: Bool?
    public var collaborationMemberId: String?
    var postAllowed: Bool?
    public var canPostNote: Bool { collaborationMemberId != nil && postAllowed == true }
    public var canDismiss: Bool { shared == true ? collaborationMemberId != nil : writable }

    static func initial(shared: Bool) -> Self {
        Self(writable: !shared, mayMarkRead: !shared, canDraft: !shared, canSend: !shared, hasActivity: false, shared: shared)
    }

    static func resolve(_ session: JMAPSession, mailboxes: [MailboxDTO], senders: SenderList?) -> Self {
        let shared = session.isShared
        let rights = mailboxes.compactMap(\.myRights)
        // Courier applies a single role to every folder. Intersect its rights for cross-folder commands.
        func allows(_ key: String) -> Bool {
            (!shared || (!mailboxes.isEmpty && rights.count == mailboxes.count)) &&
                rights.allSatisfy { $0[key] ?? !shared }
        }
        let writable = session.selectedAccount?.isReadOnly != true && allows("mayAddItems") &&
            allows("mayRemoveItems") && allows("maySetKeywords")
        let draft = writable && (!shared || senders != nil)
        let send = draft && allows("maySubmit") && session.mailAccountHas(Capability.submission) &&
            (!shared || (session.mailAccountHas(Capability.outbound) &&
                session.selectedAccount?.accountCapabilities[Capability.outbound]?["sharedDraftKey"]?.bool == true)) &&
            (senders.map { $0.sendEnabled && !$0.list.isEmpty && !$0.addresses.isEmpty } ?? true)
        let collaboration = shared && session.mailAccountHas(Capability.collaboration)
            ? session.selectedAccount?.accountCapabilities[Capability.collaboration] : nil
        let member = collaboration?["memberId"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        return Self(writable: writable, mayMarkRead: (shared ? member != nil : writable) && allows("maySetSeen"),
                    canDraft: draft, canSend: send, primary: senders?.primary,
                    granted: senders?.granted, allowed: senders?.addresses,
                    hasActivity: shared && session.mailAccountHas(Capability.activity), shared: shared,
                    collaborationMemberId: member, postAllowed: collaboration?["canPost"]?.bool)
    }
}

struct SenderList: Decodable {
    let accountId: String
    let sendEnabled: Bool
    let addresses: [String]
    let primary: String?
    let granted: [String]
    let list: [IdentityDTO]
}

public struct SharedActivity: Identifiable, Codable, Sendable, Equatable {
    public var id: Int { seq }
    public let seq: Int
    public let at: Int64
    public let actor, kind, item, op: String
    public let requestedBy: String?
    public struct Detail: Codable, Sendable, Equatable {
        public let keywords, mailboxes: [String]?
        public let state, email_id: String?
        public var draftReplaces: String? = nil
    }
    public let detail: Detail?

    /// A server-confirmed replacement stays identifiable after the original leaves the activity cache.
    public var previousDraftID: String? {
        guard kind == "Email", op == "c", detail?.keywords?.contains("$draft") == true,
              let old = detail?.draftReplaces, !old.isEmpty, old != item else { return nil }
        return old
    }

    /// A server job records acceptance. Older servers only credit the sender on creation.
    public func displayActor(in history: [Self]) -> String {
        guard kind == "EmailSubmission", detail?.state == "accepted" else { return actor }
        return requestedBy ?? history.first {
            $0.kind == kind && $0.item == item && $0.op == "c" && $0.seq <= seq
        }?.actor ?? actor
    }

    public func summary(after previous: Self?) -> String {
        if kind == "EmailSubmission" {
            return detail?.state == "accepted" ? "Sent a message" : "Submission • " + (detail?.state ?? "changed")
        }
        if kind == "Mailbox" {
            return op == "c" ? "Created a folder" : (op == "d" ? "Removed a folder" : "Folder details or counts changed")
        }
        let prior = previous.flatMap { $0.seq < seq && $0.item == item && $0.kind == kind ? $0.detail : nil }
        if kind == "Email", op == "c", detail?.keywords?.contains("$draft") == true {
            return previousDraftID == nil ? "Created a draft" : "Edited a draft"
        }
        if kind == "Email", op == "d", prior?.keywords?.contains("$draft") == true { return "Removed a draft" }
        if kind == "Email", op == "u", let old = prior, let now = detail {
            if let before = old.keywords, let after = now.keywords, before.contains("$seen") != after.contains("$seen") {
                return after.contains("$seen") ? "Marked read" : "Marked unread"
            }
            if let before = old.mailboxes, let after = now.mailboxes, Set(before) != Set(after) { return "Moved a message" }
        }
        return op == "c" ? "Created a message" : (op == "d" ? "Removed a message" : "Updated a message")
    }
}

extension Database {
    func mailboxAccess() throws -> MailboxAccess? {
        try meta("mail.access").map { try JSONDecoder.jmap.decode(MailboxAccess.self, from: Data($0.utf8)) }
    }
}

extension AccountContext {
    public nonisolated func mailboxAccess() -> MailboxAccess {
        if isSample {
            return MailboxAccess(writable: true, mayMarkRead: true, canDraft: true, canSend: false, hasActivity: false)
        }
        return (try? mail.read { try $0.mailboxAccess() }) ?? .initial(shared: isShared)
    }

    func refreshAccountAccess() async throws {
        let session = try await (isShared ? client.fetchSession() : client.sessionIfNeeded())
        guard let id = session.mailAccountId else { throw JMAPError.badResponse("Missing mail account") }
        var b = RequestBuilder()
        let boxes = isShared ? b.add("Mailbox/get", ["accountId": .string(id), "ids": .null, "properties": ["id", "name", "myRights"]]) : nil
        let supports = session.mailAccountHas(Capability.outbound) &&
            session.selectedAccount?.accountCapabilities[Capability.outbound]?["senderAccess"]?.bool == true
        if supports { b.using.insert(Capability.outbound) }
        let sender = supports ? b.add("Sender/get", ["accountId": .string(id)]) : nil
        var list: SenderList?
        var folders: [MailboxDTO] = []
        if boxes != nil || sender != nil {
            let result = try await client.call(b)
            if let boxes { folders = try result.result(boxes, as: GetDTO<MailboxDTO>.self).list }
            if let sender {
                list = try result.result(sender, as: SenderList.self)
                guard list?.accountId == id else { throw JMAPError.badResponse("Wrong sender account") }
            }
        }
        guard !closed else { throw CancellationError() }
        let value = MailboxAccess.resolve(session, mailboxes: folders, senders: list)
        let changed = try mail.write { db in
            let old = try db.mailboxAccess()
            if isShared, try db.meta("collaboration.owner") != value.collaborationMemberId {
                try db.setMeta("collaboration.owner", value.collaborationMemberId)
                try db.execute(sql: "DELETE FROM collaboration")
                try db.setMeta("collaboration.members", nil)
            }
            if value.collaborationMemberId != nil, try db.meta("collaboration.session") != session.state {
                // A newly added member may not have touched any mail yet.
                try db.execute(sql: "UPDATE collaboration SET dirty = 1")
                try db.setMeta("collaboration.session", session.state)
            }
            let identities = try db.identities()
            for identity in list?.list ?? [] { try db.upsertIdentity(identity) }
            if old != value {
                try db.setMeta("mail.access", String(decoding: try JSONEncoder.jmap.encode(value), as: UTF8.self))
            }
            return try old != value || identities != db.identities()
        }
        if changed { emit(.accessChanged) }
    }

    public nonisolated func sharedActivity() throws -> [SharedActivity] {
        try mail.read { db in
            guard let text = try db.meta("mail.activity") else { return [] }
            return try JSONDecoder.jmap.decode([SharedActivity].self, from: Data(text.utf8))
        }
    }

    func refreshSharedActivity() async throws {
        guard isShared, mailboxAccess().hasActivity else { return }
        let id = try await client.accountId()
        var rows = try sharedActivity()
        struct Page: Decodable { let accountId: String; let list: [SharedActivity] }
        // Bound catch-up work per poll. A cursor is committed only with its corresponding rows.
        for _ in 0..<5 {
            let after = rows.last?.seq ?? 0
            var b = RequestBuilder()
            let query = b.add("Activity/query", ["accountId": .string(id), "after": .number(Double(after))])
            let page = try await client.call(b).result(query, as: Page.self)
            guard !closed, page.accountId == id, !page.list.isEmpty else { return }
            for row in page.list {
                guard row.seq > (rows.last?.seq ?? 0) else { throw JMAPError.badResponse("Invalid activity order") }
                rows.append(row)
            }
            rows = Array(rows.suffix(200))
            let text = String(decoding: try JSONEncoder.jmap.encode(rows), as: UTF8.self)
            try mail.write { try $0.setMeta("mail.activity", text) }
            emit(.activityChanged)
            if page.list.count < 200 { break }
        }
    }
}
