import Foundation
import GRDB

/// Why the server alerted (cf-mail-server `docs/extensions/apns.md`, "Alert policy").
public enum AlertKind: String, Sendable {
    case code, link, override, contact, important, snooze, other
    /// An invitation the server's iMIP applied (cf-mail-server `docs/extensions/calendar.md`, "Event alerts").
    case invite
}

/// The notification categories the server names in a push, and the actions the app registers on them.
public enum AlertCategory {
    public static let code = "SIGN_IN_CODE"
    public static let link = "SIGN_IN_LINK"
    public static let mail = "MAIL"
    public static let organize = "ORGANIZE"
    public static let copyOnly = "COPY_ONLY"
    public static let linkOnly = "LINK_ONLY"
    public static func allowed(_ category: String, writable: Bool, submit: Bool) -> String {
        if category == code { return writable ? code : copyOnly }
        if category == link { return writable ? link : linkOnly }
        guard writable else { return "" }
        return submit ? category : organize
    }
}

public enum AlertAction {
    public static let copyCode = "COPY_CODE"
    public static let openLink = "OPEN_LINK"
    public static let done = "DONE"
    public static let markRead = "MARK_READ"
    /// A text field on the alert: what is typed goes as a reply to the message, through the outbox.
    public static let reply = "REPLY"
    public static let star = "STAR"
    public static let delete = "DELETE"
    public static let snooze = "SNOOZE"
}

/// The ids an alert push carries (apns, "Payload"), plus what the app's notification extension adds after it fetches
/// the message: the code or link, and the local account it found the message in. The push itself carries no content.
public struct AlertPayload: Sendable, Equatable {
    /// The account's id at its server. Two servers can use the same one.
    public var accountId: String
    public var emailId: String
    public var threadId: String
    public var kind: AlertKind
    public var code: String?
    public var link: URL?
    /// The alert already shows the message: the notification extension, or the app, filled it in.
    public var enriched: Bool
    /// The local account (`AccountRecord.id`) the message was fetched from, once the extension or the app found it.
    /// Nil in the push as the server sends it.
    public var localAccountId: String?
    /// The id of the `PushDevice` the server sent this to, where the server names it: the registration, so the
    /// account, the alert is for, even when two servers use the same account and message ids.
    public var deviceId: String?
    /// Settings' Send a Test Alert: no real message stands behind it, so its buttons change no mail.
    public var isTest: Bool
    /// The sender, as the server names them (apns "Payload"): the alert's avatar is drawn from these.
    public var from: String?
    public var fromName: String?
    /// An invitation's event, where the server found it: its time, and up to two events of the owner's it overlaps.
    public var inviteStart: Date?
    public var inviteEnd: Date?
    public var conflicts: [(title: String, start: Date)] = []

    public static func == (a: Self, b: Self) -> Bool {
        a.userInfo == b.userInfo && a.inviteStart == b.inviteStart && a.inviteEnd == b.inviteEnd
            && a.conflicts.map(\.title) == b.conflicts.map(\.title) && a.conflicts.map(\.start) == b.conflicts.map(\.start)
    }

    public init(accountId: String, emailId: String, threadId: String, kind: AlertKind, code: String? = nil, link: URL? = nil,
                enriched: Bool = false, localAccountId: String? = nil, deviceId: String? = nil, isTest: Bool = false) {
        self.accountId = accountId
        self.emailId = emailId
        self.threadId = threadId
        self.kind = kind
        self.code = code
        self.link = link
        self.enriched = enriched
        self.localAccountId = localAccountId
        self.deviceId = deviceId
        self.isTest = isTest
    }

    public init?(userInfo: [AnyHashable: Any]) {
        guard let account = userInfo["accountId"] as? String, let email = userInfo["emailId"] as? String,
              let thread = userInfo["threadId"] as? String else { return nil }
        self.init(accountId: account, emailId: email, threadId: thread,
                  kind: (userInfo["kind"] as? String).flatMap(AlertKind.init(rawValue:)) ?? .other,
                  code: userInfo["code"] as? String,
                  link: (userInfo["link"] as? String).flatMap(SignInLink.clean),
                  enriched: userInfo["enriched"] as? String == "1",
                  localAccountId: (userInfo["localAccountId"] as? String).flatMap { AccountRegistry.isValidId($0) ? $0 : nil },
                  deviceId: userInfo["deviceId"] as? String,
                  isTest: userInfo["test"] as? String == "1")
        from = userInfo["from"] as? String
        fromName = userInfo["fromName"] as? String
        inviteStart = (userInfo["start"] as? String).flatMap(EventAlertPayload.instant)
        inviteEnd = (userInfo["end"] as? String).flatMap(EventAlertPayload.instant)
        if let rawConflicts = userInfo["conflicts"] as? [Any] {
            conflicts = rawConflicts.compactMap { c in
                guard let d = c as? [String: Any], let t = d["title"] as? String,
                      let at = (d["start"] as? String).flatMap(EventAlertPayload.instant) else { return nil }
                return (t, at)
            }
        } else if let json = userInfo["conflictsJson"] as? String,
                  let data = json.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([SerializedConflict].self, from: data) {
            conflicts = decoded.compactMap { c in
                guard let at = EventAlertPayload.instant(c.start) else { return nil }
                return (c.title, at)
            }
        }
    }

    private struct SerializedConflict: Codable {
        var title: String
        var start: String
    }

    public var userInfo: [String: String] {
        var out = ["accountId": accountId, "emailId": emailId, "threadId": threadId, "kind": kind.rawValue]
        out["code"] = code
        out["link"] = link?.absoluteString
        if enriched { out["enriched"] = "1" }
        out["localAccountId"] = localAccountId
        out["deviceId"] = deviceId
        if isTest { out["test"] = "1" }
        out["from"] = from
        out["fromName"] = fromName
        out["start"] = inviteStart.map(EventAlertPayload.format)
        out["end"] = inviteEnd.map(EventAlertPayload.format)
        if !conflicts.isEmpty {
            let items = conflicts.map { SerializedConflict(title: $0.title, start: EventAlertPayload.format($0.start)) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            if let data = try? encoder.encode(items) {
                out["conflictsJson"] = String(decoding: data, as: UTF8.self)
            }
        }
        return out
    }

    /// The alert's group on this device (design.md "Push"): sign-in codes and links together, invitations with the
    /// calendar's alerts, other mail by thread. Per local account, as `threadGroup`.
    public func group(local: String) -> String {
        switch kind {
        case .code, .link: "\(local)/codes"
        case .invite: "\(local)/calendar"
        default: Self.threadGroup(local: local, threadId: threadId)
        }
    }

    /// Mail from a person or that matters makes a sound; other mail arrives silently, as the server sends it.
    public var quiet: Bool { kind == .other }

    /// The notification's id and thread group on this device, per local account, so two accounts whose servers use
    /// the same ids never replace or group each other's alerts.
    public static func notificationId(local: String, emailId: String) -> String { "\(local)/\(emailId)" }
    public static func threadGroup(local: String, threadId: String) -> String { "\(local)/\(threadId)" }

    public var category: String {
        switch kind {
        case .code: AlertCategory.code
        case .link: AlertCategory.link
        case .invite: AlertCategory.invitation
        default: AlertCategory.mail
        }
    }
}

/// The message an alert is about, fetched over JMAP when the alert arrives.
public struct AlertMessage: Sendable, Equatable {
    public var from: EmailAddress?
    public var subject: String
    public var preview: String
    public var keyFacts: [KeyFactDTO]
    /// The server triaged the message: its key facts are all the codes there are.
    public var triaged: Bool
    /// The server's DMARC result for the message, where it advertises its facts.
    public var dmarc: String?

    public init(from: EmailAddress?, subject: String, preview: String, keyFacts: [KeyFactDTO] = [], triaged: Bool? = nil,
                dmarc: String? = nil) {
        self.from = from
        self.subject = subject
        self.preview = preview
        self.keyFacts = keyFacts
        self.triaged = triaged ?? !keyFacts.isEmpty
        self.dmarc = dmarc
    }

    /// The sure sign-in code from the server's key facts (alerts are only sent for sure codes).
    public var code: String? {
        keyFacts.first { $0.kind == "code" && !SignInCode.isProbable($0.confidence) }
            .map { SignInCode.normalized($0.value) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The sure sign-in link from the server's `loginLink` key fact.
    public var link: URL? {
        keyFacts.first { $0.kind == "loginLink" && !SignInCode.isProbable($0.confidence) }
            .flatMap { SignInLink.clean($0.value) }
    }

    /// The `linkKind` of the sure `loginLink` key fact (`"reset"`, `"verify"`, etc.), if any.
    public var linkKind: String? {
        keyFacts.first { $0.kind == "loginLink" && !SignInCode.isProbable($0.confidence) && SignInLink.clean($0.value) != nil }?.linkKind
    }
}

/// What an alert shows once the message is known.
public struct AlertText: Sendable, Equatable {
    public var title: String
    public var subtitle: String
    public var body: String
    public var code: String?
    public var link: URL?

    /// `account` names the account when the device has more than one.
    public init(kind: AlertKind, message: AlertMessage, account: String? = nil) {
        let sender = message.from?.displayName ?? ""
        let subject = message.subject.isEmpty ? "(no subject)" : message.subject
        let preview = message.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        let subjectAndPreview = preview.isEmpty || preview.lowercased() == subject.lowercased()
            ? subject
            : "\(subject)\n\(preview.prefix(220))"
        func withAccount(_ line: String) -> String {
            guard let account else { return line }
            return line.isEmpty ? account : "\(account) · \(line)"
        }
        // The server's wording (cf-mail-server apns.md "Payload"), for an alert the app fills in itself.
        switch kind {
        case .code:
            code = message.code
            if let code {
                title = SignInCode.spaced(code)
                subtitle = withAccount(sender.isEmpty ? "Sign-in code" : "\(sender) · sign-in code")
                body = subject
            } else {
                title = sender.isEmpty ? "Sign-in code" : sender
                subtitle = withAccount("Sign-in code")
                body = subjectAndPreview
            }
        case .link:
            link = message.link
            let host = link?.host()
            let service = sender.isEmpty ? (host ?? "your account") : sender
            title = switch message.linkKind {
            case "reset": "Reset your \(service) password"
            case "verify": "Verify your \(service) email"
            default: "Sign in to \(service)"
            }
            subtitle = withAccount(host ?? "")
            body = subject
        case .invite:
            title = sender.isEmpty ? "Invitation" : sender
            subtitle = account.map { "\($0) · Invitation" } ?? "Invitation"
            body = subjectAndPreview
        default:
            title = sender.isEmpty ? "New mail" : sender
            if preview.isEmpty || preview.lowercased() == subject.lowercased() {
                subtitle = account ?? ""
                body = subject
            } else {
                subtitle = account.map { "\($0) · \(subject)" } ?? subject
                body = String(preview.prefix(220))
            }
        }
    }
}

/// A sign-in link the app may open when the user asks: https, a host, no user info, bounded length (the server's
/// `cleanLink`). Anything else is dropped.
public enum SignInLink {
    public static func clean(_ text: String) -> URL? {
        guard text.count <= 1024, let url = URL(string: text.trimmingCharacters(in: .whitespaces)),
              url.scheme?.lowercased() == "https", let host = url.host(), !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        return url
    }
}

extension JMAPClient {
    /// The message an alert is about: sender, subject, preview and, where the server triages, its key facts.
    public func alertMessage(emailId: String) async throws -> AlertMessage {
        let session = try await sessionIfNeeded()
        var properties: [String] = ["from", "subject", "preview"]
        if session.mailAccountHas(Capability.triage) { properties.append("triage") }
        if session.mailAccountHas(Capability.facts) { properties.append("authResult") }
        var b = RequestBuilder()
        let get = b.add("Email/get", ["accountId": .string(try await accountId()), "ids": [.string(emailId)],
                                      "properties": .strings(properties)])
        let list = try await call(b).result(get)["list"]?.array ?? []
        guard let email = try list.first?.decode(EmailDTO.self) else { throw JMAPError.badResponse("the message is gone") }
        return AlertMessage(from: email.from?.first, subject: email.subject ?? "", preview: email.preview ?? "",
                            keyFacts: email.triage?.keyFacts ?? [], triaged: email.triage != nil,
                            dmarc: email.authResult?.dmarc)
    }
}

extension AccountContext {
    /// The account's id at its server, which an alert push names: the one stored with the account, so an alert
    /// handled offline or at a cold launch finds its account without the network; else the live session's.
    public func serverAccountId() async throws -> String {
        if let stored = try? storedServerAccountId() { return stored }
        return try await client.accountId()
    }

    /// The message an alert is about, fetched live: an alert can arrive before the sync that brings it.
    public func alertMessage(emailId: String) async throws -> AlertMessage { try await client.alertMessage(emailId: emailId) }

    /// Whether this account's local mail has the alert's message in its thread: how an alert whose server account id
    /// two accounts share finds the one it is for.
    /// Whether this device has the draft, or finished it (sent or discarded) in the last 30 days.
    public nonisolated func knowsDraft(_ id: String) -> Bool {
        ((try? work.draft(id)) ?? nil) != nil || ((try? work.isFinished(id)) ?? false)
    }

    /// The alert's message and the thread's mail that came before it (strictly: one stamped the same moment might
    /// have come after): what an alert's Done, Delete and Mark Read act
    /// on, so mail that arrived after the alert stays. Empty when the message isn't here yet.
    public nonisolated func alertScope(emailId: String, threadId: String) -> Set<String> {
        (try? mail.read { db -> Set<String> in
            Set(try String.fetchAll(db, sql: """
                SELECT e.id FROM email e, email a WHERE a.id = ? AND a.thread_id = ? AND e.thread_id = a.thread_id
                  AND e.draft = 0 AND (e.received_at < a.received_at OR e.id = a.id)
                """, arguments: [emailId, threadId]))
        }) ?? []
    }

    public nonisolated func hasAlertMessage(emailId: String, threadId: String) -> Bool {
        (try? mail.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM email WHERE id = ? AND thread_id = ?)", arguments: [emailId, threadId])
        }) ?? false
    }

    /// Of these messages, the ones this account's local mail says no longer call for an alert: read, or out of the
    /// Inbox. A message the store doesn't have yet (the alert came before the sync) keeps its alert.
    public nonisolated func handledAlertMessages(_ emailIds: [String]) -> Set<String> {
        guard !emailIds.isEmpty else { return [] }
        return (try? mail.read { db -> Set<String> in
            guard let inbox = try String.fetchOne(db, sql: "SELECT id FROM mailbox WHERE role = 'inbox'") else { return [] }
            var out: Set<String> = []
            for start in stride(from: 0, to: emailIds.count, by: 500) {
                let chunk = Array(emailIds[start..<min(start + 500, emailIds.count)])
                let marks = chunk.map { _ in "?" }.joined(separator: ",")
                out.formUnion(try String.fetchAll(db, sql: """
                    SELECT e.id FROM email e
                    WHERE e.id IN (\(marks)) AND (e.seen = 1 OR NOT EXISTS
                        (SELECT 1 FROM email_mailbox m WHERE m.email_id = e.id AND m.mailbox_id = ?))
                    """, arguments: StatementArguments(chunk + [inbox])))
            }
            return out
        }) ?? []
    }

    /// The Inbox's unread count as the server last gave it: what an alert push sets as the badge.
    public nonisolated func inboxUnread() -> Int {
        ((try? mail.read { try Int.fetchOne($0, sql: "SELECT unread FROM mailbox WHERE role = 'inbox'") }) ?? nil) ?? 0
    }
}

/// What the notification extension needs to find an alert's account without opening any database: each account's
/// id at its server, its session URL, its local id (which names its Keychain item) and its name. The app writes it to
/// the shared app group container; it holds no secret.
public struct PushDirectory: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var serverAccountId: String
        public var sessionURL: URL
        public var id: String
        public var name: String
        public var loginId: String?
        public var primaryAccountId: String?
        public var username: String?
        public var credentialId: String { loginId ?? id }
        public var writable: Bool?
        public var submit: Bool?
        public func category(for payload: AlertPayload, access: MailboxAccess? = nil) -> String {
            AlertCategory.allowed(payload.category, writable: (writable ?? (loginId == nil)) && (access?.writable ?? true),
                                  submit: (submit ?? (loginId == nil)) && (access?.canSend ?? true))
        }
        /// This device's `PushDevice` id at the account's server, which a push may name.
        public var deviceId: String?
        /// False for an account with alerts off: it stays listed, so a late push of its own is never taken for
        /// another account's, but is never filled in.
        public var alerts: Bool
        /// Set for a removed account: kept, with alerts off, until then, since its server may still push while its
        /// registration is being destroyed, or longer if that failed.
        public var retiredUntil: Date?

        public init(serverAccountId: String, sessionURL: URL, id: String, name: String,
                    loginId: String? = nil, primaryAccountId: String? = nil, username: String? = nil,
                    deviceId: String? = nil, alerts: Bool = true, writable: Bool? = nil, submit: Bool? = nil,
                    retiredUntil: Date? = nil) {
            self.serverAccountId = serverAccountId
            self.sessionURL = sessionURL
            self.id = id
            self.name = name
            self.loginId = loginId
            self.primaryAccountId = primaryAccountId
            self.username = username
            self.deviceId = deviceId
            self.alerts = alerts
            self.writable = writable
            self.submit = submit
            self.retiredUntil = retiredUntil
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            serverAccountId = try c.decode(String.self, forKey: .serverAccountId)
            sessionURL = try c.decode(URL.self, forKey: .sessionURL)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            loginId = try c.decodeIfPresent(String.self, forKey: .loginId)
            primaryAccountId = try c.decodeIfPresent(String.self, forKey: .primaryAccountId)
            username = try c.decodeIfPresent(String.self, forKey: .username)
            deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
            writable = try c.decodeIfPresent(Bool.self, forKey: .writable)
            submit = try c.decodeIfPresent(Bool.self, forKey: .submit)
            alerts = try c.decodeIfPresent(Bool.self, forKey: .alerts) ?? true
            retiredUntil = try c.decodeIfPresent(Date.self, forKey: .retiredUntil)
        }

        /// A client for this account, bound to the server account it registered for: a session that now names
        /// another one fails, so another account's message never fills in this one's alert.
        public func client(token: String, transport: any HTTPTransport) -> JMAPClient {
            client(credential: Credential(accessToken: token), transport: transport)
        }

        /// A client for this account carrying both its bearer token and any stored Cloudflare Access Service Token.
        public func client(credential: Credential, transport: any HTTPTransport) -> JMAPClient {
            let client = JMAPClient(sessionURL: sessionURL, credentials: Credentials(credential, transport: transport),
                                    transport: transport, username: username)
            if loginId != nil {
                // An incomplete shared entry must fail closed, including if the login has changed.
                client.pin(accountId: primaryAccountId ?? "")
                return JMAPClient(login: client, sharedAccountId: serverAccountId, transport: transport)
            }
            client.pin(accountId: serverAccountId)
            return client
        }
    }

    public var accounts: [Entry]
    /// The list was there but couldn't be read: no push can be placed in an account until the app writes it again.
    public var unreadable = false

    private enum CodingKeys: String, CodingKey { case accounts }

    /// The accounts a push may be for, alerts on or off: the one whose registration it names, else every account
    /// whose server uses its account id. More than one means it can't be told which, and the alert stays generic.
    public func entries(for payload: AlertPayload, now: Date = Date()) -> [Entry] {
        // Any account could be the one: treated like several.
        if unreadable {
            let unknown = Entry(serverAccountId: payload.accountId, sessionURL: URL(fileURLWithPath: "/"), id: "", name: "", alerts: false)
            return [unknown, unknown]
        }
        // A retired entry whose time is up no longer counts, even before the app next writes the list.
        let same = accounts.filter { $0.serverAccountId == payload.accountId && ($0.retiredUntil.map { $0 > now } ?? true) }
        // A push naming a registration is for that one only: another account is never picked by its account id (a
        // removed account's late push). With no match the alert stays generic.
        if let device = payload.deviceId { return same.filter { $0.deviceId == device } }
        return same
    }

    public init(accounts: [Entry] = []) { self.accounts = accounts }

    public static let appGroup = CourierBuild.appGroup

    /// Nil in a build without the app group entitlement.
    public static var url: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?.appending(path: "push-accounts.json")
    }

    public static func load(from url: URL? = url) -> PushDirectory {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return PushDirectory() }
        guard let data = try? Data(contentsOf: url), let list = try? JSONDecoder().decode(PushDirectory.self, from: data) else {
            var none = PushDirectory()
            none.unreadable = true
            return none
        }
        return list
    }

    public func save(to url: URL? = Self.url) throws {
        guard let url else { return }
        try JSONEncoder().encode(self).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// The account's stored credential as the app saved it (bearer + optional Cloudflare Access Service Token),
    /// if it can be used as it is without refreshing. Refresh fields are stripped so the notification extension
    /// never rotates the app's refresh token.
    public static func credential(for id: String, service: String = CourierBuild.baseID, now: Date = Date()) -> Credential? {
        guard AccountRegistry.isValidId(id), let stored = Keychain.get(service: service, account: id) else { return nil }
        let c = Credential.decode(stored)
        if c.isOAuth, let exp = c.expiresAt, exp.timeIntervalSince(now) < 30 { return nil }
        guard !c.accessToken.isEmpty else { return nil }
        return Credential(accessToken: c.accessToken, accessClientId: c.accessClientId, accessClientSecret: c.accessClientSecret)
    }

    /// The account's access token as the app stored it, if it can be used as it is: the extension never refreshes a
    /// grant, since a refresh replaces the refresh token the app holds.
    public static func accessToken(for id: String, service: String = CourierBuild.baseID, now: Date = Date()) -> String? {
        credential(for: id, service: service, now: now)?.accessToken
    }
}


/// What a mail alert's long-press card shows (design.md "Push"): the sender, the subject, the key facts, the first
/// lines of the plain text and the attachments' names. No HTML is rendered and nothing remote is loaded.
public struct AlertCard: Sendable, Equatable {
    public var from: EmailAddress?
    public var subject: String
    public var text: String
    public var attachments: [String]
    public var keyFacts: [KeyFactDTO]

    public init(from: EmailAddress?, subject: String, text: String, attachments: [String] = [], keyFacts: [KeyFactDTO] = []) {
        self.from = from
        self.subject = subject
        self.text = text
        self.attachments = attachments
        self.keyFacts = keyFacts
    }

    /// The first `lines` non-empty-run lines of a body, an HTML one reduced to its text.
    public static func excerpt(_ body: String, html: Bool, lines: Int = 15) -> String {
        var text = body
        // Linear time, and a style block cut off by the 4 KB limit is dropped to the end, not shown.
        if html { text = PlainText.fromHTML(text) }
        var out: [String] = []
        var blank = false
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            // A quoted reply below is the older mail, not this one.
            if line.hasPrefix(">") || (line.hasPrefix("On ") && line.hasSuffix("wrote:")) { break }
            if line.isEmpty {
                if !out.isEmpty { blank = true }
                continue
            }
            if blank { out.append(""); blank = false }
            out.append(line)
            if out.count >= lines { break }
        }
        return out.joined(separator: "\n")
    }
}

extension JMAPClient {
    /// The message a mail alert's card shows: its first text part (at most 4 KB of it) and its attachments' names.
    public func alertCard(emailId: String) async throws -> AlertCard {
        let session = try await sessionIfNeeded()
        var properties: [String] = ["from", "subject", "textBody", "attachments", "bodyValues"]
        if session.mailAccountHas(Capability.triage) { properties.append("triage") }
        var b = RequestBuilder()
        let get = b.add("Email/get", ["accountId": .string(try await accountId()), "ids": [.string(emailId)],
                                      "properties": .strings(properties), "fetchTextBodyValues": true,
                                      "bodyProperties": .strings(["partId", "type", "name", "disposition"]),
                                      "maxBodyValueBytes": 4096])
        let list = try await call(b).result(get)["list"]?.array ?? []
        guard let first = list.first else { throw JMAPError.badResponse("the message is gone") }
        let email = try first.decode(EmailDTO.self)
        let body = try first.decode(EmailBodyDTO.self)
        let part = body.textBody?.first { $0.type?.hasPrefix("text/") == true }
        let value = part?.partId.flatMap { body.bodyValues?[$0]?.value } ?? ""
        return AlertCard(from: email.from?.first, subject: email.subject ?? "",
                         text: AlertCard.excerpt(value, html: part?.type == "text/html"),
                         attachments: (body.attachments ?? []).compactMap { $0.disposition == "inline" ? nil : $0.name },
                         keyFacts: email.triage?.keyFacts ?? [])
    }
}
