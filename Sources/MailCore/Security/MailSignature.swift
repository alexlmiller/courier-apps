import Foundation

/// Byte ranges in the displayed part, before any quoted history. Only the reader uses these.
/// Keep ordinary sign-offs, ambiguous endings and anything followed by more of the reply.
public enum MailSignature {
    private static let ids: Set<String> = [
        "applemailsignature", "signature", "ms-outlook-mobile-signature", "mail-signature",
        "protonmail_signature_block", "yahoo_signature"
    ]
    private static let classes: Set<String> = [
        "gmail_signature", "moz-signature", "protonmail_signature_block", "protonmail_signature_block-user",
        "protonmail_signature_block-proton", "yahoo_signature", "yahoo-style-wrap-signature", "spark_signature"
    ]

    static func isWrapper(_ name: String, _ a: [String: String]) -> Bool {
        guard ["div", "span", "p", "pre", "table", "section"].contains(name) else { return false }
        if a["data-smartmail"]?.lowercased() == "gmail_signature" { return true }
        // Outlook prefixes existing IDs and class names with "x_" when quoting.
        func normalized(_ token: String) -> String { token.hasPrefix("x_") ? String(token.dropFirst(2)) : token }
        let id = normalized(a["id"]?.lowercased() ?? "")
        if ids.contains(id) || id.hasPrefix("yahoo_signature_") { return true }
        return a["class"]?.lowercased().split(whereSeparator: \.isWhitespace).contains { classes.contains(normalized(String($0))) } == true
    }

    private static let mobile: Set<String> = [
        "sent from my iphone", "sent from my ipad", "sent from my ipod", "sent from my android",
        "sent from my android phone", "sent from my mobile device", "sent from my galaxy",
        "sent from outlook for ios", "sent from outlook for android", "sent from yahoo mail for iphone",
        "sent from yahoo mail for android", "sent from mail for windows", "sent from mail for windows 10",
        "get outlook for ios", "get outlook for android", "get outlook for mac",
        "envoyé de mon iphone", "envoyé de mon ipad", "von meinem iphone gesendet",
        "enviado desde mi iphone", "inviato da iphone"
    ]

    private static func isMobile(_ line: String) -> Bool {
        guard line.utf8.count <= 160 else { return false }
        let text = line.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if mobile.contains(text) { return true }
        // Outlook's text alternative includes the destination of the app link.
        guard let i = text.firstIndex(of: "<"), text.hasSuffix(">"), text[i...].hasPrefix("<https://aka.ms/"),
              !text[i...].contains(where: \.isWhitespace) else { return false }
        return mobile.contains(text[..<i].trimmingCharacters(in: .whitespaces))
    }

    /// A bare divider is ambiguous. Require a name (including initials) and only short
    /// contact or title lines below it. An ordinary sentence or a postscript ends the guess.
    private static func nameLine(_ line: String) -> Bool {
        let words = line.split(whereSeparator: \.isWhitespace)
        return (1...5).contains(words.count) && words.allSatisfy { word in
            guard let c = word.first, c.isLetter, !c.isLowercase else { return false }
            if word.count == 2 && word.last == "." { return true }
            return word.allSatisfy { $0.isLetter || "-'’".contains($0) }
        }
    }

    private static func contactLine(_ line: String) -> Bool {
        if nameLine(line) || isMobile(line) { return true }
        let lower = line.lowercased()
        if !line.contains(where: \.isWhitespace) {
            if lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("www.") { return true }
            if line.contains("@") && line.contains(".") { return true }
        }
        let number = lower.split(separator: ":", maxSplits: 1)
        guard let value = number.last, number.count == 1 ||
            ["t", "m", "tel", "phone", "mobile", "cell", "office"].contains(number[0]) else { return false }
        return value.filter(\.isNumber).count >= 7 && value.allSatisfy { $0.isNumber || " .()+-".contains($0) }
    }

    public static func plainRange(in text: String) -> Range<Int>? {
        guard text.utf8.count <= MailDocument.maxHTML else { return nil }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var last: Int?, first: Int?
        for (i, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if QuotedHistory.isForward(line) { return nil }
            first = first ?? i
            last = i
        }
        guard let first, let last, last > first else { return nil }
        var start = isMobile(String(lines[last])) ? last : nil
        // RFC 3676's "-- " often loses the trailing space in transit. Require a short
        // contact block, so a horizontal divider before another paragraph stays visible.
        for i in (max(first + 1, last - 8)..<last).reversed() {
            guard lines[i].trimmingCharacters(in: .whitespaces) == "--" else { continue }
            let tail = lines[(i + 1)...last].map { $0.trimmingCharacters(in: .whitespaces) }
            guard let name = tail.first, tail.allSatisfy({ $0.utf8.count <= 160 }),
                  nameLine(name) || isMobile(name), tail.dropFirst().allSatisfy(contactLine) else { break }
            start = i
            break
        }
        guard var start else { return nil }
        while start > first + 1 && lines[start - 1].allSatisfy(\.isWhitespace) { start -= 1 }
        return text.utf8.distance(from: text.startIndex, to: lines[start - 1].endIndex)..<text.utf8.count
    }

    /// Match complete client wrappers or an isolated mobile footer. Untagged text after a
    /// wrapper cancels the fold. Never infer a signature inside a quote, code or a forward.
    public static func htmlRange(in html: String) -> Range<Int>? {
        guard html.utf8.count <= MailDocument.maxHTML else { return nil }
        var wrapper: (name: String, depth: Int, start: Int, content: Bool)?
        var own = false, newLine = true
        var candidate: Range<Int>?
        let complete = HTMLTokens.scan(html, limit: MailDocument.maxHTML) { token, range in
            let visible: Bool
            switch token {
            case .text(let t): visible = t.contains { !$0.isWhitespace && $0 != "\u{200B}" && $0 != "\u{FEFF}" }
            case .start(let n, _): visible = n == "img" || n == "hr" || n == "svg"
            case .end: visible = false
            }
            if var w = wrapper {
                if case .start(let name, _) = token {
                    if name == "blockquote" { return false }
                    if name == w.name { w.depth += 1 }
                }
                if case .end(w.name) = token { w.depth -= 1 }
                w.content = w.content || visible
                if w.depth == 0 {
                    if w.content { candidate = w.start..<range.upperBound }
                    wrapper = nil
                } else {
                    wrapper = w
                }
                return true
            }
            switch token {
            case .start(let name, let a):
                if name == "blockquote" || QuotedHistory.quoteKind(name, a) != nil { return false }
                if isWrapper(name, a) {
                    guard own else { return false }
                    wrapper = (name, 1, candidate?.lowerBound ?? range.lowerBound, false)
                    return true
                }
                if name == "pre" || name == "code" { return false }
                if ["br", "div", "p", "li", "tr"].contains(name) { newLine = true }
            case .text(let text) where visible:
                if QuotedHistory.isForward(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return false }
                if own, newLine, isMobile(text) {
                    candidate = range
                    newLine = false
                    return true
                }
            case .end(let name):
                if ["div", "p", "li", "tr"].contains(name) { newLine = true }
            default: break
            }
            if visible { candidate = nil; own = true; newLine = false }
            return true
        }
        return complete && wrapper == nil ? candidate : nil
    }
}
