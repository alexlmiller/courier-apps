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
        "img{max-width:100%;height:auto} table{max-width:100%} pre{white-space:pre-wrap;font:inherit;margin:0} a{color:#1f6fe5} " +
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

    /// Mail that sets its own background: a newsletter or receipt rather than a written message. White, transparent and
    /// `none`, which mail clients write into plain replies, don't count.
    public static func isDesigned(_ html: String) -> Bool {
        let h = html.lowercased()
        for key in ["bgcolor=", "background-color:", "background:", "background-image:"] {
            var rest = h[...]
            while let r = rest.range(of: key) {
                let start = rest[r.upperBound...].drop { $0 == "\"" || $0 == "'" || $0.isWhitespace }
                let value = String(start.prefix { !";\"'>".contains($0) }.filter { !$0.isWhitespace })
                if !value.isEmpty, !plainBackgrounds.contains(where: { value.hasPrefix($0) }) { return true }
                rest = rest[r.upperBound...]
            }
        }
        return false
    }

    private static let plainBackgrounds = ["transparent", "none", "inherit", "initial", "unset", "white", "#fff", "#ffffff",
                                           "rgb(255,255,255)", "rgba(255,255,255", "rgba(0,0,0,0)", "window"]

    /// A message's HTML behind its policy. Shadow roots, MathML and `<link>` elements never get there, in either
    /// mode: a preconnect or DNS prefetch reaches its host whatever the CSP and the rule list say. `original` keeps the
    /// sender's colors on white; otherwise the page follows the app's appearance and dark flattens its colors.
    public static func html(_ html: String, mode: RemoteContent.Mode, original: Bool = false) -> String {
        // Cut at the cap on bytes, then decode leniently: a cut through a character must not lose the whole text.
        guard html.utf8.count <= maxHTML else { return text(PlainText.fromHTML(String(decoding: Data(html.utf8.prefix(maxHTML)), as: UTF8.self))) }
        let safe = HTMLScan.removeLinkElements(HTMLScan.removeShadowRootsAndMath(html))
        return RemoteContent.cspTag(mode) + (original ? Self.original : style + flatten) + safe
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
