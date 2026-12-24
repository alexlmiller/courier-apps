import Foundation

public struct EmailAddress: Sendable, Codable, Hashable {
    public var name: String?
    public var email: String

    public init(name: String? = nil, email: String) {
        self.name = name
        self.email = email
    }

    /// The name, unless it is itself an address other than this one (`"billing@x" <outside@x>`): then the address,
    /// so a name can't pass one mailbox off as another. The domain folds; the local part only as written.
    public var displayName: String {
        guard let name, !name.isEmpty else { return email }
        // Any `@` in a name that isn't exactly this address, bare or bracketed: `"Sales Team"@x`, `billing@x via Y`.
        if name.contains("@"), Self.claimedAddress(name).map({ Self.fold($0) != Self.fold(email) }) ?? true { return email }
        return name
    }

    /// The name, if it reads as an address, is this one: the name can't pass the mailbox off as another.
    public var namesItsAddress: Bool {
        guard let n = name, n.contains("@") else { return true }
        return Self.claimedAddress(n).map { Self.fold($0) == Self.fold(email) } ?? false
    }

    /// One word with an `@`: a name that reads as an address, not one that mentions one.
    static func looksLikeAddress(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        return n.contains("@") && !n.contains(where: \.isWhitespace)
    }

    /// The address a name passes itself off as: the name itself when it is one word with an `@`, else one written
    /// in it in brackets (`Pat <pat@x>`).
    static func claimedAddress(_ name: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespaces)
        // One claim only: a name with two addresses in it claims neither.
        guard n.filter({ $0 == "@" }).count == 1 else { return nil }
        if looksLikeAddress(n) { return n }
        guard let lt = n.lastIndex(of: "<"), let gt = n[lt...].firstIndex(of: ">") else { return nil }
        let inner = n[n.index(after: lt)..<gt].trimmingCharacters(in: .whitespaces)
        return inner.contains("@") ? inner : nil
    }

    static func fold(_ e: String) -> [Unicode.Scalar] {
        guard let at = e.lastIndex(of: "@") else { return Array(e.unicodeScalars) }
        return Array((e[..<at] + e[at...].lowercased()).unicodeScalars)
    }
}

/// `Mailbox` (RFC 8621 section 2).
public struct MailboxDTO: Sendable, Codable, Hashable {
    public var id: String
    public var name: String
    public var parentId: String?
    public var role: String?
    public var sortOrder: Int?
    public var totalEmails: Int?
    public var unreadEmails: Int?
    public var myRights: [String: Bool]? = nil
}

/// The metadata of an `Email` (RFC 8621 section 4), without bodies.
public struct EmailDTO: Sendable, Codable, Hashable {
    public var id: String
    public var blobId: String?
    public var threadId: String?
    public var mailboxIds: [String: Bool]?
    public var keywords: [String: Bool]?
    public var size: Int?
    public var receivedAt: Date?
    public var messageId: [String]?
    public var inReplyTo: [String]?
    public var references: [String]?
    public var from: [EmailAddress]?
    public var to: [EmailAddress]?
    public var cc: [EmailAddress]?
    public var bcc: [EmailAddress]?
    public var replyTo: [EmailAddress]?
    public var subject: String?
    public var sentAt: Date?
    public var hasAttachment: Bool?
    public var preview: String?
    public var listId: String?
    public var listUnsubscribe: String?
    public var precedence: String?
    public var autoSubmitted: String?
    public var draftId: String?
    /// The server's triage, when it advertises `Capability.triage`. Null for junk and mail from before triage.
    public var triage: TriageDTO?
    /// The server's validated authentication, when it advertises `Capability.facts`.
    public var authResult: AuthResultDTO?
    /// What the server's iMIP did with the message's calendar part, when it advertises `Capability.facts`.
    public var calendarEvent: CalendarEventFactDTO?

    enum CodingKeys: String, CodingKey {
        case id, blobId, threadId, mailboxIds, keywords, size, receivedAt, messageId, inReplyTo, references
        case from, to, cc, bcc, replyTo, subject, sentAt, hasAttachment, preview
        case listId = "header:List-Id:asText"
        case listUnsubscribe = "header:List-Unsubscribe:asText"
        case precedence = "header:Precedence:asText"
        case autoSubmitted = "header:Auto-Submitted:asText"
        case draftId = "header:X-Draft-Id:asText"
        case triage, authResult, calendarEvent
    }

    /// Properties fetched for a new message from any server: everything the list and rules need, and no body.
    public static let metadataProperties: [String] = CodingKeys.allNames.filter { !["triage", "authResult", "calendarEvent"].contains($0) }

    /// `metadataProperties`, plus the server's own facts where it advertises them. A server answers a property it
    /// doesn't know with an error, so these are asked for only then.
    public static func metadataProperties(for session: JMAPSession) -> [String] {
        metadataProperties + (session.mailAccountHas(Capability.triage) ? ["triage"] : []) + (session.mailAccountHas(Capability.facts) ? ["authResult", "calendarEvent"] : [])
    }

    /// The standard properties that change on an existing Email.
    public static let mutableProperties = ["id", "mailboxIds", "keywords"]

    /// `mutableProperties`, plus the server's triage where it advertises it: a re-triage rewrites it. `authResult` is
    /// set at delivery and never changes. `calendarEvent` is null until the server's iMIP has run, which changes the
    /// Email.
    public static func mutableProperties(for session: JMAPSession) -> [String] {
        mutableProperties + (session.mailAccountHas(Capability.triage) ? ["triage"] : [])
            + (session.mailAccountHas(Capability.facts) ? ["calendarEvent"] : [])
    }
}

extension EmailDTO.CodingKeys: CaseIterable {
    static var allNames: [String] { allCases.map(\.rawValue) }
}

/// cf-mail-server's triage of one Email (`docs/extensions/triage.md`).
public struct TriageDTO: Sendable, Codable, Hashable {
    public var importance: String?
    public var reason: String?
    public var category: String?
    public var keyFacts: [KeyFactDTO]?
    public var order: PurchaseOrder?
    public var messageType: String?
    public var subjectKey: String?
    public var state: String?
    public var rollupId: String?
    public var splitsVersion: String?
    public var aiModel: String?
    public var aiConfidence: Double?

    public init(importance: String? = nil, reason: String? = nil, category: String? = nil, keyFacts: [KeyFactDTO]? = nil,
                order: PurchaseOrder? = nil,
                messageType: String? = nil, subjectKey: String? = nil, state: String? = nil,
                rollupId: String? = nil, splitsVersion: String? = nil, aiModel: String? = nil, aiConfidence: Double? = nil) {
        self.importance = importance
        self.reason = reason
        self.category = category
        self.keyFacts = keyFacts
        self.order = order
        self.messageType = messageType
        self.subjectKey = subjectKey
        self.state = state
        self.rollupId = rollupId
        self.splitsVersion = splitsVersion
        self.aiModel = aiModel
        self.aiConfidence = aiConfidence
    }

    var keyCodeFact: KeyFactDTO? { keyFacts?.first { $0.kind == "code" } }
    /// The digits of the sign-in code key fact, or "" when the server triaged the message and found none.
    var keyCode: String { keyCodeFact.map { SignInCode.normalized($0.value) } ?? "" }
    var keyCodeConfidence: String? { keyCodeFact?.confidence?.lowercased() }
    var loginLinkFact: KeyFactDTO? { keyFacts?.first { $0.kind == "loginLink" && SignInLink.clean($0.value) != nil } }
    var loginLink: String? { loginLinkFact.flatMap { SignInLink.clean($0.value)?.absoluteString } }
    var loginLinkConfidence: String? { loginLinkFact?.confidence?.lowercased() }
    var loginLinkKind: String? { loginLinkFact?.linkKind }
}

// An incompatible optional order projection must never block sync of the rest of an Email page.
private extension KeyedDecodingContainer {
    func decodeIfPresent(_ type: PurchaseOrder.Type, forKey key: Key) -> PurchaseOrder? {
        try? decode(type, forKey: key)
    }
}

public struct KeyFactDTO: Sendable, Codable, Hashable {
    public var kind: String
    public var value: String
    /// Omitted (nil) for sure detections, `"probable"` for copy-chip-only candidates.
    public var confidence: String?
    /// For `loginLink`: `"verify"`, `"reset"`, or `"subscribe"` (omitted for sign-in links).
    public var linkKind: String?

    public init(kind: String, value: String, confidence: String? = nil, linkKind: String? = nil) {
        self.kind = kind
        self.value = value
        self.confidence = confidence
        self.linkKind = linkKind
    }
}

/// The first `Authentication-Results` field, as the server validated it (`docs/extensions/facts.md`).
public struct AuthResultDTO: Sendable, Codable, Hashable {
    public var spf: String?
    public var dkim: String?
    public var dmarc: String?
    public var dmarcPolicy: String?
    public var headerFrom: String?
}

/// cf-mail-server's `Email.calendarEvent` (`docs/extensions/facts.md`): the invitation's UID and method, and
/// whether iMIP applied it.
public struct CalendarEventFactDTO: Sendable, Codable, Hashable {
    public var uid: String?
    public var method: String?
    public var applied: Bool?
    public var detail: String?
    public var calendar: String?
    public var name: String?
}

/// A body part as `Email/get` returns it in `textBody` and `htmlBody`.
public struct BodyPartDTO: Sendable, Codable, Hashable {
    public var partId: String?
    public var blobId: String?
    public var type: String?
    public var name: String?
    public var size: Int?
    public var disposition: String?
    public var cid: String?
}

public struct BodyValueDTO: Sendable, Codable, Hashable {
    public var value: String
    public var isTruncated: Bool?
}

public struct EmailBodyDTO: Sendable, Codable {
    public var id: String
    public var textBody: [BodyPartDTO]?
    public var htmlBody: [BodyPartDTO]?
    public var attachments: [BodyPartDTO]?
    public var bodyValues: [String: BodyValueDTO]?
}

/// `Identity` (RFC 8621 section 6).
public struct IdentityDTO: Sendable, Codable, Hashable {
    public var id: String
    public var name: String?
    public var email: String
    public var textSignature: String?
    public var htmlSignature: String?

    public init(id: String, name: String? = nil, email: String, textSignature: String? = nil, htmlSignature: String? = nil) {
        self.id = id
        self.name = name
        self.email = email
        self.textSignature = textSignature
        self.htmlSignature = htmlSignature
    }
}

/// A pending delayed or scheduled send (`HOLDUNTIL` / `HOLDFOR`), with display metadata for listing and cancellation.
public struct ScheduledSubmission: Sendable, Hashable, Identifiable {
    public var id: String { submissionId }
    public var submissionId: String
    public var emailId: String
    public var threadId: String?
    public var subject: String
    public var recipients: [EmailAddress]
    public var sendAt: Date
    public var undoStatus: String?
    public var sendState: String?

    public init(submissionId: String, emailId: String, threadId: String? = nil, subject: String = "",
                recipients: [EmailAddress] = [], sendAt: Date, undoStatus: String? = nil, sendState: String? = nil) {
        self.submissionId = submissionId
        self.emailId = emailId
        self.threadId = threadId
        self.subject = subject
        self.recipients = recipients
        self.sendAt = sendAt
        self.undoStatus = undoStatus
        self.sendState = sendState
    }
}

/// `Snooze` (`docs/extensions/snooze.md`).
public struct SnoozeDTO: Sendable, Codable, Hashable {
    public var id: String
    public var threadId: String
    public var until: Date
    public var returnOnReply: Bool?
    public var reminder: Bool?
    public var followUp: Bool?

    public init(id: String, threadId: String, until: Date, returnOnReply: Bool? = true, reminder: Bool? = false, followUp: Bool? = false) {
        self.id = id
        self.threadId = threadId
        self.until = until
        self.returnOnReply = returnOnReply
        self.reminder = reminder
        self.followUp = followUp
    }
}

/// A snoozed thread or follow-up reminder, paired with its thread summary row for first-class Snoozed views.
public struct SnoozedThread: Sendable, Hashable, Identifiable {
    public var id: String { thread.id }
    public var thread: ThreadSummary
    public var until: Date
    public var remindOnly: Bool
    public var snoozeId: String?

    public init(thread: ThreadSummary, until: Date, remindOnly: Bool, snoozeId: String? = nil) {
        self.thread = thread
        self.until = until
        self.remindOnly = remindOnly
        self.snoozeId = snoozeId
    }
}

/// `EmailSubmission` (RFC 8621 section 7), the parts the client mirrors.
public struct SubmissionDTO: Sendable, Codable, Hashable {
    public var id: String
    public var emailId: String?
    public var threadId: String?
    public var identityId: String?
    public var undoStatus: String?
    public var sendAt: Date?
    /// The outbound extension's state, when the server advertises it: `queued`, `held`, `sending`, `accepted`,
    /// `failed`, `unknown` or `canceled` (cf-mail-server `docs/extensions/outbound.md`).
    public var sendState: String?
    public var sendError: String?
    /// The server's own Sent copy, which replaces the submitted Email once the send is accepted.
    public var sentEmailId: String?
    /// With the tracking extension: `notTracked`, `noSignal`, `possibleOpen` or `automaticLoad`
    /// (cf-mail-server `docs/extensions/tracking.md`).
    public var trackingState: String? = nil
    /// With the tracking extension: false once tracking was stopped (`track: false`) or never asked for.
    public var track: Bool? = nil
}

/// `Foo/changes` (RFC 8620 section 5.2).
public struct ChangesDTO: Sendable, Codable {
    public var oldState: String
    public var newState: String
    public var hasMoreChanges: Bool
    public var created: [String]
    public var updated: [String]
    public var destroyed: [String]
}

public struct GetDTO<T: Decodable & Sendable>: Sendable, Decodable {
    public var state: String
    public var list: [T]
    public var notFound: [String]?
}

public struct QueryDTO: Sendable, Codable {
    public var ids: [String]
    public var position: Int?
    public var total: Int?
    public var queryState: String?
}

/// `Foo/set` (RFC 8620 section 5.3).
public struct SetDTO: Sendable, Decodable {
    public struct SetError: Sendable, Decodable, Hashable {
        public var type: String
        public var description: String?
    }

    public var newState: String?
    public var created: [String: JSONValue]?
    public var updated: [String: JSONValue?]?
    public var destroyed: [String]?
    public var notCreated: [String: SetError]?
    public var notUpdated: [String: SetError]?
    public var notDestroyed: [String: SetError]?
}
