import Foundation
import Testing
@testable import MailCore

// Formatting in the composer (RichText.swift): the model a draft keeps, the HTML and text parts it makes, links, the
// list rules, and drafts and sends that keep it. Ported from the work app's `Tests/FormatTests.swift` (ADR-0001); the
// editor's own tests are in `RichEditorTests.swift`.

func span(_ text: String, in body: String, _ style: InlineStyle) -> RichFormat.Span {
    let r = (body as NSString).range(of: text)
    return RichFormat.Span(location: r.location, length: r.length, style: style)
}

/// The run of the paragraph that holds `text`.
func run(_ text: String, in body: String, _ block: Block) -> RichFormat.Run {
    let ns = body as NSString, p = ns.paragraphRange(for: ns.range(of: text))
    return RichFormat.Run(location: p.location, length: p.length, block: block)
}

/// The parts of `body` with `format`, the HTML without the wrapper every formatted message has.
func formatted(_ body: String, _ format: RichFormat, links: [LinkSpan] = []) -> (text: String, html: String) {
    let parts = MessageParts.make(body: body, format: format, links: links)
    let prefix = "<div dir=\"ltr\" style=\"white-space:pre-wrap\">"
    var html = parts.html ?? ""
    if html.hasPrefix(prefix), html.hasSuffix("</div>") { html = String(html.dropFirst(prefix.count).dropLast(6)) }
    return (parts.text, html)
}

/// Every element in `html` is one the composer writes, with only the attributes it writes, and every link goes where
/// `ComposeLink` allows. The text is escaped, so every `<` starts a tag.
func allowlisted(_ html: String) -> Bool {
    let tags: Set<String> = ["div", "b", "i", "u", "s", "ol", "ul", "li", "blockquote", "a", "br"]
    let attributes: Set<String> = ["dir", "style", "href", "class"]
    var rest = Substring(html)
    while let open = rest.firstIndex(of: "<") {
        guard let close = rest[open...].firstIndex(of: ">") else { return false }
        let tag = rest[rest.index(after: open)..<close]
        rest = rest[rest.index(after: close)...]
        if tag.hasPrefix("/") { continue }
        let name = String(tag.prefix { $0.isLetter })
        guard tags.contains(name) else { return false }
        var attrs = tag.dropFirst(name.count)
        while let eq = attrs.firstIndex(of: "=") {
            let key = attrs[..<eq].trimmingCharacters(in: .whitespaces)
            guard attributes.contains(key) else { return false }
            let valueStart = attrs.index(after: eq)
            guard attrs[valueStart...].first == "\"", let end = attrs[attrs.index(after: valueStart)...].firstIndex(of: "\"") else { return false }
            let value = String(attrs[attrs.index(after: valueStart)..<end])
            if key == "href", ComposeLink.url(value.replacingOccurrences(of: "&amp;", with: "&")) == nil { return false }
            attrs = attrs[attrs.index(after: end)...]
        }
        guard attrs.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
    }
    return true
}

@Suite struct FormatTests {
    // MARK: The model

    @Test func theModelIsFittedToItsText() throws {
        let body = "Hello world\nSecond line\nThird"
        var f = RichFormat(spans: [span("Hello", in: body, .bold), RichFormat.Span(location: 3, length: 5, style: .italic)])
        #expect(f.fitted(to: body).spans == [RichFormat.Span(location: 0, length: 3, style: .bold), RichFormat.Span(location: 3, length: 2, style: [.bold, .italic]),
                                             RichFormat.Span(location: 5, length: 3, style: .italic)], "styles over the same characters join; none over another")
        f = RichFormat(spans: [RichFormat.Span(location: 0, length: 2, style: .bold), RichFormat.Span(location: 2, length: 3, style: .bold)])
        #expect(f.fitted(to: body).spans == [RichFormat.Span(location: 0, length: 5, style: .bold)], "next to each other with the same style: one span")
        f = RichFormat(spans: [RichFormat.Span(location: -4, length: 6, style: .underline), RichFormat.Span(location: 27, length: 50, style: .strike),
                               RichFormat.Span(location: 4, length: 2, style: InlineStyle(rawValue: 0xF0)), RichFormat.Span(location: 6, length: 0, style: .bold)])
        #expect(f.fitted(to: body).spans == [RichFormat.Span(location: 0, length: 2, style: .underline), RichFormat.Span(location: 27, length: 2, style: .strike)],
                "cut to the text; unknown styles and empty spans go")
        let list = Block(list: .number)
        f = RichFormat(blocks: [RichFormat.Run(location: 13, length: 2, block: list), RichFormat.Run(location: 24, length: 1, block: Block(list: .bullet, level: 9, quote: true)),
                                RichFormat.Run(location: 0, length: 3, block: .plain)])
        #expect(f.fitted(to: body).blocks == [RichFormat.Run(location: 24, length: 5, block: Block(list: .bullet, level: RichFormat.maxLevel, quote: true))],
                "a block is its paragraph's only when it holds the paragraph's first character; plain ones go; levels are cut to the deepest")
        for code in 0..<128 {
            let b = Block(code: code)
            if let c = b.code { #expect(Block(code: c) == b, "block code \(code)") }
        }
        #expect(Block.plain.code == nil)

        // The empty line at the end keeps its block while the text ends in one.
        let item = Block(list: .bullet), ended = RichFormat(end: item)
        #expect(ended.fitted(to: "One\n").end == item && ended.fitted(to: "").end == item)
        #expect(ended.fitted(to: "One").end == nil && RichFormat(end: .plain).fitted(to: "One\n").isEmpty, "no empty line, or a plain one: nothing kept")
        #expect(RichFormat(end: Block(list: .bullet, level: 9)).fitted(to: "\n").end?.level == RichFormat.maxLevel)
        #expect(ended.adjusted(from: "One\n", to: "Once\n").end == item && ended.adjusted(from: "One\n", to: "One\nTwo").end == nil,
                "an edit above it keeps it; one at the end doesn't")
        #expect(try JSONDecoder().decode(RichFormat.self, from: JSONEncoder().encode(ended)) == ended)

        // Lines written above move the formatting with the text; typing inside a span grows it; a deleted span goes.
        let text = "See the plan.\nOne\nTwo"
        let g = RichFormat(spans: [span("plan", in: text, .bold)], blocks: [run("One", in: text, list), run("Two", in: text, list)])
        let above = "Thanks, Pat!\n\n" + text
        let moved = g.adjusted(from: text, to: above)
        #expect(moved.spans == [span("plan", in: above, .bold)] && moved.blocks == [run("One", in: above, list), run("Two", in: above, list)])
        let typed = "See the plXan.\nOne\nTwo"
        #expect(g.adjusted(from: text, to: typed).spans == [span("plXan", in: typed, .bold)])
        #expect(g.adjusted(from: text, to: "See the .\nOne\nTwo").spans.isEmpty)

        // A stored format without every field reads back.
        let decoded = try JSONDecoder().decode(RichFormat.self, from: Data(#"{"spans":[{"location":0,"length":2,"style":1}],"blocks":[{"location":0,"length":2,"block":{"list":"number"}}]}"#.utf8))
        #expect(decoded.spans.first?.style == .bold && decoded.blocks.first?.block == Block(list: .number))
        #expect(try JSONDecoder().decode(RichFormat.self, from: Data("{}".utf8)).isEmpty)
    }

    // MARK: The HTML part

    @Test func theHTMLPartWritesEachStyleAndBlock() {
        let body = "Hello world"
        for (style, tag) in InlineStyle.tags {
            #expect(formatted(body, RichFormat(spans: [span("world", in: body, style)])).html == "Hello <\(tag)>world</\(tag)>")
        }
        let mixed = RichFormat(spans: [RichFormat.Span(location: 0, length: 5, style: .bold), RichFormat.Span(location: 3, length: 5, style: .italic)])
        #expect(formatted(body, mixed).html == "<b>Hel</b><b><i>lo</i></b><i> wo</i>rld", "every element closed where it ends, none crossing another")
        #expect(formatted(body, RichFormat(spans: [RichFormat.Span(location: 0, length: 11, style: .all)])).html == "<b><i><u><s>Hello world</s></u></i></b>")
        let hostile = "a <script>alert(\"x\")</script> & b"
        #expect(formatted(hostile, RichFormat(spans: [RichFormat.Span(location: 0, length: (hostile as NSString).length, style: .bold)])).html
            == "<b>a &lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt; &amp; b</b>", "every text escaped, inside the styles too")

        let lines = "Intro\nOne\nTwo\nAfter"
        #expect(formatted(lines, RichFormat(blocks: [run("One", in: lines, Block(list: .number)), run("Two", in: lines, Block(list: .number))])).html
            == "Intro<br><ol><li>One</li><li>Two</li></ol>After")
        #expect(formatted(lines, RichFormat(blocks: [run("One", in: lines, Block(list: .bullet)), run("Two", in: lines, Block(list: .bullet))])).html
            == "Intro<br><ul><li>One</li><li>Two</li></ul>After")
        let spaced = "Intro\n\nOne\n\nAfter"
        #expect(formatted(spaced, RichFormat(blocks: [run("One", in: spaced, Block(list: .bullet))])).html == "Intro<br><br><ul><li>One</li></ul><br>After",
                "blank lines around a list stay blank lines")

        let tree = "A\nA1\nA2\nB"
        let nested = RichFormat(blocks: [run("A\n", in: tree, Block(list: .number)), run("A1", in: tree, Block(list: .bullet, level: 1)),
                                         run("A2", in: tree, Block(list: .bullet, level: 1)), run("B", in: tree, Block(list: .number))])
        #expect(formatted(tree, nested).html == "<ol><li>A<ul><li>A1</li><li>A2</li></ul></li><li>B</li></ol>", "a nested list inside the item before it")
        #expect(RichText.numbers(RichText.blocks(nested, in: tree)) == [1, nil, nil, 2], "the numbers the editor shows are the list's own")
        #expect(formatted("X", RichFormat(blocks: [RichFormat.Run(location: 0, length: 1, block: Block(list: .bullet, level: 2))])).html
            == "<ul><li style=\"list-style-type:none\"><ul><li style=\"list-style-type:none\"><ul><li>X</li></ul></li></ul></li></ul>",
            "an item deeper than the one before it by more than a level: items without a marker hold it")
        let back = "X\nY"
        #expect(formatted(back, RichFormat(blocks: [run("X", in: back, Block(list: .number, level: 1)), run("Y", in: back, Block(list: .number))])).html
            == "<ol><li style=\"list-style-type:none\"><ol><li>X</li></ol></li></ol><ol><li>Y</li></ol>")
        #expect(RichText.numbers([Block(list: .number, level: 1), Block(list: .number)]) == [1, 1])
        let kinds = "a\nb"
        #expect(formatted(kinds, RichFormat(blocks: [run("a", in: kinds, Block(list: .number)), run("b", in: kinds, Block(list: .bullet))])).html
            == "<ol><li>a</li></ol><ul><li>b</li></ul>", "another kind at the same level is another list")
        let empty = "a\n\nb"
        #expect(formatted(empty, RichFormat(blocks: [run("a", in: empty, Block(list: .bullet)), RichFormat.Run(location: 2, length: 1, block: Block(list: .bullet)),
                                                     run("b", in: empty, Block(list: .bullet))])).html == "<ul><li>a</li><li><br></li><li>b</li></ul>",
                "an empty item keeps its line")

        let quoted = "q1\nq2\nafter"
        #expect(formatted(quoted, RichFormat(blocks: [run("q1", in: quoted, Block(quote: true)), run("q2", in: quoted, Block(quote: true))])).html
            == "<blockquote style=\"\(RichText.quoteStyle)\">q1<br>q2<br></blockquote>after", "a quote with Gmail's bar and no class: never folded as history")
        let quotedList = "q\nitem"
        #expect(formatted(quotedList, RichFormat(blocks: [run("q", in: quotedList, Block(quote: true)), run("item", in: quotedList, Block(list: .number, quote: true))])).html
            == "<blockquote style=\"\(RichText.quoteStyle)\">q<br><ol><li>item</li></ol></blockquote>")
        let indented = "in\nout"
        #expect(formatted(indented, RichFormat(blocks: [run("in", in: indented, Block(level: 2))])).html == "<div style=\"margin-left:80px\">in<br></div>out")
    }

    @Test func linksAreWrittenOnlyToSafeAddresses() {
        let linked = "See the plan now"
        let plan = LinkSpan(location: 8, length: 4, url: "https://www.example.com/plan")
        #expect(formatted(linked, RichFormat(spans: [span("the plan", in: linked, .bold)]), links: [plan]).html
            == "See <b>the </b><a href=\"https://www.example.com/plan\"><b>plan</b></a> now", "the link around, its text bold inside")
        let quoteInURL = LinkSpan(location: 8, length: 4, url: "https://example.com/?q=a&b=\"x\"")
        #expect(!formatted(linked, RichFormat(), links: [quoteInURL]).html.contains("<a"), "an address with a quote is not a link")
        for bad in ["javascript:alert(1)", "data:text/html,hi", "file:///etc/passwd", "https://", "/relative", "mailto:", "mailto:@example.com"] {
            let out = formatted(linked, RichFormat(spans: [span("See", in: linked, .bold)]), links: [LinkSpan(location: 8, length: 4, url: bad)]).html
            #expect(!out.contains("<a") && !out.lowercased().contains("javascript"), "\(bad) is written as its text")
        }
        #expect(ComposeLink.url("example.com/plan") == "https://example.com/plan")
        #expect(ComposeLink.url("  <https://example.com/a>  ") == "https://example.com/a")
        #expect(ComposeLink.url("dana@example.test") == "mailto:dana@example.test")
        #expect(ComposeLink.url("MAILTO:dana@example.test") != nil)
        #expect(ComposeLink.url("https://exa mple.com") == nil)
        #expect(ComposeLink.url(String(repeating: "a", count: 3000) + ".com") == nil)
        let emoji = "A🎉B"
        let halves = formatted(emoji, RichFormat(spans: [RichFormat.Span(location: 0, length: 2, style: .bold)])).html
        #expect(!halves.contains("\u{FFFD}") && halves.contains("🎉"), "a span ending inside a character never splits it")
    }

    @Test func theHTMLPartHoldsOnlyTheAllowlist() {
        let text = "A\nA1\nq1\nq2\nafter\nSee the plan now <b>"
        let f = RichFormat(spans: [RichFormat.Span(location: 0, length: 30, style: .all)],
                           blocks: [RichFormat.Run(location: 0, length: 2, block: Block(list: .number, level: 3, quote: true)),
                                    RichFormat.Run(location: 5, length: 3, block: Block(quote: true)), run("after", in: text, Block(level: 2))])
        let html = MessageParts.make(body: text, format: f, links: [LinkSpan(location: 25, length: 4, url: "https://example.com/?a=1&b=2")]).html ?? ""
        #expect(allowlisted(html), "\(html)")
        #expect(html.contains("&lt;b&gt;"))

        // 2,000 overlapping spans from a stored draft are fitted and written in bounded time.
        var weird = RichFormat()
        for i in 0..<2000 { weird.spans.append(RichFormat.Span(location: i * 7 % 300, length: (i * 13) % 50, style: InlineStyle(rawValue: i % 16))) }
        let lorem = String(repeating: "lorem ipsum ", count: 30)
        let start = ContinuousClock.now
        let out = formatted(lorem, weird).html
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(allowlisted(out))
    }

    // MARK: The text part

    @Test func theTextPartShowsListsQuotesAndLinks() {
        let tree = "A\nA1\nA2\nB"
        let nested = RichFormat(blocks: [run("A\n", in: tree, Block(list: .number)), run("A1", in: tree, Block(list: .bullet, level: 1)),
                                         run("A2", in: tree, Block(list: .bullet, level: 1)), run("B", in: tree, Block(list: .number))])
        #expect(formatted(tree, nested).text == "1. A\n    - A1\n    - A2\n2. B")
        let quoted = "Quoted\n\nline\nafter"
        let q = RichFormat(blocks: [run("Quoted", in: quoted, Block(quote: true)), RichFormat.Run(location: 7, length: 1, block: Block(quote: true)),
                                    run("line", in: quoted, Block(list: .number, quote: true))])
        #expect(formatted(quoted, q).text == "> Quoted\n>\n> 1. line\nafter", "a quote's lines after \"> \" (an empty one as \">\"), its list too")
        let linked = "See the plan\nnext"
        let plan = LinkSpan(location: 8, length: 4, url: "https://www.example.com/plan")
        #expect(formatted(linked, RichFormat(blocks: [run("See", in: linked, Block(list: .bullet))]), links: [plan]).text
            == "- See the plan <https://www.example.com/plan>\nnext")
        let mail = "Write to Dana"
        #expect(formatted(mail, RichFormat(), links: [LinkSpan(location: 9, length: 4, url: "mailto:dana@example.test")]).text == "Write to Dana <dana@example.test>")
        #expect(formatted("in\nout", RichFormat(blocks: [RichFormat.Run(location: 0, length: 3, block: Block(level: 1))])).text == "    in\nout")
        #expect(formatted("Bold text", RichFormat(spans: [RichFormat.Span(location: 0, length: 4, style: .bold)])).text == "Bold text")
    }

    // MARK: The parts of a message

    @Test func aMessageWithoutFormattingIsTheTextAlone() {
        let body = "Plain words.\n\nOn Dec 6, 2026 at 7:45 AM, Dana wrote:\n> Two things.\n"
        #expect(MessageParts.make(body: body, format: nil, links: nil) == (body, nil))
        #expect(MessageParts.make(body: body, format: RichFormat(), links: []) == (body, nil))
        // Formatting only over the quote (a stale range) counts for nothing.
        #expect(MessageParts.make(body: body, format: RichFormat(spans: [span("Two", in: body, .bold)]), links: nil).html == nil)
    }

    @Test func aFormattedReplyQuotesAsGmailDoes() throws {
        let own = "Yes to <both>:\nShip it\nLoop in Dana"
        let quote = "\n\nOn Dec 6, 2026 at 7:45 AM, Dana <dana@example.test> wrote:\n> Two things.\n>\n> Dana & co\n"
        let f = RichFormat(spans: [span("both", in: own, .bold)], blocks: [run("Ship it", in: own, Block(list: .number)), run("Loop", in: own, Block(list: .bullet))])
        let parts = MessageParts.make(body: own + quote, format: f, links: nil)
        #expect(parts.text == "Yes to <both>:\n1. Ship it\n- Loop in Dana" + quote, "the text part with its marks, then the quote as written")
        let html = try #require(parts.html)
        #expect(html == "<div dir=\"ltr\" style=\"white-space:pre-wrap\">Yes to &lt;<b>both</b>&gt;:<br><ol><li>Ship it</li></ol><ul><li>Loop in Dana</li></ul></div><br>"
            + "<div class=\"gmail_quote\"><div dir=\"ltr\" class=\"gmail_attr\">On Dec 6, 2026 at 7:45 AM, Dana &lt;dana@example.test&gt; wrote:<br></div>"
            + "<blockquote class=\"gmail_quote\" style=\"\(RichText.quoteStyle)\">Two things.<br><br>Dana &amp; co</blockquote></div>")
        #expect(allowlisted(html))
    }

    // MARK: Lists, quotes and indentation

    @Test func theListRules() {
        #expect(ListRules.autoformat("1. ") == .number && ListRules.autoformat("1) ") == .number && ListRules.autoformat("- ") == .bullet && ListRules.autoformat("* ") == .bullet)
        #expect(ListRules.autoformat("2. ") == nil && ListRules.autoformat("-") == nil && ListRules.autoformat("a- ") == nil)
        let plain = Block(), item = Block(list: .number), deep = Block(list: .bullet, level: 2)
        #expect(ListRules.toggled([plain, plain], .number) == [item, item] && ListRules.toggled([item, item], .number) == [plain, plain])
        #expect(ListRules.toggled([item, plain], .number) == [item, item] && ListRules.toggled([deep], .number) == [Block(list: .number, level: 2)])
        #expect(ListRules.quoteToggled([plain, Block(quote: true)]) == [Block(quote: true), Block(quote: true)] && ListRules.quoteToggled([Block(quote: true)]) == [plain])
        #expect(ListRules.indented([item, deep], by: 1) == [Block(list: .number, level: 1), Block(list: .bullet, level: 3)])
        #expect(ListRules.indented([item, deep], by: -1) == [plain, Block(list: .bullet, level: 1)])
        #expect(ListRules.indented([Block(list: .bullet, level: RichFormat.maxLevel)], by: 1) == [Block(list: .bullet, level: RichFormat.maxLevel)])
        #expect(ListRules.afterReturnOnEmpty(item) == plain && ListRules.afterReturnOnEmpty(deep) == Block(list: .bullet, level: 1))
        #expect(ListRules.afterReturnOnEmpty(Block(quote: true)) == plain && ListRules.afterReturnOnEmpty(Block(level: 1)) == nil && ListRules.afterReturnOnEmpty(plain) == nil)
        #expect(ListRules.afterBackspaceAtStart(Block(list: .number, level: 1, quote: true)) == Block(level: 1, quote: true))
        #expect(ListRules.afterBackspaceAtStart(Block(level: 1)) == plain && ListRules.afterBackspaceAtStart(Block(quote: true)) == plain && ListRules.afterBackspaceAtStart(plain) == nil)
        #expect(PastedText.plain("a\r\nb\rc\u{2028}d\u{0}e\u{FFFC}f\u{7}\tg") == "a\nb\nc\nde" + "f\tg")
    }

    // MARK: Drafts and sends keep it

    @Test func aDraftKeepsItsFormatting() throws {
        var d = Draft(body: "Bold words\nItem one\nItem two")
        d.format = RichFormat(spans: [span("Bold", in: d.body, .bold)], blocks: [run("Item one", in: d.body, Block(list: .number)), run("Item two", in: d.body, Block(list: .number, level: 1))])
        d.links = [LinkSpan(location: 5, length: 5, url: "https://example.com/w")]
        let back = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(d))
        #expect(back == d)
        var old = d
        old.format = nil
        old.links = nil
        let earlier = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(old))
        #expect(earlier.format == nil && earlier.links == nil, "an earlier build's draft has none")
        var plain = old
        plain.format = RichFormat()
        plain.links = []
        #expect(plain.sameContent(as: old), "an empty format is no change")
        #expect(!d.sameContent(as: old), "formatting is a change")
    }

    @Test @MainActor func aFormattedSendCarriesBothParts() async throws {
        let server = FakeJMAPServer()
        let dir = URL.temporaryDirectory.appending(path: "courier-format-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.requestSync()
        await ctx.waitForSync()
        var d = Draft(to: [EmailAddress(email: "sam@example.test")], subject: "Plans", body: "Two things:\nShip it\nLoop in Dana")
        d.format = RichFormat(spans: [span("things", in: d.body, .bold)], blocks: [run("Ship it", in: d.body, Block(list: .number)), run("Loop", in: d.body, Block(list: .number))])
        d.links = [LinkSpan(location: (d.body as NSString).range(of: "Dana").location, length: 4, url: "mailto:dana@example.test")]
        try await ctx.saveDraftLocally(d)
        let intent = try await ctx.send(draftId: d.id)
        let sent = try #require(server.with { $0.createArgs[intent.emailId] })
        #expect(sent["textBody"] == [["partId": "body", "type": "text/plain"]])
        #expect(sent["htmlBody"] == [["partId": "html", "type": "text/html"]])
        #expect(sent["bodyValues"]?["body"]?["value"]?.string == "Two things:\n1. Ship it\n2. Loop in Dana <dana@example.test>")
        let html = try #require(sent["bodyValues"]?["html"]?["value"]?.string)
        #expect(html == "<div dir=\"ltr\" style=\"white-space:pre-wrap\">Two <b>things</b>:<br><ol><li>Ship it</li><li>Loop in <a href=\"mailto:dana@example.test\">Dana</a></li></ol></div>")
        #expect(server.with { $0.emails[intent.emailId]?.body } == "Two things:\n1. Ship it\n2. Loop in Dana <dana@example.test>")

        // A plain draft sends the text alone, as before.
        let p = Draft(to: [EmailAddress(email: "sam@example.test")], subject: "Plain", body: "Just text")
        try await ctx.saveDraftLocally(p)
        let plain = try await ctx.send(draftId: p.id)
        let args = try #require(server.with { $0.createArgs[plain.emailId] })
        #expect(args["htmlBody"] == nil)
        #expect(args["bodyValues"] == ["body": ["value": "Just text"]])
        await ctx.stop()
    }
}
