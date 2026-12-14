import Foundation

/// The quoted history under a reply, found so a conversation shows each message's own words only (design.md
/// "Reading"). A forward is never history: its copy is new to the conversation, so a message whose first quote is a
/// forward is shown whole. Nothing is folded when no text of the message's own comes before the quote, and an
/// inline reply (answers between quoted lines) keeps its quotes. cf-mail-server applies the same rules to what
/// `get_thread` gives agents (its `src/util/quote.ts`).
public enum QuotedHistory {
    // MARK: Plain text

    /// `text` split where its quoted history starts: `own + quote == text`. Nil when nothing is folded.
    public static func split(_ text: String) -> (own: String, quote: String)? {
        let lines = text.components(separatedBy: "\n")
        guard let start = start(lines) else { return nil }
        var cut = start
        // Outlook's rule of underscores above its header goes with the quote.
        while cut > 0, isBlank(lines[cut - 1]) || isRule(lines[cut - 1]) { cut -= 1 }
        let own = lines[..<cut]
        guard own.contains(where: { !isBlank($0) }) else { return nil }
        // Joined back with the "\n" between them, so the two halves add up to `text`.
        return (own.joined(separator: "\n"), "\n" + lines[cut...].joined(separator: "\n"))
    }

    /// The first line of the quoted history, or nil.
    static func start(_ lines: [String]) -> Int? {
        for (i, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if isForward(line) { return nil }
            if isSeparator(line) { return i }
            if let end = attributionEnd(lines, i) {
                let rest = lines[(end + 1)...]
                // Answers written between the quoted lines: the quotes are context, kept. Only a quoted run that
                // reaches the end is history.
                if rest.contains(where: quoted), rest.contains(where: { !isBlank($0) && !quoted($0) }) { return trailingQuote(lines) }
                return i
            }
            if line.hasPrefix("From:"), outlookHeader(lines, i) { return isForwardSubject(lines, i) ? nil : i }
        }
        return trailingQuote(lines)
    }

    /// A run of quoted lines (blank lines between them allowed) that ends the message.
    private static func trailingQuote(_ lines: [String]) -> Int? {
        var i = lines.count
        while i > 0, isBlank(lines[i - 1]) { i -= 1 }
        var first: Int?
        while i > 0, quoted(lines[i - 1]) || isBlank(lines[i - 1]) {
            i -= 1
            if quoted(lines[i]) { first = i }
        }
        return first
    }

    private static func isBlank(_ s: String) -> Bool { s.allSatisfy { $0.isWhitespace } }
    private static func isRule(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count >= 10 && t.allSatisfy { $0 == "_" }
    }
    private static func quoted(_ s: String) -> Bool { s.drop { $0 == " " }.hasPrefix(">") }

    /// "---------- Forwarded message ---------" (Gmail), "Begin forwarded message:" (Apple Mail),
    /// "-------- Forwarded Message --------" (Thunderbird).
    static func isForward(_ line: String) -> Bool {
        let l = line.lowercased()
        return (l.hasPrefix("---") && l.contains("forwarded message")) || l.hasPrefix("begin forwarded message")
    }

    /// "-----Original Message-----" (Outlook).
    private static func isSeparator(_ line: String) -> Bool {
        let l = line.lowercased()
        return l.hasPrefix("---") && l.contains("original message")
    }

    /// "On … wrote:" and its common translations ("Am … schrieb …:"), on one line or wrapped onto a second, with
    /// quoted lines under it. The last line of it.
    private static func attributionEnd(_ lines: [String], _ i: Int) -> Int? {
        let first = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
        guard ["On ", "Am ", "Le ", "El ", "Il ", "Op "].contains(where: first.hasPrefix), first.count < 300 else { return nil }
        func says(_ s: String) -> Bool {
            s.hasSuffix(":") && ["wrote", "schrieb", "a écrit", "escribió", "ha scritto", "schreef"].contains(where: s.contains)
        }
        var end: Int?
        if says(first) { end = i }
        else if i + 1 < lines.count {
            let next = lines[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            if next.count < 150, !quoted(next), says(first + " " + next) { end = i + 1 }
        }
        guard let end, lines[(end + 1)...].contains(where: quoted) else { return nil }
        return end
    }

    /// Outlook's reply header: "From:" then "Sent:" or "Date:" and "Subject:" within the next five lines.
    private static func outlookHeader(_ lines: [String], _ i: Int) -> Bool {
        let next = lines[(i + 1)..<min(lines.count, i + 6)].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return next.contains { $0.hasPrefix("Sent:") || $0.hasPrefix("Date:") } && next.contains { $0.hasPrefix("Subject:") }
    }

    private static func isForwardSubject(_ lines: [String], _ i: Int) -> Bool {
        lines[(i + 1)..<min(lines.count, i + 6)].contains { line in
            let l = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return l.hasPrefix("subject: fw:") || l.hasPrefix("subject: fwd:")
        }
    }

    // MARK: HTML

    /// Bytes read looking for a quote: past this a message is shown whole.
    static let htmlLimit = MailDocument.maxHTML

    /// The UTF-8 offset in `html` where its quoted history starts, or nil: the start tag of the first quote element
    /// after which none of the message's own text or images come. A quote with answers after it is context, kept.
    public static func htmlCut(_ html: String) -> Int? {
        var cut: Int?, open: (name: String, depth: Int)?
        var lastRule: Int?, sinceRule = true
        HTMLTokens.scan(html, limit: htmlLimit) { token, range in
            if var o = open {   // inside a quote: only its end matters
                switch token {
                case .start(let n, _) where n == o.name && !HTMLTokens.void.contains(n): o.depth += 1
                case .end(let n) where n == o.name: o.depth -= 1
                default: break
                }
                open = o.depth > 0 ? o : nil
                return true
            }
            switch token {
            case .text(let t):
                if !blank(t) { cut = nil; sinceRule = true }
            case .start(let name, let a):
                if name == "img" { cut = nil; sinceRule = true; return true }
                if name == "hr" { lastRule = range.lowerBound; sinceRule = false; return true }
                guard let kind = quoteKind(name, a) else { return true }
                // Outlook draws a rule above its reply header: it goes with the quote.
                if cut == nil { cut = (sinceRule ? nil : lastRule) ?? range.lowerBound }
                // A reply header with the quoted message after it, not inside it: the rest is history.
                if kind == .rest { return false }
                if !HTMLTokens.void.contains(name) { open = (name, 1) }
            case .end:
                break
            }
            return true
        }
        guard let cut, hasOwnContent(html, before: cut), !isForward(html, from: cut) else { return nil }
        return cut
    }

    private static func blank(_ t: String) -> Bool { t.allSatisfy { $0.isWhitespace || $0 == "\u{A0}" || $0 == "\u{200B}" } }

    enum QuoteKind { case element, rest }

    /// `html` with its quoted history taken off, or nil when it has none. The parser closes what the cut leaves open.
    public static func fold(_ html: String) -> String? {
        guard let cut = htmlCut(html) else { return nil }
        return String(decoding: html.utf8.prefix(cut), as: UTF8.self)
    }

    /// Elements that hold a quote: Gmail (`gmail_quote`), Apple Mail and Thunderbird (`blockquote type=cite`,
    /// `moz-cite-prefix`), Yahoo (`yahoo_quoted`), Proton (`protonmail_quote`). Reply headers with the quote after them:
    /// Outlook on the web and new Outlook (`appendonsend`, `divRplyFwdMsg`, `mail-editor-reference-message-container`)
    /// and Outlook for Windows (its header block's top border).
    static func quoteKind(_ name: String, _ a: [String: String]) -> QuoteKind? {
        let cls = (a["class"] ?? "").lowercased(), id = (a["id"] ?? "").lowercased()
        if id == "divrplyfwdmsg" || id == "appendonsend" || id == "mail-editor-reference-message-container" { return .rest }
        if name == "div" {
            let style = (a["style"] ?? "").lowercased().filter { !$0.isWhitespace }
            if style.contains("border-top:solid#e1e1e1") || style.contains("border-top:solid#b5c4df") { return .rest }
        }
        if cls.contains("gmail_quote") || cls.contains("yahoo_quoted") || cls.contains("protonmail_quote") || cls.contains("moz-cite-prefix") { return .element }
        if id.hasPrefix("yahoo_quoted") { return .element }
        if name == "blockquote", (a["type"] ?? "").lowercased() == "cite" { return .element }
        return nil
    }

    private static func hasOwnContent(_ html: String, before cut: Int) -> Bool {
        var found = false
        HTMLTokens.scan(String(decoding: html.utf8.prefix(cut), as: UTF8.self), limit: cut) { token in
            switch token {
            case .text(let t): found = !blank(t)
            case .start(let name, _): found = name == "img"
            case .end: break
            }
            return !found
        }
        return found
    }

    /// The quote's first text says it is a forward.
    private static func isForward(_ html: String, from cut: Int) -> Bool {
        var text = ""
        let tail = String(decoding: html.utf8.dropFirst(cut).prefix(16_384), as: UTF8.self)
        HTMLTokens.scan(tail, limit: 16_384) { token in
            switch token {
            case .text(let t): text += t
            case .start(let n, _), .end(let n): if ["br", "div", "p", "tr", "blockquote"].contains(n) { text += "\n" }
            }
            return text.count < 600
        }
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if lines.prefix(3).contains(where: isForward) { return true }
        return lines.prefix(8).contains { l in
            let s = l.lowercased()
            return s.hasPrefix("subject: fw:") || s.hasPrefix("subject: fwd:") || s.hasPrefix("subject:fw:") || s.hasPrefix("subject:fwd:")
        }
    }
}
