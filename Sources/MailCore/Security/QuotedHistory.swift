import Foundation

/// The quoted history under a reply, found so a conversation shows each message's own words only (design.md
/// "Reading"). A forward is never history: its copy is new to the conversation, so a message whose first quote is a
/// forward is shown whole. Nothing is folded when no text of the message's own comes before the quote, and an
/// inline reply (answers between quoted lines) keeps its quotes.
public enum QuotedHistory {
    // MARK: Plain text

    /// `text` split where its quoted history starts: `own + quote == text`. Nil when nothing is folded.
    public static func split(_ text: String) -> (own: String, quote: String)? {
        // Keep the original indices. CRLF is a single Character and a message can mix line endings.
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let start = start(lines.map(String.init)) else { return nil }
        var cut = start
        // Outlook's rule of underscores above its header goes with the quote.
        while cut > 0, isBlank(lines[cut - 1]) || isRule(lines[cut - 1]) { cut -= 1 }
        guard cut > 0 else { return nil }
        let index = lines[cut - 1].endIndex
        return (String(text[..<index]), String(text[index...]))
    }

    /// The first line of the quoted history, or nil.
    static func start(_ lines: [String]) -> Int? {
        let trailing = trailingQuote(lines)
        var separator: Int?
        for (i, raw) in lines.prefix(trailing ?? lines.count).enumerated() {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if isForward(line) { return nil }
            if line.isEmpty { continue }
            if isFrom(line) {
                let next = lines.dropFirst(i + 1).prefix(8)
                if next.contains(where: isSent), next.contains(where: isSubject) {
                    // A quote followed by prose may be an answer embedded in the older message.
                    if next.contains(where: isForwardHeader) || lines.prefix(trailing ?? lines.count).contains(where: { marker($0) == .quote }) { return nil }
                    return separator ?? i
                }
            }
            separator = isSeparator(line) ? i : nil
        }
        return trailing
    }

    /// A run of quoted lines (blank lines between them allowed) that ends the message.
    private static func trailingQuote(_ lines: [String]) -> Int? {
        var i = lines.count
        // Under an attribution, "> 1:45" and "> 123 Example Street" are quoted too. Without one,
        // keep comparisons like "> 200 seats" visible. Never cross an inline answer.
        var unambiguous: Int?, sawComparison = false
        while i > 0 {
            let line = lines[i - 1]
            if isBlank(line) { i -= 1; continue }
            guard let marker = marker(line) else { break }
            i -= 1
            if marker == .comparison { sawComparison = true }
            if !sawComparison { unambiguous = i }
        }
        guard unambiguous != nil || sawComparison else { return nil }
        return attributionStart(lines[..<i]) ?? unambiguous
    }

    private static func isBlank(_ s: some StringProtocol) -> Bool { s.allSatisfy { $0.isWhitespace || $0 == "\u{200B}" } }
    private static func isRule(_ s: some StringProtocol) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count >= 10 && t.allSatisfy { $0 == "_" }
    }
    private enum Marker { case quote, comparison }
    private static func marker(_ s: String) -> Marker? {
        let line = s.drop(while: { $0.isWhitespace || $0 == "\u{200B}" })
        guard line.first == ">" else { return nil }
        let next = line.dropFirst().drop(while: \.isWhitespace).first
        return next == "=" || next?.isNumber == true ? .comparison : .quote
    }

    /// "---------- Forwarded message ---------" (Gmail), "Begin forwarded message:" (Apple Mail),
    /// "-------- Forwarded Message --------" (Thunderbird).
    static func isForward(_ line: String) -> Bool {
        let l = line.lowercased()
        if l.hasPrefix("begin forwarded message") || l.hasPrefix("début du message transféré") { return true }
        guard l.hasPrefix("---") else { return false }
        return ["forwarded message", "weitergeleitete nachricht", "message transféré", "mensaje reenviado",
                "messaggio inoltrato", "mensagem encaminhada", "doorgestuurd bericht"].contains(where: l.contains)
    }

    /// "-----Original Message-----" (Outlook).
    private static func isSeparator(_ line: String) -> Bool {
        let l = line.lowercased()
        guard l.hasPrefix("---") else { return false }
        return ["original message", "ursprüngliche nachricht", "message d'origine", "mensaje original",
                "messaggio originale", "mensagem original", "oorspronkelijk bericht"].contains(where: l.contains)
    }

    /// Match only immediately above a quote. Long names and mailto links can span multiple lines.
    private static func attributionStart(_ lines: ArraySlice<String>) -> Int? {
        var text = ""
        for i in lines.suffix(4).indices.reversed() {
            let line = lines[i]
            guard line.utf8.count + text.utf8.count < 1024, !isBlank(line), marker(line) == nil else { break }
            let part = line.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
            text = text.isEmpty ? part : part + " " + text
            guard text.hasSuffix(":") || text.hasSuffix("：") else { break }
            let stem = text.dropLast().trimmingCharacters(in: .whitespaces)
            if (stem.hasPrefix("on ") && stem.hasSuffix(" wrote")) ||
                (stem.hasPrefix("le ") && stem.hasSuffix(" a écrit")) ||
                (stem.hasPrefix("el ") && stem.hasSuffix(" escribió")) ||
                (stem.hasPrefix("il ") && stem.hasSuffix(" ha scritto")) ||
                (stem.hasPrefix("em ") && stem.hasSuffix(" escreveu")) ||
                (stem.hasPrefix("am ") && stem.contains(" schrieb ")) ||
                (stem.hasPrefix("op ") && stem.contains(" schreef ")) ||
                (stem.hasPrefix("den ") && stem.contains(" skrev ")) ||
                (stem.contains("@") && (stem.hasSuffix("写道") || stem.hasSuffix("さんは書きました"))) { return i }
        }
        return nil
    }

    /// Outlook localizes header labels and sometimes leaves a nonbreaking space before the colon.
    private static func field(_ line: String) -> String {
        guard let colon = line.prefix(32).firstIndex(of: ":") else { return "" }
        return line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isFrom(_ line: String) -> Bool {
        ["from", "von", "de", "da", "van"].contains(field(line))
    }

    private static func isSent(_ line: String) -> Bool {
        ["sent", "date", "gesendet", "datum", "envoyé", "enviado", "enviada em", "inviato", "inviata", "verzonden"].contains(field(line))
    }

    private static func isSubject(_ line: String) -> Bool {
        ["subject", "betreff", "objet", "asunto", "assunto", "oggetto", "onderwerp"].contains(field(line))
    }

    private static func isForwardHeader(_ line: String) -> Bool {
        guard isSubject(line), let colon = line.firstIndex(of: ":") else { return false }
        return isForwardSubject(String(line[line.index(after: colon)...]))
    }

    /// The outer subject can mark a forward even when the embedded subject has no prefix.
    public static func isForwardSubject(_ subject: String) -> Bool {
        ["fw", "fwd", "wg", "tr", "rv", "enc", "i"].contains(field(subject))
    }

    // MARK: HTML

    /// Bytes read looking for a quote: past this a message is shown whole.
    static let htmlLimit = MailDocument.maxHTML

    /// The UTF-8 offset in `html` where its quoted history starts, or nil: the start tag of the first quote element
    /// after which none of the message's own text or images come. A quote with answers after it is context, kept.
    public static func htmlCut(_ html: String) -> Int? {
        guard html.utf8.count <= htmlLimit else { return nil }
        var cut: Int?, open: (name: String, depth: Int, blocks: Int, afterBlock: Bool)?
        var lastRule: Int?, outlook = false, borderOnly = false
        var sawAttribution = false
        var lead = QuoteLead()
        let complete = HTMLTokens.scan(html, limit: htmlLimit) { token, range in
            if var o = open {
                // An answer may sit between Gmail's attribution and the quoted block
                // or after that block. Keep the exchange visible in either case.
                if o.name != "blockquote" {
                    switch token {
                    case .start("blockquote", _):
                        o.blocks += 1
                    case .start("div", let a) where o.blocks == 0 && a["class"]?.lowercased().contains("gmail_attr") == true:
                        sawAttribution = true
                    case .end("div") where sawAttribution && o.blocks == 0: o.afterBlock = true
                    case .end("blockquote") where o.blocks > 0: o.blocks -= 1; o.afterBlock = true
                    case .text(let t) where o.afterBlock && o.blocks == 0 && !isBlank(t): return false
                    case .start("img", _) where o.afterBlock && o.blocks == 0: return false
                    default: break
                    }
                }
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
                if !isBlank(t) { cut = nil; lastRule = nil }
                lead.append(t, at: range.lowerBound)
            case .start(let name, let a):
                if name == "img" { cut = nil; lastRule = nil; lead = QuoteLead(); return true }
                let kind = quoteKind(name, a)
                if kind != nil || ["div", "p", "br", "hr", "blockquote", "tr"].contains(name) {
                    guard lead.finishLine() else { return false }
                }
                if name == "hr" { lastRule = range.lowerBound; return true }
                if kind == nil, name != "blockquote" {
                    if name == "div" || name == "p" { lead.start = range.lowerBound }
                    return true
                }
                // Apple Mail puts the attribution outside the blockquote. An unmarked blockquote
                // on its own can equally be a pull quote in an article.
                let attribution = lead.attribution
                guard kind != nil || attribution != nil else { return true }
                // Outlook draws a rule above its reply header: it goes with the quote.
                if cut == nil { cut = attribution ?? lastRule ?? range.lowerBound }
                lead = QuoteLead()
                // A reply header with the quoted message after it, not inside it: the rest is history.
                if kind == .rest {
                    outlook = true
                    borderOnly = !outlookIDs.contains(a["id"]?.lowercased() ?? "")
                    return false
                }
                sawAttribution = false
                if !HTMLTokens.void.contains(name) { open = (name, 1, 0, false) }
            case .end(let name):
                if ["div", "p", "blockquote", "tr"].contains(name), !lead.finishLine() { return false }
            }
            return true
        }
        guard complete || outlook, open == nil, let cut, hasOwnContent(html, before: cut),
              isHistory(html, from: cut, outlook: outlook, borderOnly: borderOnly) else { return nil }
        return cut
    }

    /// Only keep the last four lines, with their original byte offsets. Inline formatting and links
    /// split a single attribution into multiple tokens. A forward outside the quote stops folding.
    private struct QuoteLead {
        var start: Int?
        private var text = ""
        private var lines: [String] = []
        private var offsets: [Int] = []

        mutating func append(_ value: String, at offset: Int) {
            if start == nil { start = offset }
            if text.utf8.count < 1024 { text += value }
        }

        mutating func finishLine() -> Bool {
            defer { start = nil; text = "" }
            guard let start, !isBlank(text) else { return true }
            if isForward(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return false }
            if lines.count == 4 { lines.removeFirst(); offsets.removeFirst() }
            lines.append(text)
            offsets.append(start)
            return true
        }

        var attribution: Int? { attributionStart(lines[...]).map { offsets[$0] } }
    }

    private static let outlookIDs: Set<String> = ["divrplyfwdmsg", "appendonsend", "mail-editor-reference-message-container"]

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
        if outlookIDs.contains(id) { return .rest }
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
            case .text(let t): found = !isBlank(t)
            case .start(let name, _): found = name == "img"
            case .end: break
            }
            return !found
        }
        return found
    }

    /// Require an actual Outlook header. An empty appendonsend placeholder or matching border color
    /// is common in ordinary HTML and isn't enough evidence to hide the rest of a message.
    private static func isHistory(_ html: String, from cut: Int, outlook: Bool, borderOnly: Bool) -> Bool {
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
        if lines.prefix(3).contains(where: isForward) || lines.prefix(8).contains(where: isForwardHeader) { return false }
        if borderOnly && !lines.prefix(8).contains(where: isSubject) { return false }
        return !outlook || lines.prefix(2).contains(where: isFrom)
    }
}
