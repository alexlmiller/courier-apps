import Foundation
import GRDB

/// Sign-in codes from server triage (`docs/extensions/triage.md`). Detection lives solely on the server;
/// Courier formats and surfaces the server's `code` and `loginLink` key facts.
public enum SignInCode {
    /// True when the server marked the code or link as probable (copy chip only, no alert/beacon/Important).
    public static func isProbable(_ confidence: String?) -> Bool {
        confidence?.lowercased() == "probable"
    }

    /// Resolves a server-provided code key fact (`email.key_code`). Never runs a duplicate client-side regex.
    public static func resolve(fact: String?, dmarc: String? = nil, subject: String = "", text: String = "") -> String? {
        guard let fact, !fact.isEmpty else { return nil }
        return fact
    }

    /// Resolves the server's sign-in code fact from a JMAP triage payload. Set `includeProbable` to false for
    /// alerts, beacons, and Important routing; true for in-message copy chips.
    public static func resolve(triage: TriageDTO?, authResult: AuthResultDTO? = nil, subject: String = "", preview: String = "",
                               includeProbable: Bool = false) -> String? {
        guard let item = triage?.keyCodeFact else { return nil }
        if !includeProbable, isProbable(item.confidence) { return nil }
        let code = normalized(item.value)
        return code.isEmpty ? nil : code
    }

    /// The code key fact of a triage (`normalized`): nil for no triage, empty when it has no code.
    public static func fact(_ triage: TriageDTO?) -> String? {
        triage.map { t in normalized(t.keyFacts?.first { $0.kind == "code" }?.value ?? "") }
    }

    /// A server code as it is shown and copied: no spaces, and no hyphens in an all-digit code (`48-29 13` is
    /// `482913`). Letters stay, with their hyphens: `AB-1234`.
    public static func normalized(_ value: String) -> String {
        let compact = value.filter { !$0.isWhitespace }
        let digits = compact.filter { $0 != "-" }
        return !digits.isEmpty && digits.allSatisfy(\.isNumber) ? digits : compact
    }

    /// A code as people read it: `482 913`.
    public static func spaced(_ code: String) -> String {
        guard code.count == 6 || code.count == 8 else { return code }
        let mid = code.index(code.startIndex, offsetBy: code.count / 2)
        return code[..<mid] + " " + code[mid...]
    }
}

/// The one highlighted row at the top of the inbox (design.md "Beacons"). Built: the sign-in code.
public struct Beacon: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable { case code(String) }
    public var kind: Kind
    public var emailId: String
    public var threadId: String
    public var sender: String
    public var receivedAt: Date
    public var id: String { emailId }

    /// How long a sign-in code beacon shows.
    public static let codeLifetime: TimeInterval = 10 * 60
}

extension Database {
    /// The newest sure sign-in code in the inbox that is still fresh, skipping dismissed ones.
    /// Probable codes never trigger the top Inbox beacon; they show only as a copy chip inside the message.
    public func beacon(now: Date = Date(), dismissed: Set<String> = []) throws -> Beacon? {
        guard let inbox = try mailboxId(role: "inbox") else { return nil }
        // Read from the `received_at` index over the last 10 minutes: the size of the inbox doesn't matter.
        let rows = try Row.fetchAll(cachedStatement(sql: """
            SELECT e.id, e.thread_id, e.received_at, e.from_name, e.from_email, e.key_code, e.key_code_confidence
            FROM email e
            WHERE e.received_at >= ? AND EXISTS (SELECT 1 FROM email_mailbox m WHERE m.email_id = e.id AND m.mailbox_id = ?)
            ORDER BY e.received_at DESC LIMIT 20
            """), arguments: [now.timeIntervalSince1970 - Beacon.codeLifetime, inbox])
        for r in rows where !dismissed.contains(r["id"]) {
            guard !SignInCode.isProbable(r["key_code_confidence"]),
                  let code = SignInCode.resolve(fact: r["key_code"]) else { continue }
            // A name that reads as another address shows the address instead.
            let sender = EmailAddress(name: r["from_name"], email: r["from_email"] ?? "").displayName
            return Beacon(kind: .code(code), emailId: r["id"], threadId: r["thread_id"],
                          sender: sender, receivedAt: Date(timeIntervalSince1970: r["received_at"]))
        }
        return nil
    }
}

extension MessageSummary {
    /// This message's server-detected sign-in code (both sure and probable, for the in-message copy chip).
    public func signInCode(text: String? = nil) -> String? {
        SignInCode.resolve(fact: keyCode)
    }

    public var isProbableCode: Bool { SignInCode.isProbable(keyCodeConfidence) }
    public var isProbableLoginLink: Bool { SignInCode.isProbable(loginLinkConfidence) }
}

/// What a List-Unsubscribe header offers (RFC 2369), in the order the design prefers.
public struct Unsubscribe: Sendable, Hashable {
    public var web: URL?
    public var mail: URL?

    /// Reads the header's `<…>` entries: the first https link and the first mailto with an address that the link
    /// policy allows (`Links.action`). Any other scheme is ignored. A comma inside the brackets is part of the URL,
    /// and whitespace there, such as a folded line's, is not (RFC 2369 section 2).
    public init?(header: String?) {
        guard let header else { return nil }
        var rest = Substring(header)
        while let open = rest.firstIndex(of: "<") {
            let inside = rest[rest.index(after: open)...]
            guard let close = inside.firstIndex(of: ">") else { break }
            rest = inside[inside.index(after: close)...]
            guard let url = URL(string: String(inside[..<close].filter { !$0.isWhitespace })) else { continue }
            switch Links.action(url) {
            case .browser(let u) where u.scheme?.lowercased() == "https": if web == nil { web = u }
            case .compose(let u) where Links.mailto(u)?.to.isEmpty == false: if mail == nil { mail = u }
            default: break
            }
        }
        if web == nil && mail == nil { return nil }
    }

    /// The address and subject of the mailto, for a draft.
    public var mailTarget: (address: String, subject: String)? {
        // Read as any mailto is, cleaned and with RFC 6068 `?to=`: only its first address.
        guard let mail, let f = Links.mailto(mail), let to = f.to.first else { return nil }
        return (to, f.subject.isEmpty ? "unsubscribe" : f.subject)
    }
}
