import Foundation

/// What a message may load (design.md "Reading"): nothing remote by default, with no trusted hosts; `⇧L`
/// allows https images for one message. No mode ever allows scripts, frames, remote CSS, fonts, media or forms.
/// The CSP and the rule list are the work app's (`RemoteContent` in its Security.swift).
public enum RemoteContent: Sendable {
    public enum Mode: Sendable, Hashable, CaseIterable { case none, images }

    /// Prepended to every document, so it applies to everything the message holds, with or without a rule list.
    /// `<meta refresh>` is outside CSP: the navigation policy cancels it.
    public static func csp(_ mode: Mode) -> String {
        let images = mode == .images ? " https:" : ""
        return "default-src 'none'; style-src 'unsafe-inline'; img-src data:\(images); font-src 'none'; media-src 'none'; " +
            "frame-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'"
    }

    public static func cspTag(_ mode: Mode) -> String {
        "<meta http-equiv=\"Content-Security-Policy\" content=\"\(csp(mode))\">"
    }

    /// The content rule list (WebKit's network layer) for a mode: block every load of any scheme, then let the
    /// view's own document and inline `data:` images through, and https images when allowed.
    public static func ruleJSON(_ mode: Mode) -> String {
        var rules: [[String: Any]] = [
            ["trigger": ["url-filter": ".*"], "action": ["type": "block"]],
            ["trigger": ["url-filter": "^about:blank$", "resource-type": ["document"]], "action": ["type": "ignore-previous-rules"]],
            ["trigger": ["url-filter": "^data:", "resource-type": ["image"]], "action": ["type": "ignore-previous-rules"]],
        ]
        if mode == .images {
            rules.append(["trigger": ["url-filter": "^https://", "resource-type": ["image"]], "action": ["type": "ignore-previous-rules"]])
        }
        // A literal: serializing it cannot fail, and a list that does not compile leaves messages as text.
        return String(decoding: try! JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys]), as: UTF8.self)
    }

    public static func ruleListId(_ mode: Mode) -> String { mode == .none ? "courier-remote-none-v2" : "courier-remote-images-v2" }

    /// True when the HTML references something remote, which is when "Load images" is offered.
    public static func hasRemoteImages(_ html: String) -> Bool { HTMLScan.hasRemoteReference(html.lowercased()) }
}

/// The documents a message view loads.
public enum MailDocument {
    /// Over this, a message is shown as text (the work app's render cap).
    public static let maxHTML = 2_000_000

    static let layout = "body{font:15px/1.45 -apple-system,system-ui;margin:0;word-wrap:break-word;overflow-wrap:anywhere;overflow-x:auto;overflow-y:hidden} " +
        "img{max-width:100%;height:auto} table{max-width:100%} " +
        // Reserve whole words when columns compete for space. Keep long links and single-column layouts wrappable.
        ":where(td:not(:only-child),th:not(:only-child)){overflow-wrap:break-word} " +
        "pre{white-space:pre-wrap;font:inherit;margin:0} a{color:#1f6fe5;overflow-wrap:anywhere} " +
        // Form fields a message carries are inert: nothing in mail is typed into, and keys stay the app's.
        "input,textarea,select,button,[contenteditable]{pointer-events:none!important;-webkit-user-modify:read-only!important}"
    /// After the CSP: DNS prefetching off before the message's own markup, which WebKit then can't turn on, since a
    /// prefetched link's host is reached whatever the CSP and the rule list say.
    static let style = "<meta http-equiv='x-dns-prefetch-control' content='off'><meta name='color-scheme' content='light dark'><meta name='viewport' content='width=device-width,initial-scale=1'>" +
        "<style>html,body{background:transparent!important}" + layout +
        "@media (prefers-color-scheme: dark){body{color:#e8e8ea} a{color:#6aa5ff}}</style>"
    /// Dark appearance: the sender's colors give way, so dark text on a dark ground never happens.
    static let flatten = "<style>@media (prefers-color-scheme: dark){html,body{color:#e8e8ea!important}" +
        "body *{color:inherit!important;background-color:transparent!important;background-image:none!important;border-color:rgba(255,255,255,.18)!important}" +
        "body a,body a *{color:#6aa5ff!important}}</style>"

    /// Designed mail as its sender drew it: light only, on white, with the sender's colors and backgrounds. The app
    /// shows it in a card of its own (design.md "Reading").
    static let original = "<meta http-equiv='x-dns-prefetch-control' content='off'><meta name='color-scheme' content='light only'><meta name='viewport' content='width=device-width,initial-scale=1'>" +
        "<style>html{background:#fff;color:#111}" + layout + "</style>"

    /// Office, Gmail and Apple Mail often set a different default on each paragraph or span. Match common
    /// editor defaults only. Leave emphasis, colors, indentation, tables, code and intentional typefaces alone.
    static let correspondence = """
        <style>
        body{font-family:-apple-system,system-ui!important;font-size:15px!important;line-height:1.45!important;margin:0!important}
        body :is(p,div,span,font,li,a):is(
          .MsoNormal,.MsoListParagraph,.Apple-style-span,
          [style*="calibri" i],[style*="aptos" i],[style*="arial" i],[style*="helvetica" i],
          [style*="segoe ui" i],[style*="-apple-system" i],[style*="sans-serif" i],
          [face*="arial" i],[face*="helvetica" i],[face*="sans-serif" i]
        ):not(table *,pre *,code *,kbd *,samp *){
          font-family:inherit!important;font-size:inherit!important;line-height:inherit!important
        }
        body p.MsoNormal:not(table *){margin-block:0!important}
        body>p:first-child,body>div:first-child>p:first-child{margin-block-start:0}
        body>p:last-child,body>div:last-child>p:last-child{margin-block-end:0}
        body blockquote:is([type=cite i],.gmail_quote){
          margin-inline:0!important;padding-inline-start:.85em!important;border-inline-start:2px solid #8886!important
        }
        </style>
        """

    /// Preserve template layouts even on a white background. Look at the markup, not CSS examples in
    /// message text or the table and logo a client may append in a personal signature.
    public static func isDesigned(_ html: String) -> Bool {
        var designed = false, tables = 0
        var sheet: Int?, signature: (name: String, depth: Int)?
        HTMLTokens.scan(html, limit: maxHTML) { token, range in
            if var s = signature {
                switch token {
                case .start(let name, _) where name == s.name: s.depth += 1
                case .end(let name) where name == s.name: s.depth -= 1
                default: break
                }
                signature = s.depth > 0 ? s : nil
                return true
            }
            switch token {
            case .start(let name, let attrs):
                if MailSignature.isWrapper(name, attrs), !HTMLTokens.void.contains(name) {
                    signature = (name, 1)
                    return true
                }
                if name == "style" { sheet = range.upperBound }
                if name == "table" { tables += 1 }
                designed = tables > 1 || hasLayout(name, attrs)
            case .end("table"): tables = max(0, tables - 1)
            case .end("style"):
                if let start = sheet {
                    // The tokenizer deliberately skips raw stylesheet content.
                    let css = html.utf8.dropFirst(start).prefix(range.lowerBound - start)
                    designed = designedCSS(String(decoding: css, as: UTF8.self))
                    sheet = nil
                }
            default: break
            }
            return !designed
        }
        return designed
    }

    private static func hasLayout(_ name: String, _ attrs: [String: String]) -> Bool {
        if let color = attrs["bgcolor"], !plainBackgrounds.contains(compact(color)) { return true }
        if let image = attrs["background"], !image.isEmpty { return true }
        if name == "table" {
            if let role = attrs["role"]?.lowercased(), role == "presentation" || role == "none" { return true }
            if let width = attrs["width"], wide(compact(width)) { return true }
        }
        if name == "a", let url = attrs["href"]?.lowercased(), url.contains("unsubscribe") { return true }
        if attrs["class"]?.lowercased().contains("preheader") == true { return true }
        if let style = attrs["style"] { return designedCSS(style, element: name) }
        return false
    }

    private static func wide(_ value: String) -> Bool {
        if value == "100%" { return true }
        let pixels = value.hasSuffix("px") ? value.dropLast(2) : value[...]
        return (Int(pixels) ?? 0) >= 400
    }

    private static func compact(_ value: String) -> String { value.lowercased().filter { !$0.isWhitespace } }

    private static func designedCSS(_ css: String, element: String? = nil) -> Bool {
        let css = compact(css)
        if element == nil, css.contains("@media"), css.contains("max-width:") || css.contains("min-width:") || css.contains("device-width:") { return true }
        guard css.contains("background") || css.contains("width:") else { return false }
        // Consume one declaration at a time, even on a stylesheet full of tiny rules.
        var rest = css[...]
        while !rest.isEmpty {
            let part = rest.prefix { $0 != ";" && $0 != "{" && $0 != "}" }
            rest = rest[part.endIndex...].dropFirst()
            guard let colon = part.firstIndex(of: ":") else { continue }
            let key = part[..<colon], raw = part[part.index(after: colon)...]
            let value = String(raw.hasSuffix("!important") ? raw.dropLast("!important".count) : raw)
            switch key {
            case "background", "background-color", "background-image":
                if !plainBackgrounds.contains(value) { return true }
            case "width", "max-width":
                if element == "table", wide(value) { return true }
                if key == "max-width", element == "div", value.hasSuffix("px"), wide(value) { return true }
            default: break
            }
        }
        return false
    }

    // Exact values only. Pale colors like #fff4df are deliberate, even though they start with #fff.
    private static let plainBackgrounds: Set<String> = ["", "transparent", "none", "inherit", "initial", "unset", "white", "#fff", "#ffffff",
        "rgb(255,255,255)", "rgba(255,255,255,1)", "rgba(255,255,255,0)", "rgba(0,0,0,0)", "window"]

    /// For a folded fragment only. CSS `:last-child` ignores text nodes, so it could remove even the
    /// break between two lines of a reply. Cut only a blank tail and let WebKit close open wrappers.
    public static func trimmingTrailingBlanks(_ html: String) -> String {
        var cut: Int?, pre = 0, content = false
        let complete = HTMLTokens.scan(html, limit: maxHTML) { token, range in
            switch token {
            case .text(let text):
                if !text.allSatisfy({ $0.isWhitespace || $0 == "\u{200B}" }) {
                    cut = nil
                    content = true
                }
            case .start(let name, _):
                if name == "pre" { pre += 1 }
                if pre == 0, content, ["br", "div", "p", "span", "o:p"].contains(name) {
                    cut = cut ?? range.lowerBound
                } else {
                    cut = nil
                    if name == "img" { content = true }
                }
            case .end("pre"): pre = max(0, pre - 1)
            case .end: break
            }
            return true
        }
        guard complete, let cut else { return html }
        return String(decoding: html.utf8.prefix(cut), as: UTF8.self)
    }

    /// A message's HTML behind its policy. Shadow roots, MathML and `<link>` elements never get there, in either
    /// mode: a preconnect or DNS prefetch reaches its host whatever the CSP and the rule list say. `original` keeps the
    /// sender's colors on white; otherwise the page follows the app's appearance and dark flattens its colors.
    public static func html(_ html: String, mode: RemoteContent.Mode, original: Bool = false, designed: Bool? = nil) -> String {
        // Cut at the cap on bytes, then decode leniently: a cut through a character must not lose the whole text.
        guard html.utf8.count <= maxHTML else { return text(PlainText.fromHTML(String(decoding: Data(html.utf8.prefix(maxHTML)), as: UTF8.self))) }
        let safe = HTMLScan.removeLinkElements(HTMLScan.removeShadowRootsAndMath(html))
        let head = original ? Self.original : style + ((designed ?? isDesigned(html)) ? "" : correspondence) + flatten
        return RemoteContent.cspTag(mode) + head + safe
    }

    /// `document` with everything in it drawn `zoom` times larger (the iPhone's text size setting), laid out to the
    /// same width. The rule goes after courier's own style, so the CSP stays first.
    public static func zoomed(_ document: String, by zoom: Double) -> String {
        guard zoom != 1, zoom > 0, let head = [style, original].first(where: { document.contains($0) }),
              let r = document.range(of: head) else { return document }
        return document.replacingCharacters(in: r, with: head + "<style>html{zoom:\(String(format: "%.3f", zoom))}</style>")
    }

    /// Plain text as a document: escaped, so nothing in it is markup.
    public static func text(_ text: String) -> String {
        RemoteContent.cspTag(.none) + style + "<pre>" + escape(text) + "</pre>"
    }

    public static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for c in s.unicodeScalars {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.unicodeScalars.append(c)
            }
        }
        return out
    }
}

/// One link policy (design.md "Reading"): a link from a message opens only on a click, and only http and https
/// with a host, or mailto, which opens a courier draft.
public enum Links {
    public enum Action: Equatable, Sendable {
        case browser(URL)
        case compose(URL)
        case refuse(String)
    }

    public static func action(_ url: URL) -> Action {
        let scheme = url.scheme?.lowercased()
        if scheme == "mailto" { return .compose(url) }
        // A user part (https://bank.example@evil.example) disguises the host a link goes to.
        if scheme == "http" || scheme == "https", !(url.host() ?? "").isEmpty, url.user() == nil, url.password() == nil { return .browser(url) }
        return .refuse(scheme ?? "no scheme")
    }

    /// A mailto: link (RFC 6068) as a new draft's fields. Only to, cc, subject and body are taken: a link
    /// never sets bcc, other headers or attachments, and the draft is only opened, never sent.
    public static func mailto(_ url: URL) -> (to: [String], cc: [String], subject: String, body: String)? {
        guard url.scheme?.lowercased() == "mailto",
              let parts = URLComponents(string: url.absoluteString.replacingOccurrences(of: "+", with: "%2B")) else { return nil }
        // URLComponents has decoded `path` and the query values once already: decoding again would turn a
        // literal %0A into a line break. Header fields never keep a line break or other control character.
        func oneLine(_ s: String) -> String { String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }) }
        func split(_ s: String) -> [String] {
            oneLine(s).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains("@") }
        }
        var to = split(parts.path), cc: [String] = []
        var subject = "", body = ""
        for item in parts.queryItems ?? [] {
            let v = item.value ?? ""
            switch item.name.lowercased() {
            case "to": to += split(v)
            case "cc": cc += split(v)
            case "subject": subject = String(oneLine(v).prefix(500))
            case "body": body = String(v.prefix(20_000))
            default: break
            }
        }
        return (to, cc, subject, body)
    }
}
