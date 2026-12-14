import Foundation

extension MessageParts {
    /// A draft from another device has only the wire representation. Accept the subset we can
    /// reproduce exactly. Never render remote markup, fetch a URL or infer tracking consent.
    public static func recoverDraft(html: String) -> (text: String, format: RichFormat?, links: [LinkSpan]?)? {
        guard html.utf8.count <= 512 * 1024 else { return nil }
        let source = html.trimmingCharacters(in: .newlines)
        let wrapper = "<div dir=\"ltr\" style=\"white-space:pre-wrap\">"
        guard source.hasPrefix(wrapper), source.hasSuffix("</div>"), !source.contains(where: \.isNewline) else { return nil }
        let parts = source.dropFirst(wrapper.count).dropLast("</div>".count)
            .components(separatedBy: "</div><br><div class=\"gmail_quote\"><div dir=\"ltr\" class=\"gmail_attr\">")
        var reader = DraftHTML()
        guard parts.count <= 2, reader.read(parts[0]) else { return nil }
        if parts.count == 2 {
            let quote = parts[1].components(separatedBy: "<br></div><blockquote class=\"gmail_quote\" style=\"\(RichText.quoteStyle)\">")
            guard quote.count == 2, quote[1].hasSuffix("</blockquote>") else { return nil }
            let lines = quote[1].dropLast("</blockquote>".count).components(separatedBy: "<br>")
            reader.text += "\n\n" + DraftHTML.unescape(quote[0]) + "\n"
            reader.text += lines.map { "> " + DraftHTML.unescape($0) }.joined(separator: "\n") + "\n"
        }
        let format = reader.format.fitted(to: reader.text)
        let links = LinkSpan.fitted(reader.links, to: reader.text)
        // Includes the link policy, exact tag nesting, escaping and every byte of the quoted reply.
        guard let rebuilt = make(body: reader.text, format: format, links: links, includeHTML: true).html,
              rebuilt.utf8.elementsEqual(source.utf8) else { return nil }
        return (reader.text, format.isEmpty ? nil : format, links.isEmpty ? nil : links)
    }
}

/// Inverse of RichText.html for Courier drafts. The final comparison with the writer is mandatory.
private struct DraftHTML {
    var text = ""
    var format = RichFormat()
    var links: [LinkSpan] = []
    private var style: InlineStyle = []
    private var link: (start: Int, url: String)?
    private var lists: [ListKind] = []
    private var item = false, quote = false, finalListBreak = false
    private var indent = 0, start = 0, offset = 0

    static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    mutating func read(_ html: String) -> Bool {
        // Bound work in the writer, which compares inline runs for each paragraph.
        let chunks = html.split(separator: "<", maxSplits: 4097, omittingEmptySubsequences: false)
        guard chunks.count <= 4097, let first = chunks.first else { return false }
        append(first)
        for chunk in chunks.dropFirst() {
            guard let end = chunk.firstIndex(of: ">"), consume(String(chunk[..<end])) else { return false }
            append(chunk[chunk.index(after: end)...])
        }
        if finalListBreak { text.removeLast() }
        return true
    }

    private mutating func append(_ escaped: Substring) {
        guard !escaped.isEmpty else { return }
        let value = Self.unescape(String(escaped))
        let length = value.utf16.count
        if !style.isEmpty { format.spans.append(.init(location: offset, length: length, style: style)) }
        text += value
        offset += length
        finalListBreak = false
    }

    private mutating func finishLine(newline: Bool) {
        let block = Block(list: item ? lists.last : nil, level: item ? max(0, lists.count - 1) : indent, quote: quote)
        if newline {
            finalListBreak = item && offset > start
            text += "\n"
            offset += 1
        }
        if !block.isPlain, offset > start {
            format.blocks.append(.init(location: start, length: offset - start, block: block))
        }
        start = offset
        item = false
    }

    private mutating func consume(_ tag: String) -> Bool {
        if let t = InlineStyle.tags.first(where: { tag == $0.tag || tag == "/" + $0.tag }) {
            if tag.hasPrefix("/") { style.remove(t.style) } else { style.insert(t.style) }
            return true
        }
        switch tag {
        case "br":
            if lists.isEmpty { finishLine(newline: true) }
        case "ol", "ul":
            if item { finishLine(newline: true) }
            guard lists.count <= RichFormat.maxLevel else { return false }
            lists.append(tag == "ol" ? .number : .bullet)
        case "li": item = true
        case "li style=\"list-style-type:none\"": break // Placeholder for a nested list.
        case "/li":
            if item { finishLine(newline: true) }
        case "/ol", "/ul":
            guard lists.popLast() != nil else { return false }
        case "blockquote style=\"\(RichText.quoteStyle)\"": quote = true
        case "/blockquote":
            finishLine(newline: false)
            quote = false
        case "/div":
            finishLine(newline: false)
            indent = 0
        case "/a":
            guard let link, offset > link.start else { return false }
            links.append(.init(location: link.start, length: offset - link.start, url: link.url))
            self.link = nil
        default:
            let anchor = "a href=\"", margin = "div style=\"margin-left:"
            if tag.hasPrefix(anchor), tag.hasSuffix("\""), link == nil {
                link = (offset, Self.unescape(String(tag.dropFirst(anchor.count).dropLast())))
            } else if tag.hasPrefix(margin), tag.hasSuffix("px\""),
                      let width = Int(tag.dropFirst(margin.count).dropLast(3)) {
                indent = width / RichText.indentPixels
            } else { return false }
        }
        return true
    }
}
