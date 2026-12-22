import Foundation

/// Capability URIs the client knows. Custom ones gate features (design.md "Architecture", rule 4).
public enum Capability {
    public static let core = "urn:ietf:params:jmap:core"
    public static let mail = "urn:ietf:params:jmap:mail"
    public static let submission = "urn:ietf:params:jmap:submission"
    public static let websocket = "urn:ietf:params:jmap:websocket"
    public static let activity = "https://alexmiller.net/jmap/activity"
    public static let collaboration = "https://alexmiller.net/jmap/collaboration"
    public static let threadNotes = "https://alexmiller.net/jmap/thread-notes"
    /// Submission states, idempotent create and the server's own Sent copy (cf-mail-server
    /// `docs/extensions/outbound.md`).
    public static let outbound = "https://alexmiller.net/jmap/outbound"
    /// Importance, reasons and key facts per Email, and ReplyOwed (`docs/extensions/triage.md`).
    public static let triage = "https://alexmiller.net/jmap/triage"
    /// `authResult` and `duplicateOf` per Email (`docs/extensions/facts.md`).
    public static let facts = "https://alexmiller.net/jmap/facts"
    /// Synced `Setting` objects, and the reserved `server.*` keys that hold the account's configuration
    /// (`docs/extensions/settings.md`).
    public static let settings = "https://alexmiller.net/jmap/settings"
    /// `PushDevice` objects that register an iPhone or Mac for APNs alerts (`docs/extensions/apns.md`).
    public static let apns = "https://alexmiller.net/jmap/apns"
    public static let unsubscribe = "https://alexmiller.net/jmap/unsubscribe"
    /// `track` and `trackingState` on `EmailSubmission`, and `TrackingEvent` objects (`docs/extensions/tracking.md`).
    public static let tracking = "https://alexmiller.net/jmap/tracking"
    /// Event alerts and guest message control (`docs/extensions/calendar.md`). Event alerts are on when the account's
    /// object has `eventAlerts: true`.
    public static let calendar = "https://alexmiller.net/jmap/calendar"
    /// `Snooze` objects: a thread out of the Inbox until a time or a reply, or a reminder (`docs/extensions/snooze.md`).
    public static let snooze = "https://alexmiller.net/jmap/snooze"
    /// `SpamRule` objects (`docs/extensions/spam.md`).
    public static let spam = "https://alexmiller.net/jmap/spam"
    /// `VacationResponse` (RFC 8621 section 8).
    public static let vacationResponse = "urn:ietf:params:jmap:vacationresponse"
}

/// The JMAP Session resource (RFC 8620 section 2).
public struct JMAPSession: Sendable, Codable, Equatable {
    public struct Account: Sendable, Codable, Equatable {
        public var name: String
        public var isPersonal: Bool
        public var isReadOnly: Bool
        public var accountCapabilities: [String: JSONValue]
    }

    public var capabilities: [String: JSONValue]
    public var accounts: [String: Account]
    public var primaryAccounts: [String: String]
    public var username: String
    public var apiUrl: String
    public var downloadUrl: String
    public var uploadUrl: String
    public var state: String

    // Local selection is never accepted from a Session document. Keep primaryAccounts as the server
    // returned it so a primary account's capabilities cannot leak into the selected one.
    private enum CodingKeys: String, CodingKey {
        case capabilities, accounts, primaryAccounts, username, apiUrl, downloadUrl, uploadUrl, state
    }
    private(set) var sharedID: String? = nil
    public var mailAccountId: String? { sharedID ?? primaryAccounts[Capability.mail] }
    public var selectedAccount: Account? { mailAccountId.flatMap { accounts[$0] } }
    public var isShared: Bool { sharedID != nil }

    var sharedMailboxes: [String: Account] {
        accounts.filter { id, account in
            id != primaryAccounts[Capability.mail] && !id.isEmpty && !account.isPersonal &&
                account.accountCapabilities[Capability.mail] != nil
        }
    }

    func selectingShare(_ id: String) throws -> Self {
        guard sharedMailboxes[id] != nil else {
            throw JMAPError.method(type: "accountNotFound", description: "This shared mailbox is no longer available.")
        }
        var copy = self
        copy.sharedID = id
        return copy
    }

    public func has(_ capability: String) -> Bool { capabilities[capability] != nil }

    /// The session has `capability` and the selected mail account supports its methods: the account lists it
    /// (RFC 8620 section 2, `accountCapabilities`), or the session names it that capability's primary account. A
    /// session can advertise a capability that only another account has.
    public func mailAccountHas(_ capability: String) -> Bool {
        guard has(capability), let id = mailAccountId else { return false }
        return accounts[id]?.accountCapabilities[capability] != nil || primaryAccounts[capability] == id
    }

    public var webSocketURL: URL? {
        guard !isShared else { return nil }
        return capabilities[Capability.websocket]?["url"]?.string.flatMap(URL.init(string:))
    }

    /// A limit below 1 is no limit a request can keep: the default stands in.
    var coreLimit: (String) -> Int? { { key in capabilities[Capability.core]?[key]?.int.flatMap { $0 > 0 ? $0 : nil } } }
    public var maxCallsInRequest: Int { coreLimit("maxCallsInRequest") ?? 16 }
    public var maxObjectsInGet: Int { coreLimit("maxObjectsInGet") ?? 500 }
    public var maxObjectsInSet: Int { coreLimit("maxObjectsInSet") ?? 500 }
    /// The largest request body the server takes, in octets (RFC 8620 section 2). 10 MB when unadvertised.
    public var maxSizeRequest: Int { coreLimit("maxSizeRequest") ?? 10_000_000 }
    /// The largest blob upload the server takes, in octets (RFC 8620 section 2). 25 MB when unadvertised.
    public var maxSizeUpload: Int { coreLimit("maxSizeUpload") ?? 25_000_000 }
    /// Longest FUTURERELEASE (`HOLDFOR`) delay the server accepts, in seconds (0 when unsupported).
    public var maxDelayedSend: Int {
        guard !isShared || mailAccountHas(Capability.submission) else { return 0 }
        if let id = mailAccountId, let n = accounts[id]?.accountCapabilities[Capability.submission]?["maxDelayedSend"]?.int {
            return n
        }
        return capabilities[Capability.submission]?["maxDelayedSend"]?.int ?? 0
    }
}

/// Where the bearer token may go. The session URL must be HTTPS, or HTTP on a loopback address for
/// local development. Every URL the session document names (API, WebSocket, download, upload) must be on
/// the session URL's origin, with HTTPS paired with WSS and HTTP with WS, so a session document cannot send
/// the token to another host or downgrade it.
public enum Endpoints {
    public static func checkSession(_ url: URL) throws {
        // A host, and no user info: `https://user@host` would put a name in every request, and no host has no origin.
        guard let host = url.host(), !host.isEmpty, url.user == nil, url.password == nil else {
            throw JMAPError.badResponse("the session URL needs a host and no user name")
        }
        switch url.scheme?.lowercased() {
        case "https": return
        case "http" where isLoopback(url): return
        default: throw JMAPError.badResponse("the session URL must use HTTPS")
        }
    }

    /// `url` checked against the session URL's origin. `websocket`: a ws/wss URL.
    public static func check(_ string: String, session: URL, websocket: Bool = false) throws -> URL {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(),
              let sessionScheme = session.scheme?.lowercased() else { throw JMAPError.badResponse("endpoint URL") }
        let wanted = websocket ? (sessionScheme == "https" ? "wss" : "ws") : sessionScheme
        guard scheme == wanted, url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty, host == session.host?.lowercased(),
              port(url) == port(session) else {
            throw JMAPError.badResponse("endpoint not on the session's origin")
        }
        return url
    }

    static func port(_ url: URL) -> Int? {
        if let p = url.port { return p }
        switch url.scheme?.lowercased() {
        case "https", "wss": return 443
        case "http", "ws": return 80
        default: return nil
        }
    }

    static func isLoopback(_ url: URL) -> Bool {
        guard var host = url.host(percentEncoded: false)?.lowercased() else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host == "::1" { return true }
        // A dotted-decimal 127.0.0.0/8 address only: "127.example.com" is a name anyone can register.
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "127" else { return false }
        return parts.allSatisfy { p in !p.isEmpty && p.count <= 3 && p.allSatisfy(\.isASCII) && p.allSatisfy(\.isNumber) && Int(p)! <= 255 }
    }
}
