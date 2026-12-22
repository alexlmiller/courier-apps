import Foundation

// Formatting in the composer's text, as a draft keeps it and as it is sent (design.md "Composing"): bold, italic,
// underline and strikethrough over ranges of the text; bulleted and numbered lists (nested), quotes and indentation per
// paragraph; links over ranges. A draft keeps them as UTF-16 ranges of `Draft.body`, as the editors count them; an open
// editor keeps them as text attributes (MailUI's `RichStorage`). The HTML part is written here through a fixed allowlist
// (b, i, u, s, ol, ul, li, blockquote, br, a div for indentation, links to http, https and mailto only), every text
// escaped; the text part as it reads ("1. ", "- " with indentation, "> " for a quote, a link's address after its text).
//
// Ported from the work app's `Sources/RichText.swift` (ADR-0001), without its mentions, signatures and paste reader.

// MARK: - The model

/// The inline formatting of a range of the text.
public struct InlineStyle: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let bold = InlineStyle(rawValue: 1)
    public static let italic = InlineStyle(rawValue: 2)
    public static let underline = InlineStyle(rawValue: 4)
    public static let strike = InlineStyle(rawValue: 8)
    public static let all: InlineStyle = [.bold, .italic, .underline, .strike]
    /// Each one's element in the HTML part, in the order they open (and close the other way round).
    public static let tags: [(style: InlineStyle, tag: String)] = [(.bold, "b"), (.italic, "i"), (.underline, "u"), (.strike, "s")]
}

public enum ListKind: String, Codable, Hashable, Sendable { case bullet, number }

/// What a paragraph is beyond its text: an item of a list at a nesting level, part of a quote, or indented (`level`
/// without a list). Plain: none of these.
public struct Block: Codable, Hashable, Sendable {
    public var list: ListKind?
    /// How deep: a list's nesting (0 its outermost items), or a paragraph's indentation (0 none).
    public var level = 0
    public var quote = false

    public static let plain = Block()
    public var isPlain: Bool { list == nil && level == 0 && !quote }

    public init(list: ListKind? = nil, level: Int = 0, quote: Bool = false) {
        self.list = list
        self.level = level
        self.quote = quote
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        list = try c.decodeIfPresent(ListKind.self, forKey: .list)
        level = min(max(try c.decodeIfPresent(Int.self, forKey: .level) ?? 0, 0), RichFormat.maxLevel)
        quote = try c.decodeIfPresent(Bool.self, forKey: .quote) ?? false
    }

    /// As an editor keeps it, a number in a text attribute (nil: plain), and back.
    public var code: Int? {
        guard !isPlain else { return nil }
        return (list == .bullet ? 1 : list == .number ? 2 : 0) | (min(max(level, 0), RichFormat.maxLevel) << 2) | (quote ? 64 : 0)
    }

    public init(code: Int) {
        list = code & 3 == 1 ? .bullet : code & 3 == 2 ? .number : nil
        level = min((code >> 2) & 15, RichFormat.maxLevel)
        quote = code & 64 != 0
    }
}

/// A draft's formatting: inline styles over UTF-16 ranges of its text, and the block of each paragraph that has one (a
/// run from the paragraph's first character to the end of its line feed). A paragraph is what a line feed ends.
public struct RichFormat: Codable, Equatable, Hashable, Sendable {
    public struct Span: Codable, Equatable, Hashable, Sendable {
        public var location: Int
        public var length: Int
        public var style: InlineStyle
        public var range: NSRange { NSRange(location: location, length: length) }
        public init(location: Int, length: Int, style: InlineStyle) {
            self.location = location
            self.length = length
            self.style = style
        }
    }

    public struct Run: Codable, Equatable, Hashable, Sendable {
        public var location: Int
        public var length: Int
        public var block: Block
        public var range: NSRange { NSRange(location: location, length: length) }
        public init(location: Int, length: Int, block: Block) {
            self.location = location
            self.length = length
            self.block = block
        }
    }

    public var spans: [Span] = []
    public var blocks: [Run] = []
    /// The block of the empty line at the end of the text (after its last line feed, or the empty text), which no
    /// character holds. Nil: plain. Nothing sent shows it.
    public var end: Block?

    /// The deepest nesting: seven levels, as many as a reader can still tell apart.
    public static let maxLevel = 6
    /// Spans and runs read at most from a stored draft (an editor makes a few per paragraph).
    static let maxRuns = 20_000

    public var isEmpty: Bool { spans.isEmpty && blocks.isEmpty && end == nil }

    public init(spans: [Span] = [], blocks: [Run] = [], end: Block? = nil) {
        self.spans = spans
        self.blocks = blocks
        self.end = end
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        spans = Array((try c.decodeIfPresent([Span].self, forKey: .spans) ?? []).prefix(Self.maxRuns))
        blocks = Array((try c.decodeIfPresent([Run].self, forKey: .blocks) ?? []).prefix(Self.maxRuns))
        end = try c.decodeIfPresent(Block.self, forKey: .end)
    }

    /// Where each paragraph of `units` is: from its first character through its line feed. A text ending in a line feed
    /// has no paragraph after it here (it holds no character a format could stand on).
    public static func paragraphs(_ units: [UInt16]) -> [NSRange] {
        var out: [NSRange] = [], start = 0
        for (i, u) in units.enumerated() where u == 10 {
            out.append(NSRange(location: start, length: i + 1 - start))
            start = i + 1
        }
        if start < units.count { out.append(NSRange(location: start, length: units.count - start)) }
        return out
    }

    /// This format made to fit `body`: spans inside it, none over another (styles over the same characters joined), next
    /// to each other only when they differ, with known styles only; one run per formatted paragraph, from the run that
    /// holds the paragraph's first character, with a level an editor can show; the end's block while `body` ends in an
    /// empty line.
    public func fitted(to body: String) -> RichFormat {
        let units = Array(body.utf16), n = units.count
        // Inline: a sweep over where styles start and end.
        var events: [(at: Int, bit: Int, delta: Int)] = []
        for s in spans {
            let a = max(0, min(s.location, n)), b = max(a, min(s.location + max(s.length, 0), n))
            guard b > a else { continue }
            for (k, t) in InlineStyle.tags.enumerated() where s.style.contains(t.style) {
                events.append((a, k, 1))
                events.append((b, k, -1))
            }
        }
        events.sort { $0.at < $1.at }
        var counts = [0, 0, 0, 0], out: [Span] = [], i = 0, at = 0
        func current() -> InlineStyle {
            InlineStyle.tags.enumerated().reduce(into: InlineStyle()) { if counts[$1.offset] > 0 { $0.insert($1.element.style) } }
        }
        while i < events.count {
            let x = events[i].at, before = current()
            if x > at, !before.isEmpty {
                if let last = out.last, last.location + last.length == at, last.style == before { out[out.count - 1].length += x - at } else { out.append(Span(location: at, length: x - at, style: before)) }
            }
            while i < events.count, events[i].at == x {
                counts[events[i].bit] += events[i].delta
                i += 1
            }
            at = x
        }
        // Blocks: each paragraph takes the run its first character is in.
        let runs = blocks.filter { $0.length > 0 }.sorted { $0.location < $1.location }
        var placed: [Run] = [], r = 0
        for p in Self.paragraphs(units) {
            while r < runs.count, runs[r].location + runs[r].length <= p.location { r += 1 }
            guard r < runs.count, runs[r].location <= p.location else { continue }
            var b = runs[r].block
            b.level = min(max(b.level, 0), Self.maxLevel)
            if !b.isPlain { placed.append(Run(location: p.location, length: p.length, block: b)) }
        }
        var last = end
        if var b = last {
            b.level = min(max(b.level, 0), Self.maxLevel)
            last = b.isPlain || (n > 0 && units[n - 1] != 10) ? nil : b
        }
        return RichFormat(spans: out, blocks: placed, end: last)
    }

    /// After the text changed from `old` to `new` outside an editor, found as the part that differs: what is before it
    /// stays, what is after it moves, what was deleted goes with it, and a range the change falls inside grows or shrinks
    /// with it. The empty line at the end keeps its block while the change ends before it. Then fitted to the new text.
    public func adjusted(from old: String, to new: String) -> RichFormat {
        guard !isEmpty, old != new else { return self }
        let o = Array(old.utf16), n = Array(new.utf16)
        var p = 0
        while p < o.count, p < n.count, o[p] == n[p] { p += 1 }
        var s = 0
        while s < o.count - p, s < n.count - p, o[o.count - 1 - s] == n[n.count - 1 - s] { s += 1 }
        let oe = o.count - s, ne = n.count - s, delta = n.count - o.count
        func move(_ location: Int, _ length: Int) -> (Int, Int)? {
            let a = location, b = location + length
            if oe <= a { return (a + delta, length) }
            if p >= b { return (a, length) }
            if p <= a, oe >= b { return nil }
            if p >= a, oe <= b { return (a, length + delta) }
            if p < a { return (ne, b - oe) }
            return (a, p - a)
        }
        var out = RichFormat()
        for sp in spans { if let (l, n) = move(sp.location, sp.length), n > 0 { out.spans.append(Span(location: l, length: n, style: sp.style)) } }
        for r in blocks { if let (l, n) = move(r.location, r.length), n > 0 { out.blocks.append(Run(location: l, length: n, block: r.block)) } }
        if s > 0 { out.end = end }
        return out.fitted(to: new)
    }
}

/// A link over a range of a text (UTF-16) and where it goes.
public struct LinkSpan: Codable, Equatable, Hashable, Sendable {
    public var location: Int
    public var length: Int
    public var url: String
    public var range: NSRange { NSRange(location: location, length: length) }
    public init(location: Int, length: Int, url: String) {
        self.location = location
        self.length = length
        self.url = url
    }

    /// Links inside `body`, none over another, each to an address `ComposeLink.url` accepts.
    public static func fitted(_ links: [LinkSpan], to body: String) -> [LinkSpan] {
        let n = (body as NSString).length
        var out: [LinkSpan] = []
        for l in links.sorted(by: { $0.location < $1.location }) where l.location >= 0 && l.length > 0 && l.location + l.length <= n {
            guard let url = ComposeLink.url(l.url), out.last.map({ $0.location + $0.length <= l.location }) ?? true else { continue }
            out.append(LinkSpan(location: l.location, length: l.length, url: url))
        }
        return out
    }
}

/// Where a link the user writes may go: http or https with a host (and no user part, which disguises the host), or a
/// mailto with an address. A bare domain gets https.
public enum ComposeLink {
    public static let maxURL = 2048

    public static func url(_ typed: String) -> String? {
        var s = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("<"), s.hasSuffix(">"), s.count > 2 { s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces) }
        guard !s.isEmpty, s.utf8.count <= maxURL,
              !s.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) || "<>\"".unicodeScalars.contains($0) })
        else { return nil }
        if !s.contains(":"), s.contains("."), !s.hasPrefix("."), !s.contains("@") { s = "https://" + s }
        if !s.lowercased().hasPrefix("mailto:"), !s.contains(":"), s.contains("@") { s = "mailto:" + s }
        guard let url = URL(string: s) else { return nil }
        switch Links.action(url) {
        case .browser: return url.absoluteString
        case .compose:
            let address = String(s.dropFirst("mailto:".count).prefix { $0 != "?" })
            let decoded = address.removingPercentEncoding ?? address
            guard let at = decoded.firstIndex(of: "@"), at != decoded.startIndex, decoded.index(after: at) != decoded.endIndex else { return nil }
            return url.absoluteString
        case .refuse: return nil
        }
    }

    /// A pasted address that links the selected text instead of replacing it: one with a scheme (`://` or `mailto:`)
    /// or a host starting `www.`. Other text, such as a file name or "e.g.", pastes as text.
    public static func pasted(_ s: String) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.hasPrefix("<") { t.removeFirst() }
        guard t.contains("://") || t.hasPrefix("mailto:") || t.hasPrefix("www.") else { return nil }
        return url(s)
    }
}

// MARK: - What is sent

public enum RichText {
    /// For each paragraph, its number in its own numbered list (nil: not a numbered item). The lists are those the HTML
    /// part writes: consecutive items of one quote state; an item one level deeper starts a list inside the item before
    /// it; at its own level, an item of the other kind starts a new list, and so does an item after a shallower one.
    public static func numbers(_ blocks: [Block?]) -> [Int?] {
        var out: [Int?] = Array(repeating: nil, count: blocks.count)
        var stack: [(kind: ListKind, level: Int, count: Int)] = [], quote: Bool?
        for (i, b) in blocks.enumerated() {
            guard let b, let kind = b.list else {
                stack = []
                quote = nil
                continue
            }
            if quote != b.quote {
                stack = []
                quote = b.quote
            }
            let level = min(max(b.level, 0), RichFormat.maxLevel)
            while let top = stack.last, top.level > level { stack.removeLast() }
            if let top = stack.last, top.level == level {
                if top.kind == kind { stack[stack.count - 1].count += 1 } else { stack[stack.count - 1] = (kind, level, 1) }
            } else {
                stack.append((kind, level, 1))
            }
            if kind == .number { out[i] = stack[stack.count - 1].count }
        }
        return out
    }

    /// Each paragraph's block in `text`, by the paragraph's number.
    static func blocks(_ format: RichFormat, in text: String) -> [Block?] {
        let paragraphs = RichFormat.paragraphs(Array(text.utf16))
        var out = [Block?](repeating: nil, count: paragraphs.count)
        let starts = Dictionary(uniqueKeysWithValues: paragraphs.enumerated().map { ($1.location, $0) })
        for r in format.blocks { if let k = starts[r.location] { out[k] = r.block } }
        return out
    }

    /// Indentation in the text part: four spaces a level.
    public static let indent = "    "

    /// `text` as the text part: each paragraph after its quote mark ("> "), its indentation and its list marker ("1. ",
    /// "- "), each link's address after its text. A line with only those marks loses its last space.
    public static func text(_ text: String, format: RichFormat, links: [LinkSpan]) -> String {
        let f = format.fitted(to: text), units = Array(text.utf16)
        let paragraphs = RichFormat.paragraphs(units)
        let blocks = Self.blocks(f, in: text)
        let numbers = Self.numbers(blocks)
        let links = LinkSpan.fitted(links, to: text)
        var out = ""
        for (k, p) in paragraphs.enumerated() {
            let newline = units[NSMaxRange(p) - 1] == 10, end = NSMaxRange(p) - (newline ? 1 : 0)
            var line = "", from = p.location
            // A link over a line break, or ending on one, has its address after its last line's text.
            for l in links where l.location < end && l.location + l.length > p.location {
                let b = min(l.location + l.length, end)
                line += String(decoding: units[from..<b], as: UTF16.self)
                from = b
                guard l.location + l.length <= NSMaxRange(p) else { continue }
                let shown = String(decoding: units[l.location..<(l.location + l.length)], as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let address = l.url.lowercased().hasPrefix("mailto:") ? String(l.url.dropFirst(7)) : l.url
                if !shown.isEmpty, shown != address, shown != l.url { line += " <" + address + ">" }
            }
            line += String(decoding: units[from..<end], as: UTF16.self)
            var prefix = ""
            if let b = blocks[k] {
                if b.quote { prefix += "> " }
                prefix += String(repeating: indent, count: min(max(b.level, 0), RichFormat.maxLevel))
                if b.list == .number { prefix += "\(numbers[k] ?? 1). " } else if b.list == .bullet { prefix += "- " }
            }
            if line.isEmpty { while prefix.last == " " { prefix.removeLast() } }
            out += prefix + line + (newline ? "\n" : "")
        }
        return out
    }

    /// The quote bar Gmail draws, without its class: a quote written here is the user's text, never folded away as
    /// history.
    public static let quoteStyle = "margin:0 0 0 .8ex;border-left:1px #ccc solid;padding-left:1ex"
    /// Indentation in the HTML part, a level.
    public static let indentPixels = 40

    /// `text` as HTML: each paragraph's text escaped, with its inline styles (b, i, u, s) and links (`<a href>`); plain
    /// paragraphs on lines of their own (`<br>`), lists as `<ol>`/`<ul>` (a nested list inside the item before it),
    /// quotes in a `<blockquote>` with Gmail's bar, indentation as a `<div>` with a left margin. Every element written
    /// here is closed here.
    public static func html(_ text: String, format: RichFormat, links: [LinkSpan]) -> String {
        let f = format.fitted(to: text), units = Array(text.utf16)
        let paragraphs = RichFormat.paragraphs(units)
        let blocks = Self.blocks(f, in: text)
        let anchors = LinkSpan.fitted(links, to: text).map {
            Inline.Link(a: $0.location, b: $0.location + $0.length, opening: "<a href=\"\(MailDocument.escape($0.url))\">")
        }
        let inline = Inline(units: units, spans: f.spans, links: anchors)

        var out = "", lists: [(kind: ListKind, level: Int, placeholder: Bool)] = [], quote = false, indent = 0
        func tag(_ k: ListKind) -> String { k == .number ? "ol" : "ul" }
        func closeLists() { while let l = lists.popLast() { out += "</li></\(tag(l.kind))>" } }
        func closeIndent() {
            if indent > 0 {
                out += "</div>"
                indent = 0
            }
        }
        func item(_ kind: ListKind, _ level: Int) {
            while let top = lists.last, top.level > level {
                lists.removeLast()
                out += "</li></\(tag(top.kind))>"
            }
            if let top = lists.last, top.level == level {
                if top.kind == kind, !top.placeholder {
                    out += "</li><li>"
                    return
                }
                lists.removeLast()
                out += "</li></\(tag(top.kind))><\(tag(kind))><li>"
                lists.append((kind, level, false))
                return
            }
            // A level with no item of its own above this one: an item without a marker holds the deeper list.
            var l = (lists.last?.level ?? -1) + 1
            while l < level {
                out += "<\(tag(kind))><li style=\"list-style-type:none\">"
                lists.append((kind, l, true))
                l += 1
            }
            out += "<\(tag(kind))><li>"
            lists.append((kind, level, false))
        }
        for (k, p) in paragraphs.enumerated() {
            let pEnd = NSMaxRange(p), newline = units[pEnd - 1] == 10, textEnd = pEnd - (newline ? 1 : 0)
            let content = textEnd > p.location ? inline.html(p.location, textEnd) : ""
            let block = blocks[k] ?? .plain
            if block.quote != quote {
                closeLists()
                closeIndent()
                out += quote ? "</blockquote>" : "<blockquote style=\"\(quoteStyle)\">"
                quote = block.quote
            }
            if let kind = block.list {
                closeIndent()
                item(kind, min(max(block.level, 0), RichFormat.maxLevel))
                out += content.isEmpty ? "<br>" : content
            } else {
                closeLists()
                let level = min(max(block.level, 0), RichFormat.maxLevel)
                if level != indent {
                    closeIndent()
                    if level > 0 {
                        out += "<div style=\"margin-left:\(indentPixels * level)px\">"
                        indent = level
                    }
                }
                out += content + (newline ? "<br>" : "")
            }
        }
        closeLists()
        closeIndent()
        if quote { out += "</blockquote>" }
        return out
    }

    /// One paragraph's inline HTML: the text between every place a style or a link starts or ends, escaped, inside the
    /// elements that hold there.
    struct Inline {
        struct Link {
            let a: Int, b: Int, opening: String
        }

        let units: [UInt16]
        let spans: [RichFormat.Span]
        let links: [Link]

        /// Never between the two halves of a character outside the Basic Multilingual Plane.
        private func snap(_ i: Int) -> Int {
            guard i > 0, i < units.count, (0xDC00...0xDFFF).contains(units[i]), (0xD800...0xDBFF).contains(units[i - 1]) else { return i }
            return i + 1
        }

        func html(_ from: Int, _ to: Int) -> String {
            var cuts = Set([from, to])
            for s in spans where s.location < to && s.location + s.length > from {
                cuts.insert(max(s.location, from))
                cuts.insert(min(s.location + s.length, to))
            }
            for l in links where l.a < to && l.b > from {
                cuts.insert(max(l.a, from))
                cuts.insert(min(l.b, to))
            }
            let points = Array(Set(cuts.map(snap))).filter { $0 >= from && $0 <= to }.sorted()
            var out = "", openLink: Int?, openStyle = InlineStyle()
            func closeStyle() {
                for t in InlineStyle.tags.reversed() where openStyle.contains(t.style) { out += "</\(t.tag)>" }
                openStyle = []
            }
            for (x, y) in zip(points, points.dropFirst()) where y > x {
                let style = spans.filter { $0.location <= x && $0.location + $0.length >= y }.reduce(InlineStyle()) { $0.union($1.style) }
                let link = links.firstIndex { $0.a <= x && $0.b >= y }
                if link != openLink {
                    closeStyle()
                    if openLink != nil { out += "</a>" }
                    if let link { out += links[link].opening }
                    openLink = link
                }
                if style != openStyle {
                    closeStyle()
                    for t in InlineStyle.tags where style.contains(t.style) { out += "<\(t.tag)>" }
                    openStyle = style
                }
                out += MailDocument.escape(String(decoding: units[x..<y], as: UTF16.self))
            }
            closeStyle()
            if openLink != nil { out += "</a>" }
            return out
        }
    }
}

// MARK: - The parts of a message

/// The quote `AccountModel.replyDraft` writes under a reply: an "On …, … wrote:" line, then only quoted or blank lines
/// to the end, with the blank lines before it.
public enum ReplyQuote {
    /// `body` split before its quote. Anything else is all text. `text + quote` is always `body`.
    public static func split(_ body: String) -> (text: String, quote: String) {
        let lines = body.components(separatedBy: "\n")
        guard let i = lines.lastIndex(where: { $0.hasPrefix("On ") && $0.hasSuffix(" wrote:") }),
              lines[(i + 1)...].allSatisfy({ $0.isEmpty || $0.hasPrefix(">") }),
              // A sign-off that happens to end the text, with nothing quoted under it, isn't a quote.
              lines[(i + 1)...].contains(where: { $0.hasPrefix(">") }) else { return (body, "") }
        var start = i
        while start > 0, lines[start - 1].isEmpty { start -= 1 }
        return (lines[..<start].joined(separator: "\n"), (start == 0 ? "" : "\n") + lines[start...].joined(separator: "\n"))
    }

    /// The quote as Gmail writes one, so Gmail, Apple Mail and Outlook fold it: the "wrote:" line, then the quoted
    /// lines (one level of "> " taken off) in a `blockquote`. Every text escaped.
    static func html(_ quote: String) -> String {
        var lines = quote.components(separatedBy: "\n")
        while lines.first?.isEmpty == true { lines.removeFirst() }
        while lines.last?.isEmpty == true { lines.removeLast() }
        guard let attribution = lines.first else { return "" }
        let quoted = lines.dropFirst().map { line -> String in
            var s = Substring(line)
            if s.hasPrefix(">") { s = s.dropFirst() }
            if s.hasPrefix(" ") { s = s.dropFirst() }
            return MailDocument.escape(String(s))
        }
        return "<div class=\"gmail_quote\"><div dir=\"ltr\" class=\"gmail_attr\">\(MailDocument.escape(attribution))<br></div>"
            + "<blockquote class=\"gmail_quote\" style=\"\(RichText.quoteStyle)\">\(quoted.joined(separator: "<br>"))</blockquote></div>"
    }
}

/// A draft's body as the message's parts. Without formatting or links: the text alone, as typed. With them: the text
/// part with list, quote and link marks, and an HTML part beside it (a reply's quote written as Gmail writes one).
public enum MessageParts {
    public static func make(body: String, format: RichFormat?, links: [LinkSpan]?, includeHTML: Bool = false) -> (text: String, html: String?) {
        let format = format ?? RichFormat(), links = links ?? []
        var (own, quote) = ReplyQuote.split(body)
        // A link the user put inside the quote keeps it whole: the quote is then their text too. A style there may be
        // a stale range from before the quote was added, so it counts for nothing.
        let ownEnd = (own as NSString).length
        if !quote.isEmpty, links.contains(where: { $0.location + $0.length > ownEnd && $0.length > 0 }) {
            (own, quote) = (body, "")
        }
        let f = format.fitted(to: own), l = LinkSpan.fitted(links, to: own)
        guard !f.isEmpty || !l.isEmpty || includeHTML else { return (body, nil) }
        let text = RichText.text(own, format: f, links: l) + quote
        // Lines keep their spaces, as typed; the quote's own lines are inside it.
        var html = "<div dir=\"ltr\" style=\"white-space:pre-wrap\">" + RichText.html(own, format: f, links: l) + "</div>"
        if !quote.isEmpty { html += "<br>" + ReplyQuote.html(quote) }
        return (text, html)
    }
}

// MARK: - Editing rules

/// What a composer's format commands do: the keys, the bar's buttons and the iPhone's bar run these.
public enum FormatCommand: Equatable, Sendable {
    case style(InlineStyle)
    case list(ListKind)
    case quote
    case indent, outdent
    /// The inline styles of the selection taken off (lists, quotes and links stay, as in Gmail).
    case clear
    /// A link over the selection, or the one the caret is in edited.
    case link

    /// The name of its step in Undo.
    public var undoName: String {
        switch self {
        case let .style(s): s == .bold ? "Bold" : s == .italic ? "Italic" : s == .underline ? "Underline" : "Strikethrough"
        case let .list(k): k == .number ? "Numbered List" : "Bulleted List"
        case .quote: "Quote"
        case .indent: "Indent"
        case .outdent: "Outdent"
        case .clear: "Remove Formatting"
        case .link: "Link"
        }
    }
}

/// What typing a markdown prefix at the start of a paragraph converts that paragraph into.
public enum AutoformatBlock: Sendable, Equatable {
    case list(ListKind)
    case quote
}

/// How lists, quotes and indentation change, paragraph by paragraph (an editor applies what these return).
public enum ListRules {
    /// "1. ", "1) ", "- " or "* " typed at the start of a paragraph that is not in a list: the list it starts.
    public static func autoformat(_ typed: String) -> ListKind? {
        switch typed {
        case "1. ", "1) ": .number
        case "- ", "* ": .bullet
        default: nil
        }
    }

    /// "> " typed at the start of a paragraph that is not yet in a quote.
    public static func autoformatQuote(_ typed: String) -> Bool {
        typed == "> "
    }

    /// "1. ", "1) ", "- ", "* " or "> " typed at the start of a paragraph.
    public static func autoformatBlock(_ typed: String) -> AutoformatBlock? {
        if autoformatQuote(typed) { return .quote }
        return autoformat(typed).map(AutoformatBlock.list)
    }

    /// Every paragraph a list of that kind (a list keeps its level); when all of them are one already, none is.
    public static func toggled(_ blocks: [Block], _ kind: ListKind) -> [Block] {
        let off = !blocks.isEmpty && blocks.allSatisfy { $0.list == kind }
        return blocks.map { b in
            var n = b
            if off {
                n.list = nil
                n.level = 0
            } else {
                if b.list == nil { n.level = 0 }
                n.list = kind
            }
            return n
        }
    }

    /// Every paragraph in a quote; when all of them are already, none is.
    public static func quoteToggled(_ blocks: [Block]) -> [Block] {
        let off = !blocks.isEmpty && blocks.allSatisfy(\.quote)
        return blocks.map {
            var n = $0
            n.quote = !off
            return n
        }
    }

    /// One level deeper (`by` 1) or shallower (-1); an outermost item that goes shallower leaves its list.
    public static func indented(_ blocks: [Block], by: Int) -> [Block] {
        blocks.map { b in
            var n = b
            if by < 0, b.level == 0 {
                n.list = nil
                return n
            }
            n.level = min(max(b.level + by, 0), RichFormat.maxLevel)
            return n
        }
    }

    /// Return in an empty paragraph: an item of a nested list goes one level up, an outermost item leaves its list, an
    /// empty line of a quote leaves the quote. nil: an ordinary new line.
    public static func afterReturnOnEmpty(_ b: Block) -> Block? {
        if b.list != nil {
            var n = b
            if b.level > 0 { n.level -= 1 } else { n.list = nil }
            return n
        }
        if b.quote {
            var n = b
            n.quote = false
            return n
        }
        return nil
    }

    /// ⌫ at the start of a paragraph: an item loses its marker (keeping its indentation), an indented paragraph goes a
    /// level shallower, a quoted one leaves the quote. nil: the ordinary delete (the paragraph joins the one before it).
    public static func afterBackspaceAtStart(_ b: Block) -> Block? {
        if b.list != nil {
            var n = b
            n.list = nil
            return n
        }
        if b.level > 0 {
            var n = b
            n.level -= 1
            return n
        }
        if b.quote {
            var n = b
            n.quote = false
            return n
        }
        return nil
    }
}

/// Pasted text as an editor takes it: line feeds for every line break, no control characters but tabs, no attachment
/// characters.
public enum PastedText {
    public static func plain(_ s: String) -> String {
        var out = String.UnicodeScalarView(), afterCR = false
        for u in s.unicodeScalars {
            if u.value == 0x0D {
                out.append("\n")
                afterCR = true
                continue
            }
            defer { afterCR = false }
            if u.value == 0x0A {
                if !afterCR { out.append("\n") }
                continue
            }
            if u.value == 0x2028 || u.value == 0x2029 {
                out.append("\n")
                continue
            }
            if (u.value < 0x20 && u.value != 0x09) || u.value == 0x7F || u.value == 0xFFFC || (0x80...0x9F).contains(u.value) { continue }
            out.append(u)
        }
        return String(out)
    }
}
