#if os(iOS)
import MailCore
import UIKit
import UniformTypeIdentifiers

/// The iPhone composer's text view: UIKit's text view on TextKit 1 (for `RichLayoutManager`'s markers) with the
/// formatting kept as attributes (`RichStorage`), as on the Mac. The bar above the keyboard holds the format commands;
/// a hardware keyboard has the Mac's format keys, Tab and ⇧Tab. Return and ⌫ in lists, and "1. " or "- " typed at a
/// line's start, follow `ListRules`. Paste is plain text (an address pasted over selected text makes a link).
///
/// UIKit records only typing in its undo; a format change is recorded as the text before and after it.
public final class PhoneRichTextView: UITextView, @preconcurrency NSTextStorageDelegate, UITextViewDelegate, UITextPasteDelegate, RichEditing {
    /// The link button and ⌘K: the composer asks for the address.
    public var linkCommand: (() -> Void)?
    /// Hardware keyboard ⌘↩ (primary send / send & done).
    public var sendCommand: (() -> Void)?
    /// Hardware keyboard ⌘⇧↩ (plain send, keep in inbox).
    public var sendOnlyCommand: (() -> Void)?
    /// Hardware keyboard Esc (dismiss/close composer).
    public var cancelCommand: (() -> Void)?
    /// Pasted image or file data (`data`, `filename`, `mimeType`).
    public var onPasteImage: ((Data, String, String) -> Void)?
    /// Fires when the text view begins editing.
    public var onBeginEditing: (() -> Void)?
    /// After every change of the text or its formatting.
    public var changed: (() -> Void)?
    var endLine: EndLine?
    var richLayout: RichLayoutManager? { layoutManager as? RichLayoutManager }
    /// One line of text, at the text size the view was made for.
    public var lineHeight: CGFloat { EditorLook.lineHeight }
    private var normalizing = false
    private var laidOutHeight: CGFloat = 0
    private var appliedScale: CGFloat = 1
    private var appliedTheme: MailTheme = Theme.current
    private lazy var bar = PhoneFormatBar { [weak self] c in self?.perform(c) }

    /// `textScale`: how much the iPhone's text size setting grows body text.
    public static func make(textScale: CGFloat = 1) -> PhoneRichTextView {
        EditorLook.scale = textScale
        let storage = NSTextStorage()
        let layout = RichLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        let view = PhoneRichTextView(frame: .zero, textContainer: container)
        view.appliedScale = textScale
        view.appliedTheme = Theme.current
        storage.delegate = view
        view.setUp()
        return view
    }

    private func setUp() {
        delegate = self
        pasteDelegate = self
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [
            UTType.plainText.identifier, UTType.url.identifier,
            UTType.image.identifier, UTType.pdf.identifier,
        ])
        allowsEditingTextAttributes = true // the edit menu's Bold, Italic and Underline, run as the bar's
        dataDetectorTypes = []
        backgroundColor = .clear
        textContainerInset = .zero
        font = RichStorage.font([])
        textColor = EditorLook.text
        tintColor = EditorLook.accent
        typingAttributes = RichStorage.attributes([], .plain)
        linkTextAttributes = [:]
        bar.host = self
        inputAccessoryView = bar
        for name in [UIResponder.keyboardDidShowNotification, UIResponder.keyboardDidChangeFrameNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardSettled), name: name, object: nil)
        }
    }

    /// Updates fonts, line heights, and theme colors cleanly when Dynamic Type or the active theme changes,
    /// without resetting selection, undo stack, or typing state.
    public func applyAppearance(textScale: CGFloat, theme: MailTheme) {
        let scaleChanged = abs(appliedScale - textScale) > 0.005
        let themeChanged = appliedTheme != theme
        guard scaleChanged || themeChanged else { return }
        appliedScale = textScale
        appliedTheme = theme
        EditorLook.scale = textScale

        let savedSelection = selectedRange
        let currentInline = RichStorage.inline(typingAttributes)
        let currentBlock = RichStorage.block(typingAttributes)

        font = RichStorage.font([])
        textColor = EditorLook.text
        tintColor = EditorLook.accent

        let length = richStorage.length
        if length > 0 {
            normalizing = true
            let whole = NSRange(location: 0, length: length)
            richStorage.beginEditing()
            if scaleChanged {
                richStorage.enumerateAttribute(.courierInline, in: whole) { value, sub, _ in
                    let style = InlineStyle(rawValue: (value as? NSNumber)?.intValue ?? 0)
                    richStorage.addAttribute(.font, value: RichStorage.font(style), range: sub)
                }
                let text = richStorage.string as NSString
                var at = 0
                while at < length {
                    let p = RichStorage.paragraph(text, at: at)
                    guard p.length > 0 else { break }
                    let b = RichStorage.block(richStorage.attributes(at: p.location, effectiveRange: nil))
                    richStorage.addAttribute(.paragraphStyle, value: RichStorage.paragraphStyle(b), range: p)
                    at = NSMaxRange(p)
                }
            }
            if themeChanged {
                richStorage.enumerateAttribute(.courierLink, in: whole) { value, sub, _ in
                    let color = value == nil ? EditorLook.text : EditorLook.accent
                    richStorage.addAttribute(.foregroundColor, value: color, range: sub)
                }
            }
            richStorage.endEditing()
            normalizing = false
        }

        typingAttributes = RichStorage.attributes(currentInline, currentBlock)
        if savedSelection.location <= richStorage.length {
            selectedRange = NSRange(location: savedSelection.location, length: min(savedSelection.length, richStorage.length - savedSelection.location))
        }
        bar.refreshTheme()
        formattingChanged()
        invalidateIntrinsicContentSize()
    }

    // MARK: RichEditing

    public var richStorage: NSTextStorage { textStorage }
    public var caret: NSRange {
        get { selectedRange }
        set { selectedRange = newValue }
    }

    public var typing: [NSAttributedString.Key: Any] {
        get { typingAttributes }
        set { typingAttributes = newValue }
    }

    public var hasMarked: Bool { markedTextRange != nil }

    func editAttributes(_ ranges: [NSRange], name: String, _ body: (NSTextStorage, NSRange) -> Void) {
        let before = snapshot()
        richStorage.beginEditing()
        for r in ranges { body(richStorage, r) }
        richStorage.endEditing()
        record(before, name: name)
        textChanged()
    }

    func replaceText(_ range: NSRange, with s: NSAttributedString, name: String) {
        let before = snapshot()
        willReplace(range, leaving: richStorage.length - range.length + s.length)
        // The keyboard keeps the text around the caret for autocorrect and capitals: it reads it again after this.
        inputDelegate?.textWillChange(self)
        richStorage.replaceCharacters(in: range, with: s)
        selectedRange = NSRange(location: range.location + s.length, length: 0)
        inputDelegate?.textDidChange(self)
        record(before, name: name)
        textChanged()
    }

    func endLineChanged() { changed?() }

    public func formattingChanged() {
        richLayout?.typingBlock = RichStorage.block(typingAttributes)
        richLayout?.caretAtEnd = selectedRange.location == richStorage.length
        layoutManager.invalidateDisplay(forCharacterRange: NSRange(location: 0, length: richStorage.length))
        for v in subviews { v.setNeedsDisplay() }
        bar.state = formatState
    }

    /// The text's formatting as a draft keeps it.
    public var format: RichFormat { richFormat }
    public var links: [LinkSpan] { RichStorage.links(richStorage) }

    /// Sets the text and its formatting, as no step of the undo.
    public func load(_ text: String, format: RichFormat, links: [LinkSpan]) {
        richStorage.setAttributedString(RichStorage.attributed(text, format, links))
        loadEndLine(format)
        undoManager?.removeAllActions()
        typingAttributes = RichStorage.attributes([], .plain)
        formattingChanged()
    }

    /// A format command from the bar or the keys.
    public func perform(_ c: FormatCommand) {
        guard isEditable else { return }
        if c == .link { linkCommand?() } else { run(c) }
    }

    /// The link the selection is in or covers.
    public var selectedLink: LinkSpan? { link(at: selectedRange) }

    /// A link to `url` over the selection, or over the link the caret is in; with nothing selected, `text` written as one.
    /// Nil `url`: the link taken off.
    public func applyLink(_ url: String?, text: String?) {
        guard isEditable else { return }
        let r = selectedRange
        if r.length == 0, let l = selectedLink {
            setLink(url, over: l.range)
        } else {
            setLink(url, over: r, text: text)
        }
    }

    // MARK: Undo of format changes

    private struct Snapshot {
        let text: NSAttributedString
        let selection: NSRange
    }

    private func snapshot() -> Snapshot { Snapshot(text: NSAttributedString(attributedString: richStorage), selection: selectedRange) }

    /// Undo puts `before` back; its redo puts back what it replaced.
    private func record(_ before: Snapshot, name: String) {
        guard let undo = undoManager else { return }
        undo.registerUndo(withTarget: self) { view in
            MainActor.assumeIsolated {
                let now = view.snapshot()
                view.richStorage.setAttributedString(before.text)
                view.selectedRange = before.selection
                view.record(now, name: name)
                view.textChanged()
            }
        }
        undo.setActionName(name)
    }

    private func textChanged() {
        if endLine?.length != richStorage.length { endLine = nil }
        formattingChanged()
        changed?()
        revealCaretSoon()
    }

    // MARK: The caret in sight

    /// The composer scrolls, not this view (it grows with its text): after a change, once the composer has laid it out
    /// again, the composer's scroll view brings the caret into sight above the keyboard and the bar.
    private func revealCaretSoon() {
        guard isFirstResponder else { return }
        DispatchQueue.main.async { [weak self] in self?.revealCaret() }
    }

    override public func layoutSubviews() {
        let height = bounds.height
        super.layoutSubviews()
        bar.setNeedsLayout() // it lines up with this view
        if height != laidOutHeight {
            laidOutHeight = height
            revealCaretSoon()
        }
    }

    /// Measured against what the composer's insets leave in sight: the bar it pins over its top, and the keyboard
    /// with this view's format bar at its bottom.
    private func revealCaret() {
        guard isFirstResponder, let end = selectedTextRange?.end, let scroll = composerScroll else { return }
        let r = caretRect(for: end)
        guard r.minY.isFinite, r.height > 0 else { return }
        let caret = convert(r.insetBy(dx: 0, dy: -12), to: scroll)
        let inset = scroll.adjustedContentInset, offset = scroll.contentOffset.y
        let top = offset + inset.top, bottom = offset + scroll.bounds.height - inset.bottom
        var y = offset
        if caret.maxY > bottom { y += caret.maxY - bottom } else if caret.minY < top { y -= top - caret.minY } else { return }
        let highest = max(scroll.contentSize.height + inset.bottom - scroll.bounds.height, -inset.top)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: min(max(y, -inset.top), highest)), animated: true)
    }

    /// The empty line at the end has no character of its own, and UIKit puts its caret where the text of the line
    /// before starts: it goes where its own block starts the text, as its marker is drawn.
    override public func caretRect(for position: UITextPosition) -> CGRect {
        var r = super.caretRect(for: position)
        let i = offset(from: beginningOfDocument, to: position), all = richStorage.string as NSString
        if i == all.length, i > 0, all.character(at: i - 1) == 10 {
            r.origin.x = textContainerInset.left + textContainer.lineFragmentPadding + RichStorage.indent(RichStorage.block(typingAttributes))
        }
        return r
    }

    private var composerScroll: UIScrollView? {
        var up = superview
        while let v = up, !(v is UIScrollView) { up = v.superview }
        return up as? UIScrollView
    }

    /// SwiftUI's multi-line fields above this view scroll their own cursor into sight each time the keyboard changes
    /// (its suggestions come and go as you type), even after they lost the cursor to this view. Once the keyboard has
    /// settled, that scroll is stopped and this view's caret is shown instead.
    @objc private func keyboardSettled() {
        guard isFirstResponder else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isFirstResponder, let scroll = self.composerScroll,
                  !scroll.isTracking, !scroll.isDecelerating else { return }
            scroll.setContentOffset(scroll.contentOffset, animated: false)
            self.revealCaret()
        }
    }

    // MARK: Typing

    override public func insertText(_ text: String) {
        if text == "\n", returnEndsBlock() { return }
        if text.unicodeScalars.contains(where: { $0.value == 0x0D || $0.value == 0x2028 || $0.value == 0x2029 || $0.value == 0xFFFC }) {
            super.insertText(PastedText.plain(text))
            return
        }
        super.insertText(text)
        if text == " " { autoformatAfterSpace() }
    }

    override public func deleteBackward() {
        if backspaceEndsBlock() { return }
        super.deleteBackward()
    }

    // MARK: UITextViewDelegate

    public func textViewDidBeginEditing(_ textView: UITextView) { onBeginEditing?() }

    public func textViewDidChange(_ textView: UITextView) { textChanged() }

    public func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        willReplace(range, leaving: richStorage.length - range.length + (text as NSString).length)
        return true
    }

    public func textViewDidChangeSelection(_ textView: UITextView) {
        typingForCaret()
        formattingChanged()
        if selectedRange.length == 0 { revealCaretSoon() } // a selection's handles scroll it themselves
    }

    public func textStorage(_ storage: NSTextStorage, didProcessEditing mask: NSTextStorage.EditActions, range: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters), !normalizing else { return }
        normalizing = true
        RichStorage.normalize(storage, editedRange: range)
        normalizing = false
    }

    // MARK: The edit menu's formatting and the keys

    override public func toggleBoldface(_ sender: Any?) { perform(.style(.bold)) }
    override public func toggleItalics(_ sender: Any?) { perform(.style(.italic)) }
    override public func toggleUnderline(_ sender: Any?) { perform(.style(.underline)) }

    override public var keyCommands: [UIKeyCommand]? {
        func key(_ input: String, _ m: UIKeyModifierFlags, _ title: String, _ action: Selector) -> UIKeyCommand {
            let k = UIKeyCommand(title: title, action: action, input: input, modifierFlags: m)
            k.wantsPriorityOverSystemBehavior = true
            return k
        }
        return [
            key("\t", [], "Indent", #selector(tabKey)), key("\t", .shift, "Outdent", #selector(backTabKey)),
            key("\r", .command, "Send", #selector(sendKey)), key("\r", [.command, .shift], "Send and Keep in Inbox", #selector(sendOnlyKey)),
            key(UIKeyCommand.inputEscape, [], "Cancel", #selector(cancelKey)),
            key("k", .command, "Add a Link", #selector(linkKey)), key("x", [.command, .shift], "Strikethrough", #selector(strikeKey)),
            key("7", [.command, .shift], "Numbered List", #selector(numberKey)), key("8", [.command, .shift], "Bulleted List", #selector(bulletKey)),
            key("9", [.command, .shift], "Quote", #selector(quoteKey)), key("]", .command, "Indent", #selector(indentKey)),
            key("[", .command, "Outdent", #selector(outdentKey)), key("\\", .command, "Remove Formatting", #selector(clearKey)),
        ]
    }

    @objc private func tabKey() { if !tabNests(by: 1) { insertText("\t") } }
    @objc private func backTabKey() { _ = tabNests(by: -1) }
    @objc private func sendKey() { sendCommand?() }
    @objc private func sendOnlyKey() { sendOnlyCommand?() }
    @objc private func cancelKey() { cancelCommand?() }
    @objc private func linkKey() { perform(.link) }
    @objc private func strikeKey() { perform(.style(.strike)) }
    @objc private func numberKey() { perform(.list(.number)) }
    @objc private func bulletKey() { perform(.list(.bullet)) }
    @objc private func quoteKey() { perform(.quote) }
    @objc private func indentKey() { perform(.indent) }
    @objc private func outdentKey() { perform(.outdent) }
    @objc private func clearKey() { perform(.clear) }

    // MARK: Paste

    // UIKit reads the pasteboard for the user's paste: a read of the app's own is refused unless the user allows it
    // each time. Each item comes to `transform` and goes in through `performPasteOf`.

    /// An item as plain text, link, or pasted image/PDF attachment: over selected text, a URL makes a link;
    /// plain text inserts cleanly; pasted images or PDFs attach via `onPasteImage`.
    public func textPasteConfigurationSupporting(_ s: any UITextPasteConfigurationSupporting, transform item: any UITextPasteItem) {
        let box = PasteItem(item), overText = selectedRange.length > 0
        let pasteAttachment = onPasteImage
        Task { @MainActor in
            let link = await Self.load(URL.self, box)?.absoluteString
            let text = await Self.load(String.self, box)
            if let chosen = overText && link.flatMap(ComposeLink.pasted) != nil ? link : (text ?? link) {
                box.item.setResult(string: chosen)
                return
            }
            if let pasteAttachment, let image = await Self.loadImage(box) {
                pasteAttachment(image.data, image.name, image.mime)
                box.item.setNoResult()
                return
            }
            if let pasteAttachment, let pdf = await Self.loadPDF(box) {
                pasteAttachment(pdf.data, pdf.name, "application/pdf")
                box.item.setNoResult()
                return
            }
            box.item.setNoResult()
        }
    }

    private static func loadImage(_ box: PasteItem) async -> (data: Data, name: String, mime: String)? {
        let provider = box.item.itemProvider
        guard provider.canLoadObject(ofClass: UIImage.self) else { return nil }
        let suggested = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return await withCheckedContinuation { c in
            _ = provider.loadObject(ofClass: UIImage.self) { object, _ in
                guard let image = object as? UIImage else { return c.resume(returning: nil) }
                let stamp = Int(Date().timeIntervalSince1970)
                let base = (suggested?.isEmpty == false ? suggested! : "image-\(stamp)")
                if let png = image.pngData(), png.count <= 2 * 1024 * 1024 {
                    let name = base.lowercased().hasSuffix(".png") ? base : "\(base).png"
                    c.resume(returning: (png, name, "image/png"))
                } else if let jpg = image.jpegData(compressionQuality: 0.85) {
                    let name = base.lowercased().hasSuffix(".jpg") || base.lowercased().hasSuffix(".jpeg") ? base : "\(base).jpg"
                    c.resume(returning: (jpg, name, "image/jpeg"))
                } else {
                    c.resume(returning: nil)
                }
            }
        }
    }

    private static func loadPDF(_ box: PasteItem) async -> (data: Data, name: String)? {
        let provider = box.item.itemProvider
        let id = UTType.pdf.identifier
        guard provider.hasItemConformingToTypeIdentifier(id) else { return nil }
        let suggested = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return await withCheckedContinuation { c in
            _ = provider.loadDataRepresentation(forTypeIdentifier: id) { data, _ in
                guard let data, !data.isEmpty else { return c.resume(returning: nil) }
                let base = (suggested?.isEmpty == false ? suggested! : "document-\(Int(Date().timeIntervalSince1970))")
                let name = base.lowercased().hasSuffix(".pdf") ? base : "\(base).pdf"
                c.resume(returning: (data, name))
            }
        }
    }

    /// The pasted text, by the editor's rules (`pasteText`).
    public func textPasteConfigurationSupporting(_ s: any UITextPasteConfigurationSupporting, performPasteOf attributedString: NSAttributedString,
                                                 to textRange: UITextRange) -> UITextRange {
        let from = offset(from: beginningOfDocument, to: textRange.start), to = offset(from: beginningOfDocument, to: textRange.end)
        selectedRange = NSRange(location: from, length: max(0, to - from))
        pasteText(attributedString.string)
        let end = position(from: beginningOfDocument, offset: NSMaxRange(selectedRange)) ?? endOfDocument
        return self.textRange(from: end, to: end) ?? textRange
    }

    public func textPasteConfigurationSupporting(_ s: any UITextPasteConfigurationSupporting, shouldAnimatePasteOf attributedString: NSAttributedString,
                                                 to textRange: UITextRange) -> Bool { false }

    private static func load<T: _ObjectiveCBridgeable & Sendable>(_ type: T.Type, _ box: PasteItem) async -> T? where T._ObjectiveCType: NSItemProviderReading {
        guard box.item.itemProvider.canLoadObject(ofClass: type) else { return nil }
        return await withCheckedContinuation { c in
            _ = box.item.itemProvider.loadObject(ofClass: type) { value, _ in c.resume(returning: value) }
        }
    }

    override public func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) {
            return isEditable && (UIPasteboard.general.hasStrings || UIPasteboard.general.hasURLs || (onPasteImage != nil && UIPasteboard.general.hasImages))
        }
        if action == #selector(pasteAndMatchStyle(_:)) { return false }
        return super.canPerformAction(action, withSender: sender)
    }

    /// Pasted text: an address over selected text makes a link; anything else goes in as plain text.
    public func pasteText(_ s: String?, link: String? = nil) {
        guard isEditable else { return }
        paste(text: s, link: link)
    }
}

/// A paste item, handed from UIKit's paste to the loads of its text and link.
private final class PasteItem: @unchecked Sendable {
    let item: any UITextPasteItem
    init(_ item: any UITextPasteItem) { self.item = item }
}

/// The bar above the keyboard: bold, italic, underline, strikethrough; bulleted and numbered list, quote, indentation;
/// link and remove formatting. What is on for the selection shows on. Where the screen is too narrow for all of them
/// (an upright iPhone, the Duo's outer screen), strikethrough, indentation and remove formatting move into a `•••`
/// menu at the end, so the link button is always in sight.
final class PhoneFormatBar: UIInputView {
    var state = FormatState() { didSet { if state != oldValue { update() } } }
    private let run: (FormatCommand) -> Void
    private var buttons: [(FormatCommand, UIButton)] = []
    /// On a narrow screen the bar has two pages: the everyday commands, and the secondary ones behind the More button.
    private var primary: [UIButton] = [], secondary: [UIButton] = []
    private var more: UIButton!
    private let stack = UIStackView()
    private var compact: Bool?
    private var secondPage = false
    /// Keeps the More button where it was when the shorter second page shows.
    private let spacer = UIView()
    private var pageWidth: NSLayoutConstraint!
    /// The text it formats. The keyboard spans the screen, which can be wider than the text, such as the composer
    /// sheet on an open Duo: the bar then lines up with the text rather than the screen's edge.
    weak var host: UIView?
    private var glassView: UIVisualEffectView!
    private var leading: NSLayoutConstraint!, trailing: NSLayoutConstraint!
    private static let buttonWidth: CGFloat = 44, spacing: CGFloat = 2

    private struct Item {
        let command: FormatCommand, symbol: String, label: String
        /// On the second page on a narrow screen.
        var secondary = false
    }

    init(run: @escaping (FormatCommand) -> Void) {
        self.run = run
        super.init(frame: CGRect(x: 0, y: 0, width: 375, height: 60), inputViewStyle: .default)
        allowsSelfSizing = true
        backgroundColor = .clear
        stack.axis = .horizontal
        stack.spacing = Self.spacing
        stack.alignment = .center
        let groups: [[Item]] = [
            [Item(command: .style(.bold), symbol: "bold", label: "Bold"), Item(command: .style(.italic), symbol: "italic", label: "Italic"),
             Item(command: .style(.underline), symbol: "underline", label: "Underline"),
             Item(command: .style(.strike), symbol: "strikethrough", label: "Strikethrough", secondary: true)],
            [Item(command: .list(.bullet), symbol: "list.bullet", label: "Bulleted List"),
             Item(command: .list(.number), symbol: "list.number", label: "Numbered List"), Item(command: .quote, symbol: "text.quote", label: "Quote"),
             Item(command: .outdent, symbol: "decrease.indent", label: "Outdent", secondary: true),
             Item(command: .indent, symbol: "increase.indent", label: "Indent", secondary: true)],
            [Item(command: .link, symbol: "link", label: "Link"), Item(command: .clear, symbol: "eraser", label: "Remove Formatting", secondary: true)],
        ]
        for (k, group) in groups.enumerated() {
            if k > 0 {
                let rule = UIView()
                rule.backgroundColor = .separator
                rule.translatesAutoresizingMaskIntoConstraints = false
                rule.widthAnchor.constraint(equalToConstant: 1).isActive = true
                rule.heightAnchor.constraint(equalToConstant: 20).isActive = true
                stack.addArrangedSubview(rule)
            }
            for item in group {
                let c = item.command
                let b = Self.button(item.symbol, label: item.label, action: UIAction { [weak self] _ in self?.run(c) })
                buttons.append((c, b))
                if item.secondary { secondary.append(b) } else { primary.append(b) }
                stack.addArrangedSubview(b)
            }
        }
        // A page of buttons rather than a menu: their state shows, and one tap applies each.
        more = Self.button("ellipsis", label: "More Formatting", action: UIAction { [weak self] _ in self?.turnPage() })
        more.isHidden = true
        spacer.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
        spacer.isHidden = true
        stack.addArrangedSubview(spacer)
        stack.addArrangedSubview(more)
        pageWidth = stack.widthAnchor.constraint(greaterThanOrEqualToConstant: 0)
        // A glass capsule like the keyboard's, tinted with the active theme's raised surface so text doesn't read through.
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = UIColor(Theme.raised).withAlphaComponent(0.82)
        let glass = UIVisualEffectView(effect: effect)
        glass.cornerConfiguration = .capsule()
        glass.clipsToBounds = true
        glass.translatesAutoresizingMaskIntoConstraints = false
        glassView = glass
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        glass.contentView.addSubview(scroll)
        addSubview(glass)
        let fits = glass.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: 16)
        fits.priority = .defaultHigh
        leading = glass.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8)
        trailing = glass.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8)
        NSLayoutConstraint.activate([
            leading, trailing,
            fits,
            glass.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            glass.heightAnchor.constraint(equalToConstant: 50),
            scroll.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        update()
    }

    required init?(coder: NSCoder) { nil }

    func refreshTheme() {
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = UIColor(Theme.raised).withAlphaComponent(0.82)
        glassView?.effect = effect
        update()
    }

    private static func button(_ symbol: String, label: String, action: UIAction?) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        config.baseForegroundColor = UIColor(Theme.secondary)
        config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10)
        let b = UIButton(configuration: config, primaryAction: action)
        b.accessibilityLabel = label
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(greaterThanOrEqualToConstant: buttonWidth).isActive = true
        b.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return b
    }

    override func layoutSubviews() {
        var left = safeAreaInsets.left + 8, right = safeAreaInsets.right + 8
        if let host, let space = host.window?.windowScene?.screen.coordinateSpace, window != nil {
            let text = host.convert(host.bounds, to: space), me = convert(bounds, to: space)
            left = max(left, text.minX - me.minX - 16)
            right = max(right, me.maxX - text.maxX - 16)
        }
        leading.constant = left
        trailing.constant = -right
        // Everything in one row when it fits between the glass's margins; otherwise the secondary commands go to a
        // second page.
        let room = bounds.width - left - right - 16
        let all = buttons.count, rules = 2
        let full = CGFloat(all) * Self.buttonWidth + CGFloat(rules) + CGFloat(all + rules - 1) * Self.spacing
        let narrow = full > room
        // The first page: the everyday buttons, both rules and the More button.
        let page = CGFloat(primary.count + 1) * Self.buttonWidth + CGFloat(rules) + CGFloat(primary.count + rules) * Self.spacing
        pageWidth.constant = page
        if narrow != compact {
            compact = narrow
            if !narrow { secondPage = false }
            arrange()
            update()
        }
        super.layoutSubviews()
    }

    private func arrange() {
        let narrow = compact == true
        for b in primary { b.isHidden = narrow && secondPage }
        for b in secondary { b.isHidden = narrow && !secondPage }
        more.isHidden = !narrow
        spacer.isHidden = !(narrow && secondPage)
        pageWidth.isActive = narrow
    }

    private func turnPage() {
        secondPage.toggle()
        UIView.transition(with: stack, duration: 0.18, options: .transitionCrossDissolve) { self.arrange() }
        update()
    }

    private func update() {
        func paint(_ b: UIButton, on: Bool) {
            var config = b.configuration ?? .plain()
            config.baseForegroundColor = on ? EditorLook.accent : UIColor(Theme.secondary)
            config.background.backgroundColor = on ? EditorLook.accent.withAlphaComponent(0.14) : .clear
            config.background.cornerRadius = 8
            b.configuration = config
            b.accessibilityTraits = on ? [.button, .selected] : .button
        }
        for (c, b) in buttons {
            let on: Bool
            switch c {
            case let .style(s): on = state.styles.contains(s)
            case let .list(k): on = state.list == k
            case .quote: on = state.quote
            case .link: on = state.link
            default: on = false
            }
            paint(b, on: on)
        }
        // The More button is on while its page shows, and on the first page while the hidden strikethrough is.
        paint(more, on: compact == true && (secondPage || state.styles.contains(.strike)))
    }
}
#endif
