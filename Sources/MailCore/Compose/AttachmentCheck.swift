import Foundation

// MARK: - Missing attachment detection

extension Draft {
    private static let nonAttachmentIdioms: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"\bno\s+strings\s+attached\b"#, options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: #"\bemotionally\s+attached\b"#, options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: #"\b(?:not|never|too|very|really|deeply|personally)\s+attached\s+to\b"#, options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: #"\battached\s+to\s+(?:the|this|that|my|your|our|their|an?)\s+(?:idea|plan|proposal|project|team|outcome|approach|solution|house|garage|home)\b"#, options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: #"\battached\s+(?:garage|bathroom|bath|patio|balcony|porch|deck)\b"#, options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: #"\b(?:forgot|forget|without)\s+(?:to\s+)?attach\b"#, options: [.caseInsensitive]),
    ]

    private static let attachmentMentionPattern = try! NSRegularExpression(
        pattern: #"\b(?:i(?:'ve|\s+have)?\s+attached|please\s+find\s+(?:the\s+\w+\s+)?attached|see\s+(?:the\s+)?attached|see\s+(?:the\s+)?attachments?|attached\s+(?:is|are|here|below|file|files|doc|docs|document|documents|pdf|report|resume|cv|invoice|deck|slides|spreadsheet|photo|photos|image|images|copy|version)|attaching|find\s+attached|is\s+attached|are\s+attached|attachments?|attached|enclosed|enclosing)\b"#,
        options: [.caseInsensitive]
    )

    /// Returns true when the draft appears to reference an attachment in its subject or unquoted body text
    /// while `attachmentCount == 0`. Quoted reply sections, `>` lines, forwarded blocks and `-- ` signatures are ignored.
    public static func mentionsMissingAttachment(subject: String, body: String, attachmentCount: Int) -> Bool {
        guard attachmentCount <= 0 else { return false }
        let ownBody = stripQuotedAndSignature(body)
        var text = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ownBody.isEmpty {
            text = text.isEmpty ? ownBody : "\(text)\n\(ownBody)"
        }
        guard !text.isEmpty else { return false }
        for idiom in nonAttachmentIdioms {
            let range = NSRange(text.startIndex..., in: text)
            text = idiom.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
        }
        let range = NSRange(text.startIndex..., in: text)
        return attachmentMentionPattern.firstMatch(in: text, range: range) != nil
    }

    /// Whether this draft mentions an attachment in its subject or own body text without any attached files.
    public var mentionsMissingAttachment: Bool {
        Self.mentionsMissingAttachment(subject: subject, body: body, attachmentCount: attachments?.count ?? 0)
    }

    private static func stripQuotedAndSignature(_ body: String) -> String {
        let split = ReplyQuote.split(body).text
        var kept: [Substring] = []
        for line in split.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "--" || line.hasPrefix("-- ") || trimmed.hasPrefix("Sent from my ") { break }
            if trimmed.hasPrefix("-----Original Message") || trimmed.hasPrefix("---------- Forwarded message")
                || trimmed.hasPrefix("Begin forwarded message:") { break }
            if trimmed.hasPrefix("On "), trimmed.hasSuffix("wrote:") { break }
            if trimmed.hasPrefix(">") { continue }
            kept.append(line)
        }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Home Screen Quick Actions & Handoff Activity Identifiers

/// iOS Home Screen quick action types declared in `Resources/Info-iOS.plist`.
public enum CourierShortcutType {
    public static let compose = "net.alexmiller.courier.shortcut.compose"
    public static let search = "net.alexmiller.courier.shortcut.search"
    public static let calendar = "net.alexmiller.courier.shortcut.calendar"
}

/// Handoff `NSUserActivity` types declared in `Resources/Info.plist` and `Resources/Info-iOS.plist`.
public enum CourierActivityType {
    public static let viewThread = "net.alexmiller.courier.activity.thread"
    public static let composeDraft = "net.alexmiller.courier.activity.compose"
    public static let viewCalendar = "net.alexmiller.courier.activity.calendar"
}
