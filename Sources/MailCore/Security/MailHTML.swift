import Foundation

// Mail HTML is hostile input (design.md "Reading"). Copied from the work app
// (ADR-0001): `HTMLTokens` from its Signature.swift, `HTMLScan` and the CSP and rule list of `RemoteContent`
// from its Security.swift. Changes: no trusted image hosts (courier trusts none by default), so two modes.

/// One pass over HTML, front to back: text, start tags (lowercase name, attributes with entities decoded) and
/// end tags. Comments, doctypes and processing instructions are skipped, and so is the content of script,
/// style and the other raw-text elements. Linear in the input: every byte is looked at a bounded number of
/// times, and once no ">" is left a tag or comment that starts there cannot end (the rest is not read, as a
/// browser shows none of it).
/// Comments end where an HTML parser ends them (`-->`, `--!>`, and `<!-->` / `<!--->` at once), and
/// `<noscript>` is read as markup, as mail is shown (scripting off).
enum HTMLTokens {
    enum Token: Equatable {
        case text(String)
        case start(String, [String: String])
        case end(String)
    }

    /// Elements whose content is not markup; it never reaches the visitor.
    static let rawText: Set<String> = ["script", "style", "title", "textarea", "xmp", "iframe", "noembed", "noframes", "template", "plaintext"]
    static let void: Set<String> = ["area", "base", "basefont", "bgsound", "br", "col", "embed", "frame", "hr", "image", "img", "input", "keygen", "link", "meta", "param", "source", "track", "wbr"]

    @inline(__always) private static func letter(_ c: UInt8) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) }
    @inline(__always) private static func space(_ c: UInt8) -> Bool { c == 32 || c == 9 || c == 10 || c == 12 || c == 13 }
    private static func lowered(_ b: ArraySlice<UInt8>) -> String { String(decoding: b.map { $0 >= 65 && $0 <= 90 ? $0 | 0x20 : $0 }, as: UTF8.self) }

    /// Reads at most `limit` bytes. `visit` returns false to stop. True when the whole input was read: false when
    /// it was longer than `limit`, the visitor stopped, or the input ends inside something that never closes
    /// (a comment, a tag, a quoted value, a raw-text element), the rest of which no parser shows as markup.
    @discardableResult
    static func scan(_ html: String, limit: Int, _ visit: (Token) -> Bool) -> Bool { scan(html, limit: limit) { token, _ in visit(token) } }

    /// The same, with where each token is in the input (UTF-8 byte offsets).
    @discardableResult
    static func scan(_ html: String, limit: Int, ranges visit: (Token, Range<Int>) -> Bool) -> Bool {
        let b = Array(html.utf8.prefix(limit)), n = b.count
        let lastClose = b.lastIndex(of: 62) ?? -1
        var i = 0, textStart = 0
        func text(_ end: Int) -> Bool { end > textStart ? visit(.text(entities(b[textStart..<end])), textStart..<end) : true }
        func find(_ byte: UInt8, from: Int) -> Int? {
            var k = from
            while k < n { if b[k] == byte { return k }; k += 1 }
            return nil
        }
        /// Just past the end of a comment whose text starts at `from`: `-->`, or `--!>`.
        func commentEnd(from: Int) -> Int? {
            var k = from
            while k + 2 < n {
                if b[k] == 45, b[k + 1] == 45 {
                    if b[k + 2] == 62 { return k + 3 }
                    if b[k + 2] == 33, k + 3 < n, b[k + 3] == 62 { return k + 4 }
                }
                k += 1
            }
            return nil
        }
        /// The "<" of the end tag `</name` (any case) at or after `from`.
        func endTag(_ name: [UInt8], from: Int) -> Int? {
            var k = from
            while k + 1 < n {
                if b[k] == 60, b[k + 1] == 47 {
                    var m = 0
                    while m < name.count, k + 2 + m < n, (b[k + 2 + m] | 0x20) == name[m] { m += 1 }
                    if m == name.count, k + 2 + m >= n || space(b[k + 2 + m]) || b[k + 2 + m] == 47 || b[k + 2 + m] == 62 { return k }
                }
                k += 1
            }
            return nil
        }
        while i < n {
            guard b[i] == 60, i + 1 < n else { i += 1; continue }
            let c = b[i + 1]
            if i > lastClose {   // no ">" left: a tag, comment or end tag that starts here never ends, and hides the rest
                guard letter(c) || c == 33 || c == 47 || c == 63 else { i += 1; continue }
                _ = text(i)
                return false
            }
            if c == 33 || c == 63 || (c == 47 && i + 2 < n && !letter(b[i + 2])) {   // <!-- -->, <!doctype>, <?…>, a bogus </…>
                guard text(i) else { return false }
                if c == 33, i + 3 < n, b[i + 2] == 45, b[i + 3] == 45 {
                    let k = i + 4
                    if k < n, b[k] == 62 { i = k + 1 }                                     // <!-->: empty, and closed
                    else if k + 1 < n, b[k] == 45, b[k + 1] == 62 { i = k + 2 }            // <!--->: the same
                    else {
                        guard let e = commentEnd(from: k) else { return false }
                        i = e
                    }
                } else {
                    guard let e = find(62, from: i + 2) else { return false }
                    i = e + 1
                }
                textStart = i
                continue
            }
            if c == 47 {
                guard text(i) else { return false }
                var j = i + 2
                while j < n, !space(b[j]), b[j] != 47, b[j] != 62 { j += 1 }
                let name = lowered(b[(i + 2)..<j])
                guard let e = find(62, from: j) else { return false }
                let tag = i..<(e + 1)
                i = e + 1; textStart = i
                guard visit(.end(name), tag) else { return false }
                continue
            }
            guard letter(c) else { i += 1; continue }   // a "<" that starts nothing is text
            guard text(i) else { return false }
            var j = i + 1
            while j < n, !space(b[j]), b[j] != 47, b[j] != 62 { j += 1 }
            let name = lowered(b[(i + 1)..<j])
            var attributes: [String: String] = [:], closed = false
            while j < n {
                if space(b[j]) || b[j] == 47 { j += 1; continue }
                if b[j] == 62 { closed = true; j += 1; break }
                let s = j
                while j < n, !space(b[j]), b[j] != 47, b[j] != 62, b[j] != 61 || j == s { j += 1 }
                let key = lowered(b[s..<j])
                while j < n, space(b[j]) { j += 1 }
                var value = ""
                if j < n, b[j] == 61 {
                    j += 1
                    while j < n, space(b[j]) { j += 1 }
                    if j < n, b[j] == 34 || b[j] == 39 {
                        guard let e = find(b[j], from: j + 1) else { return false }   // a quote that never closes: nothing after it is markup
                        value = entities(b[(j + 1)..<e]); j = e + 1
                    } else {
                        let vs = j
                        while j < n, !space(b[j]), b[j] != 62 { j += 1 }
                        value = entities(b[vs..<j])
                    }
                }
                if !key.isEmpty, attributes[key] == nil, attributes.count < 64 { attributes[key] = value.utf8.count > 8192 ? "" : value }
            }
            guard closed else { return false }
            let tag = i..<j
            i = j; textStart = i
            guard visit(.start(name, attributes), tag) else { return false }
            if rawText.contains(name) {
                guard let e = endTag(Array(name.utf8), from: i) else { return false }
                i = e; textStart = i
            }
        }
        return text(n) && (n < limit || html.utf8.count == n)
    }

    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{A0}", "ndash": "–", "mdash": "—", "middot": "·", "bull": "•",
        "hellip": "…", "copy": "©", "reg": "®", "trade": "™", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "laquo": "«", "raquo": "»",
        "zwnj": "\u{200C}", "zwj": "\u{200D}", "shy": "\u{AD}", "times": "×", "euro": "€", "pound": "£", "yen": "¥", "cent": "¢", "deg": "°",
        "para": "¶", "sect": "§", "thinsp": "\u{2009}", "ensp": "\u{2002}", "emsp": "\u{2003}", "lrm": "\u{200E}", "rlm": "\u{200F}",
    ]

    /// Character references decoded: the named ones above, decimal and hexadecimal. Anything else stays as written.
    static func entities(_ b: ArraySlice<UInt8>) -> String {
        guard b.contains(38) else { return String(decoding: b, as: UTF8.self) }
        var out = [UInt8]()
        out.reserveCapacity(b.count)
        var i = b.startIndex
        while i < b.endIndex {
            guard b[i] == 38 else { out.append(b[i]); i += 1; continue }
            var j = i + 1
            if j < b.endIndex, b[j] == 35 {
                j += 1
                let hex = j < b.endIndex && (b[j] == 120 || b[j] == 88)
                if hex { j += 1 }
                var value: UInt32 = 0, digits = 0
                while j < b.endIndex, digits < 8 {
                    let c = b[j]
                    let d: UInt32? = c >= 48 && c <= 57 ? UInt32(c - 48) : hex && (c | 0x20) >= 97 && (c | 0x20) <= 102 ? UInt32((c | 0x20) - 87) : nil
                    guard let d else { break }
                    value = value * (hex ? 16 : 10) + d; j += 1; digits += 1
                }
                if digits > 0 {
                    if j < b.endIndex, b[j] == 59 { j += 1 }
                    let scalar = value == 0 ? nil : Unicode.Scalar(value)
                    out += Array(String(Character(scalar ?? "\u{FFFD}")).utf8)
                    i = j
                    continue
                }
            } else {
                let s = j
                while j < b.endIndex, j - s < 10, letter(b[j]) || (b[j] >= 48 && b[j] <= 57) { j += 1 }
                if j > s, let v = named[String(decoding: b[s..<j], as: UTF8.self)] {
                    if j < b.endIndex, b[j] == 59 { j += 1 }
                    out += Array(v.utf8)
                    i = j
                    continue
                }
            }
            out.append(38)
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }
}

// MARK: - Scanners (single pass; no backtracking regexes on mail)

enum HTMLScan {
    private static let lt = UInt8(ascii: "<"), gt = UInt8(ascii: ">")
    @inline(__always) private static func lower(_ c: UInt8) -> UInt8 { c >= 65 && c <= 90 ? c | 0x20 : c }
    @inline(__always) private static func space(_ c: UInt8) -> Bool { c == 32 || c == 9 || c == 10 || c == 12 || c == 13 }

    private static func has(_ b: [UInt8], _ pattern: [UInt8], at i: Int) -> Bool {
        guard i >= 0, i + pattern.count <= b.count else { return false }
        for (k, p) in pattern.enumerated() where b[i + k] != p { return false }
        return true
    }

    /// Every `<link …>` start tag taken out (any case). For the fail-closed view, as defense in depth: WebKit does
    /// not apply the CSP to `<link rel=preconnect>` (a connection to any host), and that view shows HTML only
    /// with its block-all rule list (`MailWebView.Coordinator.load`). The tags are the ones Courier's own
    /// tokenizer reads (`HTMLTokens`, quoted values included), each replaced by a space, so taking one out can
    /// never join the text around it into a new tag; any `<link` still left (in what that tokenizer reads as a
    /// comment, raw text or a value, where another parser might read markup, or cut off by the end) loses its
    /// "<" to "&lt;", which makes no tag in any context.
    static func removeLinkElements(_ html: String) -> String {
        var cuts: [Range<Int>] = []
        HTMLTokens.scan(html, limit: Int.max) { token, range in
            if case .start("link", _) = token { cuts.append(range) }
            return true
        }
        let b = Array(html.utf8)
        var joined = [UInt8]()
        joined.reserveCapacity(b.count)
        var last = 0
        for r in cuts { joined += b[last..<r.lowerBound]; joined.append(32); last = r.upperBound }
        joined += b[last...]
        let link = Array("link".utf8)
        var out = [UInt8]()
        out.reserveCapacity(joined.count + 16)
        for (i, c) in joined.enumerated() {
            let n = i + 1 + link.count
            if c == lt, n <= joined.count, (0..<link.count).allSatisfy({ lower(joined[i + 1 + $0]) == link[$0] }),
               n == joined.count || space(joined[n]) || joined[n] == UInt8(ascii: "/") || joined[n] == gt {
                out += Array("&lt;".utf8)
            } else {
                out.append(c)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// No shadow roots and no MathML (FS-02): what is inside a shadow root (declarative, from `<template
    /// shadowrootmode>`; a closed one no script can reach) and MathML's own links (`href` on any MathML element) are out
    /// of reach of the script that gives every link its tooltip, so a sender's title could stand over where a link goes.
    /// Every `<template …>` start tag Courier's tokenizer reads is written as a bare `<template>` (its content stays
    /// inert, as without the attribute), every `<math …>` start tag is taken out (what it held is ordinary text and
    /// unknown elements); any `<template` or `<math` still left (in what that tokenizer reads as text, a comment or raw
    /// text, where another parser might read markup) loses its "<" to "&lt;". Mail has neither as a rule: untouched then.
    static func removeShadowRootsAndMath(_ html: String) -> String {
        let b = Array(html.utf8)
        let template = Array("template".utf8), math = Array("math".utf8)
        func opens(_ name: [UInt8], at i: Int, in s: [UInt8]) -> Bool {   // "<name" followed by a space, "/", ">" or the end
            let n = i + 1 + name.count
            guard s[i] == lt, n <= s.count, (0..<name.count).allSatisfy({ lower(s[i + 1 + $0]) == name[$0] }) else { return false }
            return n == s.count || space(s[n]) || s[n] == UInt8(ascii: "/") || s[n] == gt
        }
        guard b.indices.contains(where: { b[$0] == lt && (opens(template, at: $0, in: b) || opens(math, at: $0, in: b)) }) else { return html }
        var cuts: [(range: Range<Int>, template: Bool)] = []
        HTMLTokens.scan(html, limit: Int.max) { token, range in
            if case let .start(name, _) = token, name == "template" || name == "math" { cuts.append((range, name == "template")) }
            return true
        }
        // The tags replaced (a template's by a bare one, a math's by a space, so taking one out joins nothing into a tag),
        // then every "<" that would still open one of them is disarmed, across where pieces were joined; Courier's own
        // bare `<template>`s are left as they are.
        var joined = [UInt8](), own = Set<Int>()
        joined.reserveCapacity(b.count + 16)
        var last = 0
        for c in cuts where c.range.lowerBound >= last {
            joined += b[last..<c.range.lowerBound]
            if c.template { own.insert(joined.count); joined += Array("<template>".utf8) } else { joined.append(32) }
            last = c.range.upperBound
        }
        joined += b[last...]
        var out = [UInt8]()
        out.reserveCapacity(joined.count + 16)
        for (i, c) in joined.enumerated() {
            if c == lt, !own.contains(i), opens(template, at: i, in: joined) || opens(math, at: i, in: joined) { out += Array("&lt;".utf8) } else { out.append(c) }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// True when the HTML references something remote: a `src=` / `background=` attribute with an http(s)
    /// URL, or a CSS `url(http…`. Pass lowercased HTML. Decides only whether "Load images" is offered.
    static func hasRemoteReference(_ lowercased: String) -> Bool {
        let b = Array(lowercased.utf8)
        let names = ["src", "background", "poster"].map { Array($0.utf8) }, srcset = Array("srcset".utf8)
        let http = Array("http://".utf8), https = Array("https://".utf8), css = Array("url(".utf8)
        func remote(at r: Int) -> Bool { has(b, http, at: r) || has(b, https, at: r) }
        func quote(_ c: UInt8) -> Bool { c == UInt8(ascii: "\"") || c == UInt8(ascii: "'") }
        // One cursor through the whole document: a srcset value, once scanned, is never scanned again.
        var i = 0
        while i < b.count {
            defer { i += 1 }
            // CSS url(...), with or without quotes and spaces inside the parenthesis.
            if b[i] == UInt8(ascii: "u"), has(b, css, at: i) {
                var r = i + css.count
                while r < b.count, space(b[r]) || quote(b[r]) { r += 1 }
                if remote(at: r) { return true }
                continue
            }
            guard b[i] == UInt8(ascii: "=") else { continue }
            var l = i - 1
            while l >= 0, space(b[l]) { l -= 1 }
            var r = i + 1
            while r < b.count, space(b[r]) { r += 1 }
            var q: UInt8?
            if r < b.count, quote(b[r]) {
                q = b[r]
                r += 1
                // HTML trims a URL attribute's leading spaces: `src=" https://…"` loads too.
                while r < b.count, space(b[r]) { r += 1 }
            }
            // srcset lists candidates: any of them may be remote, not only the first.
            if has(b, srcset, at: l - srcset.count + 1) {
                var j = r
                while j < b.count, q.map({ b[j] != $0 }) ?? !(space(b[j]) || b[j] == UInt8(ascii: ">")) {
                    if remote(at: j) { return true }
                    j += 1
                }
                i = max(i, j - 1)
                continue
            }
            guard names.contains(where: { has(b, $0, at: l - $0.count + 1) }) else { continue }
            if remote(at: r) { return true }
        }
        return false
    }
}
