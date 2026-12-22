#if os(macOS)
import AppKit
import Foundation
import Testing
@testable import MailCore
@testable import MailUI

// The Mac composer's editor (RichEditing.swift, RichTextViewMac.swift): styles, the format keys, undo, lists as you type,
// paste, and the margin's markers. Ported from the work app's `Tests/FormatTests.swift` (ADR-0001).

/// A bare editor in a window of its own (never shown), with an undo manager that groups as each key's event would.
@MainActor final class Bench {
    let view = RichTextView.make()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
    let undo = UndoManager()

    init(_ text: String = "", _ format: RichFormat = RichFormat(), links: [LinkSpan] = []) {
        undo.groupsByEvent = false
        view.ownUndoManager = undo
        view.frame = NSRect(x: 0, y: 0, width: 480, height: 300)
        window.contentView = view
        window.makeFirstResponder(view)
        view.load(text, format: format, links: links)
    }

    /// One key's worth of work: its own step of the undo.
    func step(_ work: (RichTextView) -> Void) {
        undo.beginUndoGrouping()
        work(view)
        undo.endUndoGrouping()
    }

    func type(_ s: String) { step { $0.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) } }
    func select(_ s: String) { view.setSelectedRange((view.string as NSString).range(of: s)) }
    func caret(_ at: Int) { view.setSelectedRange(NSRange(location: at, length: 0)) }
    var format: RichFormat { view.format }
    var text: String { view.string }
    func block(_ s: String) -> Block { view.block(of: view.paragraph(at: (view.string as NSString).range(of: s).location)) }
    var endBlock: Block { view.block(of: view.paragraph(at: (view.string as NSString).length)) }

    func key(_ chars: String, _ code: UInt16, _ m: NSEvent.ModifierFlags) -> Bool {
        guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: m, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                       characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { return false }
        var taken = false
        step { taken = $0.takeFormatKey(e) }
        return taken
    }
}

@Suite @MainActor struct RichEditorTests {
    @Test func theFormatKeys() {
        func key(_ chars: String, _ code: UInt16, _ m: NSEvent.ModifierFlags) -> FormatCommand? { FormatKeys.command(ignoringModifiers: chars, keyCode: code, modifiers: m) }
        let cmd: NSEvent.ModifierFlags = .command, shift: NSEvent.ModifierFlags = [.command, .shift]
        #expect(key("b", 11, cmd) == .style(.bold) && key("i", 34, cmd) == .style(.italic) && key("u", 32, cmd) == .style(.underline) && key("X", 7, shift) == .style(.strike))
        #expect(key("&", 26, shift) == .list(.number) && key("*", 28, shift) == .list(.bullet) && key("(", 25, shift) == .quote, "⌘⇧7, ⌘⇧8, ⌘⇧9 on a US keyboard")
        #expect(key("/", 26, shift) == .list(.number) && key("(", 28, shift) == .list(.bullet) && key(")", 25, shift) == .quote, "the same keys where they type other characters")
        #expect(key("]", 30, cmd) == .indent && key("[", 33, cmd) == .outdent && key("\\", 42, cmd) == .clear && key("k", 40, cmd) == .link)
        #expect(key("b", 11, [.command, .capsLock]) == .style(.bold), "Caps Lock changes nothing")
        // The app's own keys and the system's stay theirs.
        let theirs: [(String, UInt16, NSEvent.ModifierFlags)] = [("v", 9, cmd), ("\r", 36, cmd), ("\r", 36, shift), ("z", 6, cmd), ("z", 6, shift), ("c", 8, cmd),
                                                                  ("x", 7, cmd), ("a", 0, cmd), ("n", 45, cmd), ("r", 15, cmd), ("e", 14, cmd), ("U", 32, shift),
                                                                  ("F", 3, shift), ("R", 15, shift), ("b", 11, [.command, .option]), ("b", 11, [.command, .control]), ("b", 11, [])]
        #expect(theirs.allSatisfy { key($0.0, $0.1, $0.2) == nil })
    }

    @Test func stylesOverTheSelectionAndForTyping() {
        let b = Bench()
        b.type("Hello world")
        b.select("world")
        b.step { $0.run(.style(.bold)) }
        #expect(b.format.spans == [RichFormat.Span(location: 6, length: 5, style: .bold)])
        #expect((b.view.richStorage.attribute(.font, at: 7, effectiveRange: nil) as? NSFont) == RichStorage.font(.bold))
        #expect(b.view.formatState.styles == .bold, "the bar's B shows on")
        b.step { $0.run(.style(.italic)) }
        b.select("Hello wor")
        b.step { $0.run(.style(.underline)) }
        #expect(b.format.fitted(to: b.text).spans == [RichFormat.Span(location: 0, length: 6, style: .underline), RichFormat.Span(location: 6, length: 3, style: [.bold, .italic, .underline]),
                                                      RichFormat.Span(location: 9, length: 2, style: [.bold, .italic])])
        b.select("world")
        b.step { $0.run(.style(.bold)) }
        #expect(b.format.spans.allSatisfy { !$0.style.contains(.bold) }, "⌘B over text all bold takes it away")
        b.undo.undo()
        #expect(b.format.spans.contains { $0.style.contains(.bold) }, "⌘Z puts it back: each format change is one step (\(b.undo.redoActionName))")
        b.select("Hello world")
        b.step { $0.run(.clear) }
        #expect(b.format.isEmpty && b.view.richStorage.attribute(.underlineStyle, at: 2, effectiveRange: nil) == nil)

        let t = Bench()
        t.type("Plain ")
        t.step { $0.run(.style(.bold)) }
        t.type("bold")
        t.step { $0.run(.style(.bold)) }
        t.type(" plain")
        #expect(t.format.spans == [RichFormat.Span(location: 6, length: 4, style: .bold)] && t.text == "Plain bold plain", "with nothing selected: for what is typed next")
    }

    @Test func theKeysReachTheEditor() {
        let k = Bench("Some text here")
        k.select("text")
        #expect(k.key("b", 11, .command) && k.key("i", 34, .command) && k.key("u", 32, .command) && k.key("X", 7, [.command, .shift]))
        #expect(k.format.spans == [RichFormat.Span(location: 5, length: 4, style: .all)])
        #expect(!k.key("v", 9, .command) && !k.key("\r", 36, .command), "⌘V and ⌘↩ stay the app's")
        k.caret(0)
        #expect(k.key("&", 26, [.command, .shift]) && k.block("Some") == Block(list: .number))
        #expect(k.key("]", 30, .command) && k.block("Some") == Block(list: .number, level: 1))
        #expect(k.key("[", 33, .command) && k.key("*", 28, [.command, .shift]) && k.block("Some") == Block(list: .bullet))
        #expect(k.key("(", 25, [.command, .shift]) && k.block("Some") == Block(list: .bullet, quote: true))
        var asked = false
        k.view.linkCommand = { asked = true }
        #expect(k.key("k", 40, .command) && asked, "⌘K asks the composer for the address")
        k.view.isEditable = false
        #expect(k.key("b", 11, .command) && k.format.spans.count == 1, "while sending, the keys change nothing")
        k.view.isEditable = true
        k.window.makeFirstResponder(nil)
        #expect(!k.key("b", 11, .command), "none while the text does not have the keyboard")

        // AppKit's own formatting is off: the text can only carry what is sent.
        let a = Bench("Text")
        a.select("Text")
        a.view.changeFont(NSFontManager.shared)
        a.view.alignCenter(nil)
        let center = NSMenuItem(title: "Center", action: #selector(NSTextView.alignCenter(_:)), keyEquivalent: "")
        #expect(a.format.isEmpty && (a.view.richStorage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.alignment != .center)
        #expect(!a.view.validateUserInterfaceItem(center) && !a.view.isAutomaticLinkDetectionEnabled && !a.view.importsGraphics)
    }

    @Test func aDraftsFormattingGoesInAndReadsBack() {
        let given = "Intro\nOne\nTwo\nquoted"
        let f = RichFormat(spans: [span("Intro", in: given, .bold)], blocks: [run("One", in: given, Block(list: .number)), run("Two", in: given, Block(list: .bullet, level: 1)),
                                                                             run("quoted", in: given, Block(quote: true))])
        let links = [LinkSpan(location: 6, length: 3, url: "https://example.com/1")]
        let b = Bench(given, f, links: links)
        #expect(b.format == f.fitted(to: given) && b.text == given && b.view.links == links)
        #expect(b.undo.canUndo == false, "loading a draft is no step of the undo")
    }

    @Test func listsAsYouType() {
        let b = Bench()
        b.type("1.")
        b.type(" ")
        #expect(b.text == "" && b.endBlock == Block(list: .number), "\"1. \" at a line's start makes it an item; the marks go")
        b.type("First")
        b.step { $0.insertNewline(nil) }
        b.type("Second")
        #expect(b.text == "First\nSecond" && b.block("First") == Block(list: .number) && b.block("Second") == Block(list: .number))
        b.step { $0.insertTab(nil) }
        #expect(b.block("Second") == Block(list: .number, level: 1) && b.text == "First\nSecond", "Tab nests it; no tab typed")
        b.step { $0.insertBacktab(nil) }
        #expect(b.block("Second") == Block(list: .number))
        b.step { $0.insertNewline(nil) }
        #expect(b.endBlock == Block(list: .number) && b.text == "First\nSecond\n")
        b.step { $0.insertNewline(nil) }
        #expect(b.text == "First\nSecond\n" && b.endBlock == .plain, "Return on the empty item ends the list; no line added")
        b.type("After")
        #expect(b.block("After") == .plain && b.format.blocks.count == 2)
        b.step { $0.insertTab(nil) }
        #expect(b.text.hasSuffix("After\t"), "outside a list Tab types a tab")

        // The keys as the app gets them: each its own event, the undo grouped by event (as the window's is), typing coalesced.
        let undo = Bench()
        undo.undo.groupsByEvent = true
        for k in ["-", " "] {
            undo.view.insertText(k, replacementRange: NSRange(location: NSNotFound, length: 0))
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        #expect(undo.endBlock == Block(list: .bullet))
        undo.undo.undo()
        #expect(undo.text == "- " && undo.endBlock == .plain, "⌘Z right after it gives back \"- \" as typed (\(undo.text.debugDescription))")
        let mid = Bench("See: 1. not a list")
        mid.caret(8)
        mid.type(" ")
        #expect(mid.format.isEmpty, "\"1. \" anywhere but a line's start is text")

        let s = Bench("One two", RichFormat(blocks: [RichFormat.Run(location: 0, length: 7, block: Block(list: .bullet))]))
        s.caret(3)
        s.step { $0.insertNewline(nil) }
        #expect(s.text == "One\n two" && s.block("One") == Block(list: .bullet) && s.block(" two") == Block(list: .bullet), "Return inside an item cuts it in two")
        s.caret(4)
        s.step { $0.deleteBackward(nil) }
        #expect(s.text == "One\n two" && s.block(" two") == .plain, "⌫ at an item's start takes its marker first")
        s.step { $0.deleteBackward(nil) }
        #expect(s.text == "One two", "⌫ again joins it to the line before")
        let start = Bench("Item", RichFormat(blocks: [RichFormat.Run(location: 0, length: 4, block: Block(list: .number))]))
        start.caret(0)
        start.type("New ")
        #expect(start.block("New") == Block(list: .number) && start.format.blocks.count == 1)

        let many = Bench("a\nb\nc")
        many.view.setSelectedRange(NSRange(location: 0, length: 5))
        many.step { $0.run(.list(.number)) }
        #expect(["a", "b", "c"].allSatisfy { many.block($0) == Block(list: .number) })
        many.step { $0.run(.list(.number)) }
        #expect(many.format.blocks.isEmpty)
        many.step { $0.run(.quote) }
        #expect(["a", "b", "c"].allSatisfy { many.block($0) == Block(quote: true) } && many.view.formatState.quote)
        many.caret(5)
        many.step { $0.insertNewline(nil) }
        many.step { $0.insertNewline(nil) }
        #expect(many.endBlock == .plain && many.text == "a\nb\nc\n", "Return on an empty quote line ends the quote")
    }

    // The keyboard's own edits, as the iPhone's makes them: UIKit's typing attributes don't keep a line's block.
    @Test func theLinesBlockOutlivesTheKeyboard() {
        let item = Block(list: .bullet), given = "Woodn and more\nAfter"
        let b = Bench(given, RichFormat(blocks: [run("Woodn and more", in: given, item)]))
        b.select("After")
        b.step { $0.insertText("not", replacementRange: NSRange(location: 0, length: 5)) }
        #expect(b.text == "not and more\nAfter" && b.block("not and") == item && b.block("After") == .plain,
                "a rewrite of a line's first word (autocorrect) keeps the line's item")

        // The empty line at the end has no character to carry its block: moving the caret away and back keeps it.
        func away(_ x: Bench, _ typing: Block) {
            x.view.typingAttributes = RichStorage.attributes([], typing)
            x.caret(0)
            x.caret((x.text as NSString).length)
        }
        let ret = Bench("One", RichFormat(blocks: [run("One", in: "One", item)]))
        ret.caret(3)
        ret.step { $0.insertNewline(nil) }
        away(ret, .plain)
        ret.type("Two")
        #expect(ret.block("Two") == item, "Return at the end of an item makes an item")
        ret.step { $0.insertNewline(nil) }
        ret.step { $0.insertNewline(nil) }
        away(ret, item)
        ret.type("Three")
        #expect(ret.block("Three") == .plain, "Return on the empty item ended the list")

        let emptied = Bench("One\nTwo", RichFormat(blocks: [run("One\n", in: "One\nTwo", item)]))
        emptied.caret(7)
        for _ in 0..<3 { emptied.step { $0.deleteBackward(nil) } }
        away(emptied, item)
        emptied.type("Four")
        #expect(emptied.text == "One\nFour" && emptied.block("Four") == .plain, "a plain last line emptied stays plain")

        // A draft keeps the empty last line's block, and an edit above it doesn't change it.
        let list = "Plain\nOne\n", listed = RichFormat(blocks: [run("One\n", in: list, item)])
        let ended = Bench(list, listed)
        away(ended, item)
        ended.type("Two")
        #expect(ended.block("Two") == .plain, "a draft's empty last line kept nothing for it: plain, though the line before is an item")
        let open = Bench(list, RichFormat(blocks: listed.blocks, end: item))
        open.caret(2)
        open.type("ai")
        open.caret((open.text as NSString).length)
        open.type("Two")
        #expect(open.text == "Plaiain\nOne\nTwo" && open.block("Two") == item, "kept as an item, through an edit above it")

        let round = Bench("One", RichFormat(blocks: [run("One", in: "One", item)]))
        round.caret(3)
        round.step { $0.insertNewline(nil) }
        #expect(round.format.end == item && Bench(round.text, round.format).view.endBlock == item, "Return at the end of an item: the draft keeps the empty item")
        round.step { $0.insertNewline(nil) }
        #expect(round.format.end == nil && Bench(round.text, round.format).view.endBlock == .plain, "Return again ends the list, after reopening too")
        let edited = Bench("Two\nThanks", RichFormat(blocks: [run("Two\n", in: "Two\nThanks", item)]))
        edited.caret(10)
        for _ in 0..<6 { edited.step { $0.deleteBackward(nil) } }
        edited.caret(0)
        edited.type("A ")
        #expect(edited.text == "A Two\n" && edited.format.end == nil && Bench(edited.text, edited.format).view.endBlock == .plain,
                "a plain last line emptied stays plain through an edit above it and reopening")
    }

    @Test func linksAndPaste() {
        let b = Bench("See the plan now")
        b.select("plan")
        b.step { $0.applyLink("https://example.com/plan", text: nil) }
        #expect(b.view.links == [LinkSpan(location: 8, length: 4, url: "https://example.com/plan")] && b.view.formatState.link)
        #expect((b.view.richStorage.attribute(.foregroundColor, at: 9, effectiveRange: nil) as? NSColor) == EditorLook.accent)
        b.caret(16)
        b.type(" more")
        #expect(b.view.links.count == 1 && b.view.links[0].length == 4, "typing after a link never extends it")
        b.caret(10)
        #expect(b.view.selectedLink?.url == "https://example.com/plan", "the caret in a link finds it")
        b.step { $0.applyLink("https://example.com/other", text: nil) }
        #expect(b.view.links == [LinkSpan(location: 8, length: 4, url: "https://example.com/other")], "⌘K in a link edits it")
        b.step { $0.applyLink(nil, text: nil) }
        #expect(b.view.links.isEmpty, "Remove takes it off")
        b.caret(0)
        b.step { $0.applyLink("https://example.com/new", text: "Read this") }
        #expect(b.text.hasPrefix("Read this") && b.view.links == [LinkSpan(location: 0, length: 9, url: "https://example.com/new")], "with nothing selected the text is written as a link")

        let p = Bench("Item: ", RichFormat(blocks: [RichFormat.Run(location: 0, length: 6, block: Block(list: .number))]))
        p.caret(6)
        p.step { $0.pasteText("line one\r\nline two") }
        #expect(p.text == "Item: line one\nline two" && p.block("Item") == Block(list: .number) && p.block("line two") == Block(list: .number),
                "pasted lines in an item are items, as typing them would make")
        p.select("line one")
        p.step { $0.pasteText("https://example.com/p") }
        #expect(p.text == "Item: line one\nline two" && p.view.links == [LinkSpan(location: 6, length: 8, url: "https://example.com/p")], "an address pasted over text makes a link")
        p.select("two")
        p.step { $0.pasteText("javascript:alert(1)") }
        #expect(p.text.hasSuffix("line javascript:alert(1)") && p.view.links.count == 1, "anything else pastes as text")
        p.undo.undo()
        #expect(p.text.hasSuffix("line two"), "a paste is one step of the undo")
        #expect(p.view.readablePasteboardTypes == [.fileURL, .png, .tiff, .rtf, .html, .string, .URL],
                "supports plain text, links, safe rich text, pasted images, and copied files")
    }

    /// Pasting an address over selected text links the text and keeps it, whatever form the address is copied in.
    @Test func anAddressPastedOverTextLinksIt() {
        let pb = NSPasteboard(name: NSPasteboard.Name("courier-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        func paste(_ b: Bench, text: String?, url: String?) {
            pb.clearContents()
            if let url { pb.setString(url, forType: .URL) }
            if let text { pb.setString(text, forType: .string) }
            b.step { _ = $0.readSelection(from: pb) }
        }
        let shapes: [(text: String?, url: String?, link: String, why: String)] = [
            ("https://example.com/a", nil, "https://example.com/a", "copied as text"),
            ("https://example.com/a\n", nil, "https://example.com/a", "with the line's end copied too"),
            (nil, "https://example.com/a", "https://example.com/a", "a link alone, as a share sheet copies it"),
            ("Example page", "https://example.com/a", "https://example.com/a", "a link with its page's title as the text"),
            ("www.example.com/a", nil, "https://www.example.com/a", "a www. host with no scheme"),
            ("mailto:dana@example.test", nil, "mailto:dana@example.test", "a mail address"),
        ]
        for s in shapes {
            let b = Bench("Read the plan today")
            b.select("the plan")
            paste(b, text: s.text, url: s.url)
            #expect(b.text == "Read the plan today" && b.view.links == [LinkSpan(location: 5, length: 8, url: s.link)], "\(s.why): the text stays, linked")
        }
        for text in ["e.g.", "notes.txt", "dana@example.test", "javascript:alert(1)"] {
            let b = Bench("Read the plan today")
            b.select("plan")
            paste(b, text: text, url: nil)
            #expect(b.text == "Read the \(text) today" && b.view.links.isEmpty, "\(text) is not a pasted address: it replaces the text")
        }
        let b = Bench("Read ")
        b.caret(5)
        paste(b, text: nil, url: "https://example.com/a")
        #expect(b.text == "Read https://example.com/a" && b.view.links.isEmpty, "with nothing selected, a link alone pastes as its address")
    }

    @Test func theMarginDrawsMarkersNeverText() throws {
        let gap = String(repeating: " ", count: 24)
        let body = gap + "Plain\nItem line\nQuoted line"
        let b = Bench(body, RichFormat(blocks: [run("Item line", in: body, Block(list: .number)), run("Quoted", in: body, Block(quote: true))]))
        let layout = try #require(b.view.layoutManager), container = try #require(b.view.textContainer)
        layout.ensureLayout(for: container)
        let rep = try #require(b.view.bitmapImageRepForCachingDisplay(in: b.view.bounds))
        b.view.cacheDisplay(in: b.view.bounds, to: rep)
        func inked(_ y: ClosedRange<CGFloat>, x: ClosedRange<CGFloat>) -> Int {
            var n = 0
            let sx = CGFloat(rep.pixelsWide) / rep.size.width, sy = CGFloat(rep.pixelsHigh) / rep.size.height
            for py in stride(from: y.lowerBound, through: y.upperBound, by: 1) {
                for px in stride(from: x.lowerBound, through: x.upperBound, by: 1) {
                    if let c = rep.colorAt(x: Int(px * sx), y: Int(py * sy)), c.alphaComponent > 0.1 { n += 1 }
                }
            }
            return n
        }
        let line = EditorLook.lineHeight
        let plain = inked(2...(line - 2), x: 2...24), item = inked((line + 2)...(2 * line - 2), x: 2...25), bar = inked((2 * line + 2)...(3 * line - 2), x: 0...5)
        #expect(plain == 0 && item > 0 && bar > 0 && b.text == body, "an item's number and a quote's bar are drawn in the margin, none of it text (\(plain), \(item), \(bar))")
    }

    @Test func linesKeepOneHeight() throws {
        let b = Bench("Plain line\nA line with 😀 in it\nBold line")
        b.select("Bold line")
        b.step { $0.run(.style(.bold)) }
        let layout = try #require(b.view.layoutManager), container = try #require(b.view.textContainer)
        layout.ensureLayout(for: container)
        var heights: [CGFloat] = []
        layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) { rect, _, _, _, _ in heights.append(rect.height) }
        #expect(heights.count == 3 && heights.allSatisfy { abs($0 - EditorLook.lineHeight) < 0.01 }, "\(heights)")
        #expect((b.view.richStorage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize == EditorLook.size)
    }
}
#endif
