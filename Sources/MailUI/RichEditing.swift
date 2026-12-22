import MailCore
import SwiftUI
#if os(macOS)
import AppKit
typealias PlatformFont = NSFont
typealias PlatformColor = NSColor
#else
import UIKit
typealias PlatformFont = UIFont
typealias PlatformColor = UIColor
#endif

// The composer's formatting while an editor is open (design.md "Composing"): kept as text attributes, drawn as a mail
// client draws it (list markers and the quote bar in the margin, never characters of the text, so what the text holds
// is what goes out), and read back as `RichFormat` and `LinkSpan`s after every change. Shared by the Mac's AppKit
// editor and the iPhone's UIKit one, which both use TextKit 1 for `RichLayoutManager`.
//
// Ported from the work app's `Sources/Editor.swift` (ADR-0001).

extension NSAttributedString.Key {
    /// The inline styles of a character (`InlineStyle.rawValue`); its font and lines follow from them.
    static let courierInline = NSAttributedString.Key("CourierInline")
    /// The block of a paragraph (`Block.code`), on every character of it; its indentation follows from it.
    static let courierBlock = NSAttributedString.Key("CourierBlock")
    /// Where a link goes. Not `.link`, which the text views would open on a click.
    static let courierLink = NSAttributedString.Key("CourierLink")
}

/// How the composer's text looks on screen, and only there: none of it is read back, so none of it is sent.
enum EditorLook {
    #if os(macOS)
    static let size: CGFloat = 15
    static let lineHeight: CGFloat = 23
    #else
    /// How much the iPhone's text size setting grows body text. The composer sets it as it opens.
    nonisolated(unsafe) static var scale: CGFloat = 1
    static var size: CGFloat { 17 * scale }
    static var lineHeight: CGFloat { (25 * scale).rounded() }
    #endif
    /// Where a level's text starts: a list's marker ends `markerGap` before it, in the `step` a level takes; a quote's
    /// text after its bar, in `quoteInset`.
    static let step: CGFloat = 26, markerGap: CGFloat = 8, quoteInset: CGFloat = 16

    static var text: PlatformColor { platform(Theme.ink) }
    static var accent: PlatformColor { platform(Theme.accent) }
    static var quoteBar: PlatformColor { platform(Theme.chipEdge) }

    static func platform(_ c: Color) -> PlatformColor {
        #if os(macOS)
        NSColor(c)
        #else
        UIColor(c)
        #endif
    }
}

/// The editor's text attributes for the formatting, and the formatting read back from them.
enum RichStorage {
    /// The four fonts: regular, bold, italic, bold italic (`InlineStyle` bits 1 and 2). (`UIFont` is `Sendable`,
    /// `NSFont` is not.)
    #if os(macOS)
    nonisolated(unsafe) static let fonts = makeFonts()
    /// Every block's paragraph style, by its code (plain: 0): the fixed line and the indentation.
    nonisolated(unsafe) static let paragraphStyles = makeParagraphStyles()
    #else
    static var fonts: [PlatformFont] { look.fonts }
    static var paragraphStyles: [NSParagraphStyle] { look.styles }

    /// The fonts and paragraph styles at a text size, made again when the composer opens at another
    /// (`EditorLook.scale`).
    nonisolated(unsafe) private static var made: (scale: CGFloat, fonts: [PlatformFont], styles: [NSParagraphStyle])?
    private static var look: (scale: CGFloat, fonts: [PlatformFont], styles: [NSParagraphStyle]) {
        if let made, made.scale == EditorLook.scale { return made }
        let look = (scale: EditorLook.scale, fonts: makeFonts(), styles: makeParagraphStyles())
        made = look
        return look
    }
    #endif

    private static func makeFonts() -> [PlatformFont] { (0..<4).map { k in
        let base = PlatformFont.systemFont(ofSize: EditorLook.size, weight: k & 1 != 0 ? .bold : .regular)
        guard k & 2 != 0 else { return base }
        #if os(macOS)
        return NSFont(descriptor: base.fontDescriptor.withSymbolicTraits(base.fontDescriptor.symbolicTraits.union(.italic)), size: EditorLook.size) ?? base
        #else
        return base.fontDescriptor.withSymbolicTraits(base.fontDescriptor.symbolicTraits.union(.traitItalic))
            .map { UIFont(descriptor: $0, size: EditorLook.size) } ?? base
        #endif
    } }

    static func font(_ s: InlineStyle) -> PlatformFont { fonts[s.rawValue & 3] }

    static func indent(_ b: Block) -> CGFloat {
        (b.quote ? EditorLook.quoteInset : 0) + CGFloat(min(max(b.level, 0), RichFormat.maxLevel) + (b.list == nil ? 0 : 1)) * EditorLook.step
    }

    private static func makeParagraphStyles() -> [NSParagraphStyle] { (0..<128).map { code in
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = EditorLook.lineHeight
        p.maximumLineHeight = EditorLook.lineHeight
        let i = indent(Block(code: code))
        p.firstLineHeadIndent = i
        p.headIndent = i
        return p
    } }

    static func paragraphStyle(_ b: Block) -> NSParagraphStyle { paragraphStyles[b.code ?? 0] }

    /// Everything a character with these styles in a paragraph of this block carries.
    static func attributes(_ s: InlineStyle, _ b: Block) -> [NSAttributedString.Key: Any] {
        var a: [NSAttributedString.Key: Any] = [.font: font(s), .foregroundColor: EditorLook.text, .paragraphStyle: paragraphStyle(b)]
        if s.contains(.underline) { a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if s.contains(.strike) { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if !s.intersection(.all).isEmpty { a[.courierInline] = s.intersection(.all).rawValue }
        if let code = b.code { a[.courierBlock] = code }
        return a
    }

    static func inline(_ a: [NSAttributedString.Key: Any]) -> InlineStyle {
        InlineStyle(rawValue: ((a[.courierInline] as? NSNumber)?.intValue ?? 0) & InlineStyle.all.rawValue)
    }

    static func block(_ a: [NSAttributedString.Key: Any]) -> Block { (a[.courierBlock] as? NSNumber).map { Block(code: $0.intValue) } ?? .plain }

    /// The inline styles of a range: the attribute and the font and lines it draws.
    static func setInline(_ s: InlineStyle, in storage: NSTextStorage, range: NSRange) {
        let s = s.intersection(.all)
        if s.isEmpty { storage.removeAttribute(.courierInline, range: range) } else { storage.addAttribute(.courierInline, value: s.rawValue, range: range) }
        storage.addAttribute(.font, value: font(s), range: range)
        if s.contains(.underline) {
            storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        } else {
            storage.removeAttribute(.underlineStyle, range: range)
        }
        if s.contains(.strike) {
            storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        } else {
            storage.removeAttribute(.strikethroughStyle, range: range)
        }
    }

    /// A paragraph's block: on every character of it, with its indentation.
    static func setBlock(_ b: Block, in storage: NSTextStorage, range: NSRange) {
        if let code = b.code { storage.addAttribute(.courierBlock, value: code, range: range) } else { storage.removeAttribute(.courierBlock, range: range) }
        storage.addAttribute(.paragraphStyle, value: paragraphStyle(b), range: range)
    }

    /// A link over a range (nil: none), drawn in the accent.
    static func setLink(_ url: String?, in storage: NSTextStorage, range: NSRange) {
        if let url {
            storage.addAttribute(.courierLink, value: url, range: range)
            storage.addAttribute(.foregroundColor, value: EditorLook.accent, range: range)
        } else {
            storage.removeAttribute(.courierLink, range: range)
            storage.addAttribute(.foregroundColor, value: EditorLook.text, range: range)
        }
    }

    /// `text` with `format` and `links` (fitted to it), as an editor holds it.
    static func attributed(_ text: String, _ format: RichFormat, _ links: [LinkSpan]) -> NSAttributedString {
        let s = NSTextStorage(string: text, attributes: attributes([], .plain))
        apply(format, links, to: s)
        return s
    }

    /// Sets `format` and `links` on `storage` (which holds their text), every other character plain.
    static func apply(_ format: RichFormat, _ links: [LinkSpan], to storage: NSTextStorage) {
        let f = format.fitted(to: storage.string), whole = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        setInline([], in: storage, range: whole)
        setBlock(.plain, in: storage, range: whole)
        setLink(nil, in: storage, range: whole)
        for s in f.spans { setInline(s.style, in: storage, range: s.range) }
        for r in f.blocks { setBlock(r.block, in: storage, range: r.range) }
        for l in LinkSpan.fitted(links, to: storage.string) { setLink(l.url, in: storage, range: l.range) }
        storage.endEditing()
    }

    /// Any character of `s` is in a paragraph with a block.
    static func hasBlocks(_ s: NSAttributedString) -> Bool {
        guard s.length > 0 else { return false }
        var none = NSRange()
        return s.attribute(.courierBlock, at: 0, longestEffectiveRange: &none, in: NSRange(location: 0, length: s.length)) != nil || none.length < s.length
    }

    /// The formatting `s` holds: its inline styles' runs, and each paragraph's block (its first character's).
    static func format(_ s: NSAttributedString) -> RichFormat {
        var f = RichFormat()
        let whole = NSRange(location: 0, length: s.length), text = s.string as NSString
        s.enumerateAttribute(.courierInline, in: whole) { v, r, _ in
            let st = InlineStyle(rawValue: ((v as? NSNumber)?.intValue ?? 0) & InlineStyle.all.rawValue)
            guard !st.isEmpty else { return }
            if let last = f.spans.last, last.location + last.length == r.location, last.style == st {
                f.spans[f.spans.count - 1].length += r.length
            } else {
                f.spans.append(RichFormat.Span(location: r.location, length: r.length, style: st))
            }
        }
        s.enumerateAttribute(.courierBlock, in: whole) { v, r, _ in
            guard let code = (v as? NSNumber)?.intValue else { return }
            let b = Block(code: code)
            guard !b.isPlain else { return }
            // The paragraphs whose first character is in this run.
            var at = r.location
            if at > 0, text.character(at: at - 1) != 10 { at = paragraphEnd(text, at) }
            while at < NSMaxRange(r) {
                let end = paragraphEnd(text, at)
                if let last = f.blocks.last, last.location + last.length > at { break }
                f.blocks.append(RichFormat.Run(location: at, length: end - at, block: b))
                at = end
            }
        }
        return f
    }

    /// The links `s` holds.
    static func links(_ s: NSAttributedString) -> [LinkSpan] {
        var out: [LinkSpan] = []
        s.enumerateAttribute(.courierLink, in: NSRange(location: 0, length: s.length)) { v, r, _ in
            guard let url = v as? String else { return }
            if let last = out.last, last.location + last.length == r.location, last.url == url {
                out[out.count - 1].length += r.length
            } else {
                out.append(LinkSpan(location: r.location, length: r.length, url: url))
            }
        }
        return out
    }

    /// Where the paragraph `i` is in ends: after its line feed, or at the end of the text.
    static func paragraphEnd(_ text: NSString, _ i: Int) -> Int {
        let n = text.length
        var e = min(max(i, 0), n)
        while e < n, text.character(at: e) != 10 { e += 1 }
        return e < n ? e + 1 : e
    }

    /// Where the paragraph `i` is in starts.
    static func paragraphStart(_ text: NSString, _ i: Int) -> Int {
        var a = min(max(i, 0), text.length)
        while a > 0, text.character(at: a - 1) != 10 { a -= 1 }
        return a
    }

    /// The paragraph at a character offset: from its first character through its line feed. At the end of a text that
    /// ends with a line feed (or is empty), the empty paragraph there.
    static func paragraph(_ text: NSString, at i: Int) -> NSRange {
        let n = text.length
        var a = min(max(i, 0), n), b = a
        while a > 0, text.character(at: a - 1) != 10 { a -= 1 }
        while b < n, text.character(at: b) != 10 { b += 1 }
        if b < n { b += 1 }
        return NSRange(location: a, length: b - a)
    }

    /// After an edit: every paragraph it touched has one block and that block's indentation, and every character edited
    /// draws its inline styles and link. A paragraph's block is its first character's, unless the edit replaced the start
    /// of a paragraph that goes on past it (autocorrect on a line's first word): then it is the block the rest still has.
    static func normalize(_ storage: NSTextStorage, editedRange range: NSRange) {
        guard storage.length > 0 else { return }
        let text = storage.string as NSString, end = min(NSMaxRange(range), storage.length)
        var at = min(range.location, storage.length)
        while true {
            let p = paragraph(text, at: at)
            if p.length > 0 {
                let kept = p.location == range.location && range.length > 0 && end < NSMaxRange(p) ? end : p.location
                let b = block(storage.attributes(at: kept, effectiveRange: nil))
                var same = NSRange(), style = NSRange()
                let code = storage.attribute(.courierBlock, at: p.location, longestEffectiveRange: &same, in: p) as? NSNumber
                let ps = storage.attribute(.paragraphStyle, at: p.location, longestEffectiveRange: &style, in: p) as? NSParagraphStyle
                if same != p || style != p || code?.intValue != b.code || ps != paragraphStyle(b) { setBlock(b, in: storage, range: p) }
            }
            if NSMaxRange(p) >= end || p.length == 0 { break }
            at = NSMaxRange(p)
        }
        let edited = NSRange(location: range.location, length: min(range.length, storage.length - range.location))
        guard edited.length > 0 else { return }
        storage.enumerateAttribute(.courierInline, in: edited) { v, sub, _ in
            let st = InlineStyle(rawValue: (v as? NSNumber)?.intValue ?? 0)
            let f = storage.attribute(.font, at: sub.location, effectiveRange: nil) as? PlatformFont
            if f != font(st) || (storage.attribute(.underlineStyle, at: sub.location, effectiveRange: nil) != nil) != st.contains(.underline)
                || (storage.attribute(.strikethroughStyle, at: sub.location, effectiveRange: nil) != nil) != st.contains(.strike) {
                setInline(st, in: storage, range: sub)
            }
        }
        storage.enumerateAttribute(.courierLink, in: edited) { v, sub, _ in
            let color = storage.attribute(.foregroundColor, at: sub.location, effectiveRange: nil) as? PlatformColor
            let wanted = v == nil ? EditorLook.text : EditorLook.accent
            if color != wanted { storage.addAttribute(.foregroundColor, value: wanted, range: sub) }
        }
    }
}

/// What a format bar shows as on: the styles all of the selection has (or that typing gets), the list every paragraph it
/// touches is, whether all of them are quoted, whether it is in a link.
public struct FormatState: Equatable, Sendable {
    public var styles = InlineStyle()
    public var list: ListKind?
    public var quote = false
    public var link = false
    public init() {}
}

/// The block of the empty line at the end of the text, while the text has this length. It is the block a draft kept for
/// it, of what the last edit at the end replaced (or typing's, for an insertion), or what Return or a format command
/// gave the line; an edit above it keeps it.
struct EndLine: Equatable {
    var length: Int
    var block: Block
}

/// A text view that edits the formatting. The Mac's `NSTextView` and the iPhone's `UITextView` give it their storage,
/// selection and typing attributes, and a way to change attributes as one step of their undo; the rules are shared.
@MainActor protocol RichEditing: AnyObject {
    var richStorage: NSTextStorage { get }
    var caret: NSRange { get set }
    var typing: [NSAttributedString.Key: Any] { get set }
    var hasMarked: Bool { get }
    /// The empty line at the end: no character carries its block, so the editor keeps it.
    var endLine: EndLine? { get set }
    /// Attributes changed over `ranges` as one step of the undo, named `name`.
    func editAttributes(_ ranges: [NSRange], name: String, _ body: (NSTextStorage, NSRange) -> Void)
    /// The characters of `range` replaced as one step of the undo, the caret after them.
    func replaceText(_ range: NSRange, with s: NSAttributedString, name: String)
    /// The margin's markers need drawing again, and the format bar its state.
    func formattingChanged()
    /// The formatting changed where no character holds it (the empty line at the end): the composer saves it.
    func endLineChanged()
}

extension RichEditing {
    var text: NSString { richStorage.string as NSString }

    func paragraph(at i: Int) -> NSRange { RichStorage.paragraph(text, at: i) }

    /// The block of a paragraph: its first character's; the empty one at the end has what typing there would get.
    func block(of p: NSRange) -> Block {
        p.length > 0 ? RichStorage.block(richStorage.attributes(at: p.location, effectiveRange: nil)) : RichStorage.block(typing)
    }

    /// The paragraphs the selection touches, in order (the empty one at the end too, when the caret is there).
    func touchedParagraphs() -> [NSRange] {
        let r = caret
        var out: [NSRange] = []
        let last = r.length > 0 ? NSMaxRange(r) - 1 : r.location
        var p = paragraph(at: r.location)
        while true {
            out.append(p)
            if NSMaxRange(p) > last || p.length == 0 || NSMaxRange(p) >= richStorage.length { break }
            p = paragraph(at: NSMaxRange(p))
        }
        return out
    }

    /// What is typed next gets `inline` and `b`; at the empty line at the end, that line keeps `b`.
    func setTyping(_ inline: InlineStyle, _ b: Block) {
        typing = RichStorage.attributes(inline, b)
        let r = caret
        if r.length == 0, r.location == richStorage.length, paragraph(at: r.location).length == 0 {
            let before = endBlock
            endLine = EndLine(length: richStorage.length, block: b)
            if before != b { endLineChanged() }
        }
    }

    /// The block of the empty line at the end of the text, when it has one: the one kept for it, or else the line
    /// before's (an empty text: typing's).
    var endBlock: Block? {
        let n = richStorage.length
        guard n == 0 || text.character(at: n - 1) == 10 else { return nil }
        if let end = endLine, end.length == n { return end.block }
        return RichStorage.block(n > 0 ? richStorage.attributes(at: n - 1, effectiveRange: nil) : typing)
    }

    /// The text's formatting as a draft keeps it, with the empty last line's block.
    var richFormat: RichFormat {
        var f = RichStorage.format(richStorage)
        if let b = endBlock, !b.isPlain { f.end = b }
        return f
    }

    /// After the text was loaded with `format`: the empty line at the end has the block the draft kept for it.
    func loadEndLine(_ format: RichFormat) {
        let n = richStorage.length
        endLine = n == 0 || text.character(at: n - 1) == 10 ? EndLine(length: n, block: format.fitted(to: richStorage.string).end ?? .plain) : nil
    }

    /// Before the text of `range` is replaced, leaving the text `newLength` long: an edit at the end leaves the empty line
    /// there (when it does) with the block of the paragraph the edit starts in (not typing's: UIKit's has lost it by
    /// then); an edit above it keeps its block.
    func willReplace(_ range: NSRange, leaving newLength: Int) {
        guard NSMaxRange(range) == richStorage.length else {
            if let end = endLine, end.length == richStorage.length { endLine = EndLine(length: newLength, block: end.block) }
            return
        }
        let p = paragraph(at: range.location)
        let b: Block
        if p.length > 0 {
            b = block(of: p)
        } else if let end = endLine, end.length == richStorage.length {
            b = end.block
        } else {
            b = RichStorage.block(typing)
        }
        endLine = EndLine(length: newLength, block: b)
    }

    private func character(_ i: Int) -> unichar? { i >= 0 && i < richStorage.length ? text.character(at: i) : nil }

    /// A format command on the selection. `.link` is the composer's: it asks for the address.
    func run(_ c: FormatCommand) {
        switch c {
        case let .style(s): toggle(s)
        case let .list(k): changeBlocks(c.undoName) { ListRules.toggled($0, k) }
        case .quote: changeBlocks(c.undoName) { ListRules.quoteToggled($0) }
        case .indent: changeBlocks(c.undoName) { ListRules.indented($0, by: 1) }
        case .outdent: changeBlocks(c.undoName) { ListRules.indented($0, by: -1) }
        case .clear: clearInline()
        case .link: break
        }
    }

    /// Bold, italic, underline, strikethrough: on for all of the selection unless all of it has it already (then off).
    /// With nothing selected, for what is typed next.
    func toggle(_ s: InlineStyle) {
        let r = caret
        guard r.length > 0 else {
            var t = RichStorage.inline(typing)
            if t.contains(s) { t.remove(s) } else { t.insert(s) }
            setTyping(t, RichStorage.block(typing))
            formattingChanged()
            return
        }
        let on = !has(s, in: r)
        editAttributes([r], name: FormatCommand.style(s).undoName) { storage, r in
            storage.enumerateAttribute(.courierInline, in: r) { v, sub, _ in
                var st = InlineStyle(rawValue: (v as? NSNumber)?.intValue ?? 0)
                if on { st.insert(s) } else { st.remove(s) }
                RichStorage.setInline(st, in: storage, range: sub)
            }
        }
    }

    /// Every character of `r` but its line feeds has `s`.
    func has(_ s: InlineStyle, in r: NSRange) -> Bool {
        var all = true
        let text = self.text
        richStorage.enumerateAttribute(.courierInline, in: r) { v, sub, stop in
            let st = InlineStyle(rawValue: (v as? NSNumber)?.intValue ?? 0)
            if !st.contains(s), text.substring(with: sub).contains(where: { $0 != "\n" }) {
                all = false
                stop.pointee = true
            }
        }
        return all
    }

    /// The selection without its inline styles (with nothing selected, what is typed next).
    func clearInline() {
        let r = caret
        guard r.length > 0 else {
            setTyping([], RichStorage.block(typing))
            formattingChanged()
            return
        }
        editAttributes([r], name: FormatCommand.clear.undoName) { storage, r in RichStorage.setInline([], in: storage, range: r) }
    }

    /// Lists, quote, indentation: `transform` over the blocks of the paragraphs touched, as one step of the undo.
    func changeBlocks(_ name: String, _ transform: ([Block]) -> [Block]) {
        let paragraphs = touchedParagraphs()
        guard !paragraphs.isEmpty else { return }
        let blocks = transform(paragraphs.map { block(of: $0) })
        let real = zip(paragraphs, blocks).filter { $0.0.length > 0 }
        if !real.isEmpty {
            editAttributes(real.map(\.0), name: name) { storage, r in
                if let b = real.first(where: { $0.0 == r })?.1 { RichStorage.setBlock(b, in: storage, range: r) }
            }
        }
        // The caret's paragraph (the empty one at the end too): typing there gets its block.
        if caret.length == 0, let k = paragraphs.firstIndex(where: { NSLocationInRange(caret.location, $0) || $0.length == 0 }) {
            setTyping(RichStorage.inline(typing), blocks[k])
        }
        formattingChanged()
    }

    /// One paragraph's block (Return, ⌫): the empty paragraph at the end has it as what typing there gets.
    func setBlock(_ b: Block, of p: NSRange, name: String) {
        if p.length > 0 { editAttributes([p], name: name) { storage, r in RichStorage.setBlock(b, in: storage, range: r) } }
        setTyping(RichStorage.inline(typing), b)
        formattingChanged()
    }

    /// Return on an empty item or quote line ends it there (a nested item goes a level up). True: handled.
    func returnEndsBlock() -> Bool {
        let r = caret
        guard r.length == 0, !hasMarked else { return false }
        let p = paragraph(at: r.location)
        let empty = p.length == 0 || (p.length == 1 && character(p.location) == 10)
        guard empty, let next = ListRules.afterReturnOnEmpty(block(of: p)) else { return false }
        setBlock(next, of: p, name: "Return")
        return true
    }

    /// ⌫ at the start of an item takes its marker away, then its indentation, then its quote; only then does the line
    /// join the one before it. True: handled.
    func backspaceEndsBlock() -> Bool {
        let r = caret
        guard r.length == 0, !hasMarked else { return false }
        let p = paragraph(at: r.location)
        guard r.location == p.location, let next = ListRules.afterBackspaceAtStart(block(of: p)) else { return false }
        setBlock(next, of: p, name: "Delete")
        return true
    }

    /// Tab in a list nests the items selected. True: handled.
    func tabNests(by: Int) -> Bool {
        guard touchedParagraphs().contains(where: { block(of: $0).list != nil }) else { return false }
        run(by > 0 ? .indent : .outdent)
        return true
    }

    /// After a space is typed: "1. ", "1) ", "- ", "* " or "> " at the start of a line formats it as a list item or blockquote.
    func autoformatAfterSpace() {
        guard !hasMarked else { return }
        let r = caret
        guard r.length == 0 else { return }
        let p = paragraph(at: r.location), prefix = NSRange(location: p.location, length: r.location - p.location)
        guard prefix.length <= 3, let auto = ListRules.autoformatBlock(text.substring(with: prefix)) else { return }
        var b = block(of: p)
        let undoName: String
        switch auto {
        case .list(let kind):
            guard b.list == nil else { return }
            b.list = kind
            undoName = kind == .number ? "Numbered List" : "Bulleted List"
        case .quote:
            guard !b.quote else { return }
            b.quote = true
            undoName = "Quote"
        }
        // The paragraph again without the typed marks, with the new block: one step of the undo gives the marks back.
        let rest = NSMutableAttributedString(attributedString: richStorage.attributedSubstring(from: NSRange(location: NSMaxRange(prefix), length: NSMaxRange(p) - NSMaxRange(prefix))))
        if rest.length > 0 {
            if let code = b.code {
                rest.addAttribute(.courierBlock, value: code, range: NSRange(location: 0, length: rest.length))
            }
            rest.addAttribute(.paragraphStyle, value: RichStorage.paragraphStyle(b), range: NSRange(location: 0, length: rest.length))
        }
        replaceText(p, with: rest, name: undoName)
        caret = NSRange(location: p.location, length: 0)
        setTyping(RichStorage.inline(typing), b)
        formattingChanged()
    }

    /// Typing goes on with the caret's paragraph: its block, and at its start its first character's styles. The empty
    /// line at the end has the block kept for it, or goes on with the line before. Typing never extends a link.
    func typingForCaret() {
        let r = caret
        guard r.length == 0, !hasMarked else { return }
        let p = paragraph(at: r.location)
        var inline = RichStorage.inline(typing), b = RichStorage.block(typing)
        if p.length > 0 {
            b = block(of: p)
            if r.location == p.location, character(p.location) != 10 {
                inline = RichStorage.inline(richStorage.attributes(at: p.location, effectiveRange: nil))
            } else if r.location > p.location {
                inline = RichStorage.inline(richStorage.attributes(at: r.location - 1, effectiveRange: nil))
            }
        } else if let end = endLine, end.length == richStorage.length {
            b = end.block
        } else if r.location > 0 {
            // The empty line at the end, with nothing kept for it: it goes on with the line break before it. (UIKit's
            // typing attributes don't keep the block when it moves the caret.)
            let before = richStorage.attributes(at: r.location - 1, effectiveRange: nil)
            inline = RichStorage.inline(before)
            b = RichStorage.block(before)
        }
        if RichStorage.inline(typing) != inline || RichStorage.block(typing) != b || typing[.courierLink] != nil
            || (typing[.foregroundColor] as? PlatformColor) != EditorLook.text {
            typing = RichStorage.attributes(inline, b)
        }
    }

    /// The link the selection is in or covers, with its range.
    func link(at r: NSRange) -> LinkSpan? {
        guard richStorage.length > 0 else { return nil }
        let at = r.length > 0 ? r.location : max(min(r.location, richStorage.length) - (r.location == richStorage.length ? 1 : 0), 0)
        guard at < richStorage.length else { return nil }
        var range = NSRange()
        guard let url = richStorage.attribute(.courierLink, at: at, longestEffectiveRange: &range, in: NSRange(location: 0, length: richStorage.length)) as? String else { return nil }
        return LinkSpan(location: range.location, length: range.length, url: url)
    }

    /// A link over `range` (nil url: the link taken off), or, with nothing selected, `text` written at the caret as a
    /// link. The address must be one `ComposeLink.url` accepts.
    func setLink(_ url: String?, over range: NSRange, text shown: String? = nil) {
        if range.length == 0 {
            guard let url, let shown, !shown.isEmpty else { return }
            var a = typing
            a[.courierLink] = url
            a[.foregroundColor] = EditorLook.accent
            replaceText(range, with: NSAttributedString(string: shown, attributes: a), name: FormatCommand.link.undoName)
            caret = NSRange(location: range.location + (shown as NSString).length, length: 0)
            typingForCaret()
        } else {
            editAttributes([range], name: FormatCommand.link.undoName) { storage, r in RichStorage.setLink(url, in: storage, range: r) }
        }
        formattingChanged()
    }

    /// A paste: with text selected, an address on the pasteboard (its link, else its text) makes a link over the
    /// selection; otherwise the text goes in as plain text (or, alone on the pasteboard, the link's address).
    func paste(text pasted: String?, link: String?) {
        let r = caret
        if r.length > 0, !text.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let url = [link, pasted].lazy.compactMap({ $0.flatMap(ComposeLink.pasted) }).first {
            setLink(url, over: r)
            return
        }
        guard let s = pasted ?? link, !s.isEmpty else { return }
        insertPlain(s)
    }

    /// Plain text at the selection, as typing would put it (the styles and block there).
    func insertPlain(_ s: String) {
        let text = PastedText.plain(s), r = caret
        guard !text.isEmpty else { return }
        replaceText(r, with: NSAttributedString(string: text, attributes: RichStorage.attributes(RichStorage.inline(typing), RichStorage.block(typing))), name: "Paste")
        caret = NSRange(location: r.location + (text as NSString).length, length: 0)
    }

    /// Safe rich text (bold, italic, underline, strikethrough, validated links, and list/quote blocks) at the selection.
    func insertRich(text s: String, format: RichFormat, links: [LinkSpan]) {
        guard !s.isEmpty else { return }
        let r = caret
        let attr = NSMutableAttributedString(attributedString: RichStorage.attributed(s, format, links))
        // If the pasted snippet has no block styling of its own, inherit the current paragraph's block (e.g. inside a list).
        let currentBlock = RichStorage.block(typing)
        if format.blocks.isEmpty && !currentBlock.isPlain {
            let whole = NSRange(location: 0, length: attr.length)
            if let code = currentBlock.code { attr.addAttribute(.courierBlock, value: code, range: whole) }
            attr.addAttribute(.paragraphStyle, value: RichStorage.paragraphStyle(currentBlock), range: whole)
        }
        replaceText(r, with: attr, name: "Paste")
        caret = NSRange(location: r.location + attr.length, length: 0)
        typingForCaret()
        formattingChanged()
    }

    var formatState: FormatState {
        var s = FormatState()
        let r = caret
        if r.length == 0 {
            s.styles = RichStorage.inline(typing)
        } else {
            s.styles = InlineStyle.tags.map(\.style).reduce(into: InlineStyle()) { acc, st in if has(st, in: r) { acc.insert(st) } }
        }
        let blocks = touchedParagraphs().map { block(of: $0) }
        if let first = blocks.first?.list, blocks.allSatisfy({ $0.list == first }) { s.list = first }
        s.quote = !blocks.isEmpty && blocks.allSatisfy(\.quote)
        s.link = link(at: r) != nil
        return s
    }
}

/// Draws what a paragraph's block shows in the margin: an item's marker (its number in its list, or a bullet that
/// changes with the level) and a quote's bar. None of it is in the text.
final class RichLayoutManager: NSLayoutManager {
    /// What typing makes on the empty line at the end, drawn while the caret is there. Set by the text view.
    var typingBlock: Block = .plain
    var caretAtEnd = false

    #if os(macOS)
    nonisolated(unsafe) static let numberFont = PlatformFont.monospacedDigitSystemFont(ofSize: EditorLook.size, weight: .regular)
    #else
    static var numberFont: PlatformFont { .monospacedDigitSystemFont(ofSize: EditorLook.size, weight: .regular) }
    #endif

    #if os(macOS)
    typealias Point = NSPoint
    #else
    typealias Point = CGPoint
    #endif

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: Point) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, let container = textContainers.first, let ctx = Self.context else { return }
        let extra = !extraLineFragmentRect.isEmpty && caretAtEnd && !typingBlock.isPlain
        guard RichStorage.hasBlocks(storage) || extra else { return }
        let text = storage.string as NSString, n = text.length
        let shown = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        func block(_ at: Int) -> Block { RichStorage.block(storage.attributes(at: at, effectiveRange: nil)) }
        // The paragraphs drawn, from the first item of the list the first of them is in (its numbers count from there).
        var start = RichStorage.paragraphStart(text, min(shown.location, n))
        while start > 0 {
            let previous = RichStorage.paragraphStart(text, start - 1)
            guard block(previous).list != nil else { break }
            start = previous
        }
        var paragraphs: [(range: NSRange, block: Block)] = [], at = start
        while at < n, at <= NSMaxRange(shown) {
            let end = RichStorage.paragraphEnd(text, at)
            paragraphs.append((NSRange(location: at, length: end - at), block(at)))
            at = end
        }
        if extra { paragraphs.append((NSRange(location: n, length: 0), typingBlock)) }
        let numbers = RichText.numbers(paragraphs.map(\.block))
        let padding = container.lineFragmentPadding
        let regular = RichStorage.font([])
        for (k, p) in paragraphs.enumerated() where !p.block.isPlain {
            guard p.range.length == 0 || NSMaxRange(p.range) >= shown.location else { continue }
            let first: CGRect, baseline: CGFloat, last: CGRect
            if p.range.length == 0 {
                first = extraLineFragmentRect
                last = first
                baseline = first.minY + first.height - EditorLook.lineHeight + Self.baselineOffset(regular)
            } else {
                let glyphs = glyphRange(forCharacterRange: p.range, actualCharacterRange: nil)
                guard glyphs.length > 0 else { continue }
                first = lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
                last = lineFragmentRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil)
                baseline = first.minY + location(forGlyphAt: glyphs.location).y
            }
            if p.block.quote {
                // One soft bar along quoted paragraphs that follow each other.
                let w: CGFloat = 2.5, x = origin.x + first.minX + padding + 1
                let top = origin.y + first.minY + 2, bottom = origin.y + last.maxY - 2
                ctx.setFillColor(EditorLook.quoteBar.cgColor)
                ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: top, width: w, height: max(bottom - top, w)), cornerWidth: w / 2, cornerHeight: w / 2, transform: nil))
                ctx.fillPath()
            }
            guard p.block.list != nil else { continue }
            let textX = origin.x + first.minX + padding + RichStorage.indent(p.block), y = origin.y + baseline
            if p.block.list == .number {
                let font = Self.numberFont
                let marker = NSAttributedString(string: "\(numbers[k] ?? 1).", attributes: [.font: font, .foregroundColor: EditorLook.text])
                marker.draw(at: Point(x: textX - EditorLook.markerGap - marker.size().width, y: y - font.ascender))
            } else {
                // A disc, a circle, a square by level, as a browser draws nested lists, on the middle of the lowercase letters.
                let d: CGFloat = 5.4, cy = y - regular.xHeight / 2, cx = textX - EditorLook.markerGap - d / 2 - 1
                let r = CGRect(x: cx - d / 2, y: cy - d / 2, width: d, height: d)
                ctx.setFillColor(EditorLook.text.cgColor)
                ctx.setStrokeColor(EditorLook.text.cgColor)
                switch min(max(p.block.level, 0), RichFormat.maxLevel) % 3 {
                case 0: ctx.fillEllipse(in: r)
                case 1:
                    ctx.setLineWidth(1.1)
                    ctx.strokeEllipse(in: r.insetBy(dx: 0.6, dy: 0.6))
                default: ctx.fill(r.insetBy(dx: 0.4, dy: 0.4))
                }
            }
        }
    }

    /// Where the first baseline sits in a line of `lineHeight`: the line's extra height is above the text.
    static func baselineOffset(_ font: PlatformFont) -> CGFloat {
        EditorLook.lineHeight - (font.ascender - font.descender) + font.ascender
    }

    private static var context: CGContext? {
        #if os(macOS)
        NSGraphicsContext.current?.cgContext
        #else
        UIGraphicsGetCurrentContext()
        #endif
    }
}
