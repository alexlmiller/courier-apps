#if os(macOS)
import AppKit
import MailCore

/// The format keys, as Gmail has them: ⌘B ⌘I ⌘U, ⌘⇧X strikethrough, ⌘⇧7 numbered and ⌘⇧8 bulleted list, ⌘⇧9 quote,
/// ⌘] and ⌘[ indentation, ⌘\ remove formatting, ⌘K link. Letters by the character typed (the keyboard layout's), the
/// digits also by where they are (⌘⇧7 types another character on many layouts). ⌃ or ⌥ with them: not these.
public enum FormatKeys {
    public static func command(_ e: NSEvent) -> FormatCommand? {
        guard e.type == .keyDown else { return nil }
        return command(ignoringModifiers: e.charactersIgnoringModifiers ?? "", keyCode: e.keyCode, modifiers: e.modifierFlags)
    }

    public static func command(ignoringModifiers chars: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> FormatCommand? {
        let m = modifiers.intersection(.deviceIndependentFlagsMask)
        guard m.contains(.command), !m.contains(.control), !m.contains(.option) else { return nil }
        let key = chars.lowercased()
        if !m.contains(.shift) {
            switch key {
            case "b": return .style(.bold)
            case "i": return .style(.italic)
            case "u": return .style(.underline)
            case "k": return .link
            case "]": return .indent
            case "[": return .outdent
            case "\\": return .clear
            default: return nil
            }
        }
        switch keyCode { // kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9: the digit keys themselves
        case 26: return .list(.number)
        case 28: return .list(.bullet)
        case 25: return .quote
        default: break
        }
        switch key {
        case "x": return .style(.strike)
        case "7", "&": return .list(.number)
        case "8", "*": return .list(.bullet)
        case "9", "(": return .quote
        default: return nil
        }
    }
}

/// The Mac composer's text view: AppKit's text view (TextKit 1) with the formatting kept as attributes
/// (`RichStorage`), the markers drawn by `RichLayoutManager`. Keys: the format keys, Return, Tab, ⇧Tab and ⌫ in lists
/// (`ListRules`), "1. " or "- " typed at a line's start. Paste is plain text (an address pasted over selected text makes
/// a link). AppKit's own font, color, ruler and alignment commands are off: the text can only carry what is sent.
public final class RichTextView: NSTextView, @preconcurrency NSTextStorageDelegate, RichEditing {
    /// ⌘K and the bar's link button: the composer asks for the address.
    public var linkCommand: (() -> Void)?
    /// Local files pasted via ⌘V (e.g. copied from Finder) — attached by the composer.
    public var onPasteFiles: (([URL]) -> Void)?
    /// Raw image data pasted via ⌘V (e.g. screenshot or Copy Image) — attached as PNG by the composer.
    public var onPasteImage: ((Data, String) -> Void)?
    /// What the format bar shows, after every change of the selection or the formatting.
    public var stateChanged: ((FormatState) -> Void)?
    /// The undo manager when there is no window (the tests').
    public var ownUndoManager: UndoManager?
    var endLine: EndLine?
    var richLayout: RichLayoutManager? { layoutManager as? RichLayoutManager }
    private var normalizing = false
    private var keyMonitor: Any?

    public static func make() -> RichTextView {
        let storage = NSTextStorage()
        let view = RichTextView(storage: storage)
        return view
    }

    private init(storage: NSTextStorage) {
        let layout = RichLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 200), textContainer: container)
        isRichText = true
        importsGraphics = false
        allowsImageEditing = false
        usesFontPanel = false
        usesRuler = false
        isRulerVisible = false
        usesInspectorBar = false
        allowsUndo = true
        isAutomaticLinkDetectionEnabled = false // typed text never becomes a link
        isAutomaticDataDetectionEnabled = false
        isContinuousSpellCheckingEnabled = true
        drawsBackground = false
        textContainerInset = .zero
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        font = RichStorage.font([])
        textColor = EditorLook.text
        insertionPointColor = EditorLook.accent
        defaultParagraphStyle = RichStorage.paragraphStyle(.plain)
        typingAttributes = RichStorage.attributes([], .plain)
        linkTextAttributes = [:]
        storage.delegate = self
    }

    override init(frame: NSRect, textContainer: NSTextContainer?) { super.init(frame: frame, textContainer: textContainer) }

    required init?(coder: NSCoder) { nil }

    override public var undoManager: UndoManager? { ownUndoManager ?? super.undoManager }

    // MARK: RichEditing

    public var richStorage: NSTextStorage { textStorage ?? NSTextStorage() }
    public var caret: NSRange {
        get { selectedRange() }
        set { setSelectedRange(newValue) }
    }

    public var typing: [NSAttributedString.Key: Any] {
        get { typingAttributes }
        set { typingAttributes = newValue }
    }

    public var hasMarked: Bool { hasMarkedText() }

    func editAttributes(_ ranges: [NSRange], name: String, _ body: (NSTextStorage, NSRange) -> Void) {
        guard shouldChangeText(inRanges: ranges.map { NSValue(range: $0) }, replacementStrings: nil) else { return }
        richStorage.beginEditing()
        for r in ranges { body(richStorage, r) }
        richStorage.endEditing()
        didChangeText()
        undoManager?.setActionName(name)
    }

    func replaceText(_ range: NSRange, with s: NSAttributedString, name: String) {
        breakUndoCoalescing()
        guard shouldChangeText(in: range, replacementString: s.string) else { return }
        richStorage.replaceCharacters(in: range, with: s)
        didChangeText()
        undoManager?.setActionName(name)
        breakUndoCoalescing()
    }

    /// Reported as a change of the text, which is how the composer hears of the formatting's.
    func endLineChanged() { NotificationCenter.default.post(name: NSText.didChangeNotification, object: self) }

    public func formattingChanged() {
        richLayout?.typingBlock = RichStorage.block(typingAttributes)
        richLayout?.caretAtEnd = selectedRange().location == richStorage.length
        needsDisplay = true
        stateChanged?(formatState)
    }

    /// The text's formatting as a draft keeps it.
    public var format: RichFormat { richFormat }
    public var links: [LinkSpan] { RichStorage.links(richStorage) }

    /// Sets the text and its formatting, as no step of the undo.
    public func load(_ text: String, format: RichFormat, links: [LinkSpan]) {
        richStorage.setAttributedString(RichStorage.attributed(text, format, links))
        loadEndLine(format)
        undoManager?.removeAllActions(withTarget: richStorage)
        undoManager?.removeAllActions(withTarget: self)
        typingAttributes = RichStorage.attributes([], .plain)
    }

    /// A format command from the keys or the bar.
    public func perform(_ c: FormatCommand) {
        guard isEditable else { return }
        if c == .link { linkCommand?() } else { run(c) }
    }

    /// The link the selection is in or covers.
    public var selectedLink: LinkSpan? { link(at: selectedRange()) }

    /// A link to `url` over the selection, or over the link the caret is in; with nothing selected, `text` written as one.
    /// Nil `url`: the link taken off.
    public func applyLink(_ url: String?, text: String?) {
        guard isEditable else { return }
        let r = selectedRange()
        if r.length == 0, let l = selectedLink {
            setLink(url, over: l.range)
        } else {
            setLink(url, over: r, text: text)
        }
    }

    // MARK: Keys

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let m = keyMonitor, window == nil {
            NSEvent.removeMonitor(m)
            keyMonitor = nil
        }
        // The format keys reach the text before the menus and SwiftUI's shortcuts (⌘K is the command palette elsewhere).
        guard window != nil, keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            nonisolated(unsafe) let event = e
            let taken = MainActor.assumeIsolated { () -> Bool in
                guard let self, let w = self.window, event.window === w else { return false }
                return self.takeFormatKey(event)
            }
            return taken ? nil : e
        }
    }

    /// A format key while this text has the keyboard: run, and taken (true).
    public func takeFormatKey(_ e: NSEvent) -> Bool {
        guard window?.firstResponder === self, !hasMarkedText(), let c = FormatKeys.command(e) else { return false }
        perform(c)
        return true
    }

    override public func insertNewline(_ sender: Any?) {
        if returnEndsBlock() { return }
        super.insertNewline(sender)
    }

    override public func insertTab(_ sender: Any?) {
        if !tabNests(by: 1) { super.insertTab(sender) }
    }

    override public func insertBacktab(_ sender: Any?) {
        if !tabNests(by: -1) { super.insertBacktab(sender) }
    }

    override public func deleteBackward(_ sender: Any?) {
        if selectedRanges.count == 1, backspaceEndsBlock() { return }
        super.deleteBackward(sender)
    }

    override public func insertText(_ string: Any, replacementRange: NSRange) {
        let typed = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        if typed.unicodeScalars.contains(where: { $0.value == 0x0D || $0.value == 0x2028 || $0.value == 0x2029 || $0.value == 0xFFFC }) {
            super.insertText(PastedText.plain(typed), replacementRange: replacementRange)
            return
        }
        super.insertText(string, replacementRange: replacementRange)
        if typed == " ", selectedRanges.count == 1 { autoformatAfterSpace() }
    }

    // MARK: Changes

    public func textStorage(_ storage: NSTextStorage, didProcessEditing mask: NSTextStorageEditActions, range: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters), !normalizing else { return }
        normalizing = true
        RichStorage.normalize(storage, editedRange: range)
        normalizing = false
    }

    override public func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        guard super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings) else { return false }
        if let strings = replacementStrings, let last = affectedRanges.last?.rangeValue {
            let removed = affectedRanges.reduce(0) { $0 + $1.rangeValue.length }, added = strings.reduce(0) { $0 + ($1 as NSString).length }
            willReplace(last, leaving: richStorage.length - removed + added)
        }
        return true
    }

    override public func didChangeText() {
        super.didChangeText()
        if endLine?.length != richStorage.length { endLine = nil }
        formattingChanged()
    }

    override public func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if !stillSelecting, ranges.count == 1 { typingForCaret() }
        formattingChanged()
    }

    // MARK: Paste

    /// Plain text, links, safe rich text (RTF/HTML), pasted images, and copied files.
    override public var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.fileURL, .png, .tiff, .rtf, .html, .string, .URL]
    }

    override public func paste(_ sender: Any?) { _ = readSelection(from: .general) }
    override public func pasteAsRichText(_ sender: Any?) { paste(sender) }
    override public func pasteAsPlainText(_ sender: Any?) {
        let pb = NSPasteboard.general
        pasteText(pb.string(forType: .string), link: pb.string(forType: .URL))
    }

    override public func readSelection(from pboard: NSPasteboard) -> Bool {
        guard isEditable else { return false }
        // 1. Files copied from Finder (e.g. PDFs, images) attach directly when the composer wired onPasteFiles.
        if let onPasteFiles,
           let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            onPasteFiles(urls)
            return true
        }
        let plain = pboard.string(forType: .string)
        let urlString = pboard.string(forType: .URL)
        // 2. Clipboard images (screenshots, Copy Image) with no plain-text payload attach as PNG.
        if let onPasteImage, plain == nil {
            if let png = pboard.data(forType: .png), !png.isEmpty {
                onPasteImage(png, "pasted-image.png")
                return true
            }
            if let tiff = pboard.data(forType: .tiff),
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]), !png.isEmpty {
                onPasteImage(png, "pasted-image.png")
                return true
            }
        }
        // 3. Pasting a URL over selected text turns the selection into a link.
        let r = selectedRange()
        if r.length > 0,
           !(string as NSString).substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           [urlString, plain].lazy.compactMap({ $0.flatMap(ComposeLink.pasted) }).first != nil {
            pasteText(plain, link: urlString)
            return true
        }
        // 4. Safe rich text (HTML parsed in pure Swift via MessageParts, or RTF attributes) preserves bold/italic/links/lists.
        if let html = pboard.string(forType: .html),
           let (body, rawFmt, rawLinks) = MessageParts.recoverDraft(html: html),
           !body.isEmpty {
            let fmt = rawFmt ?? RichFormat()
            let links = rawLinks ?? []
            if !fmt.isEmpty || !links.isEmpty {
                insertRich(text: body, format: fmt, links: links)
                return true
            }
        }
        if let rtf = pboard.data(forType: .rtf),
           let extracted = Self.extractSafeRichText(fromRTF: rtf),
           !extracted.text.isEmpty, (!extracted.format.isEmpty || !extracted.links.isEmpty) {
            insertRich(text: extracted.text, format: extracted.format, links: extracted.links)
            return true
        }
        pasteText(plain, link: urlString)
        return true
    }

    /// Extracts only supported mail styles (bold, italic, underline, strikethrough, validated links, and lists) from RTF.
    static func extractSafeRichText(fromRTF data: Data) -> (text: String, format: RichFormat, links: [LinkSpan])? {
        guard let attributed = NSAttributedString(rtf: data, documentAttributes: nil), attributed.length > 0 else { return nil }
        let raw = attributed.string
        let clean = PastedText.plain(raw)
        // Only apply attribute offsets directly when normalization did not shift UTF-16 indices.
        guard (clean as NSString).length == attributed.length else { return (clean, RichFormat(), []) }
        var format = RichFormat()
        var links: [LinkSpan] = []
        let whole = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttributes(in: whole) { attrs, range, _ in
            var style = InlineStyle()
            if let font = attrs[.font] as? NSFont {
                let traits = font.fontDescriptor.symbolicTraits
                if traits.contains(.bold) { style.insert(.bold) }
                if traits.contains(.italic) { style.insert(.italic) }
            }
            if let u = attrs[.underlineStyle] as? Int, u != 0 { style.insert(.underline) }
            if let s = attrs[.strikethroughStyle] as? Int, s != 0 { style.insert(.strike) }
            if !style.isEmpty {
                if let last = format.spans.last, last.location + last.length == range.location, last.style == style {
                    format.spans[format.spans.count - 1].length += range.length
                } else {
                    format.spans.append(RichFormat.Span(location: range.location, length: range.length, style: style))
                }
            }
            let rawLink: String? = (attrs[.link] as? URL)?.absoluteString ?? (attrs[.link] as? String)
            if let rawLink, let safe = ComposeLink.url(rawLink) {
                if let last = links.last, last.location + last.length == range.location, last.url == safe {
                    links[links.count - 1].length += range.length
                } else {
                    links.append(LinkSpan(location: range.location, length: range.length, url: safe))
                }
            }
        }
        return (clean, format.fitted(to: clean), LinkSpan.fitted(links, to: clean))
    }

    /// Pasted text: an address over selected text makes a link; anything else goes in as plain text.
    public func pasteText(_ s: String?, link: String? = nil) {
        guard isEditable else { return }
        paste(text: s, link: link)
    }

    // MARK: AppKit's own formatting is off (it would carry what is not sent)

    override public func changeFont(_ sender: Any?) {}
    override public func changeAttributes(_ sender: Any?) {}
    override public func changeColor(_ sender: Any?) {}
    override public func alignLeft(_ sender: Any?) {}
    override public func alignRight(_ sender: Any?) {}
    override public func alignCenter(_ sender: Any?) {}
    override public func alignJustified(_ sender: Any?) {}
    override public func toggleRuler(_ sender: Any?) {}
    override public func copyRuler(_ sender: Any?) {}
    override public func pasteRuler(_ sender: Any?) {}
    override public func copyFont(_ sender: Any?) {}
    override public func pasteFont(_ sender: Any?) {}
    override public func superscript(_ sender: Any?) {}
    override public func `subscript`(_ sender: Any?) {}
    override public func unscript(_ sender: Any?) {}
    override public func raiseBaseline(_ sender: Any?) {}
    override public func lowerBaseline(_ sender: Any?) {}
    override public func underline(_ sender: Any?) { perform(.style(.underline)) }
    override public func orderFrontLinkPanel(_ sender: Any?) { linkCommand?() }
    override public func orderFrontListPanel(_ sender: Any?) {}
    override public func orderFrontTablePanel(_ sender: Any?) {}
    override public func orderFrontSpacingPanel(_ sender: Any?) {}

    private static let blocked: Set<Selector> = [
        #selector(changeFont(_:)), #selector(changeAttributes(_:)), #selector(changeColor(_:)), #selector(alignLeft(_:)),
        #selector(alignRight(_:)), #selector(alignCenter(_:)), #selector(alignJustified(_:)), #selector(toggleRuler(_:)),
        #selector(copyRuler(_:)), #selector(pasteRuler(_:)), #selector(copyFont(_:)), #selector(pasteFont(_:)), #selector(superscript(_:)),
        #selector(`subscript`(_:)), #selector(unscript(_:)), #selector(raiseBaseline(_:)), #selector(lowerBaseline(_:)),
        #selector(orderFrontListPanel(_:)), #selector(orderFrontTablePanel(_:)), #selector(orderFrontSpacingPanel(_:)),
    ]

    override public func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if let a = item.action, Self.blocked.contains(a) { return false }
        return super.validateUserInterfaceItem(item)
    }

    /// The right-click menu without AppKit's Font and Paragraph submenus.
    override public func menu(for event: NSEvent) -> NSMenu? {
        guard let menu = super.menu(for: event) else { return nil }
        for item in menu.items.reversed() {
            if let sub = item.submenu, sub.items.contains(where: { $0.action.map(Self.blocked.contains) == true || $0.action == #selector(NSFontManager.orderFrontFontPanel(_:)) }) {
                menu.removeItem(item)
            }
        }
        return menu
    }
}
#endif
