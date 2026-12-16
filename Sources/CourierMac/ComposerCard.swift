import AppKit
import MailCore
import MailUI
import SwiftUI
import UniformTypeIdentifiers

/// The Mac composer (MacThread artboard): a 500 pt card floating at the bottom right of the window, over the
/// thread it answers. Recipients are chips, a reply's quote stays folded under the text, and the editor is an
/// AppKit text view that grows with what is typed (design.md "Composing"). `⌘↩` sends, `⌘⇧↩` sends and marks
/// the thread done, `Esc` closes and keeps the draft.
struct ComposerCard: View {
    @Environment(AppState.self) private var app
    @State private var session: ComposerSession
    @State private var showCc: Bool
    @State private var showBcc: Bool
    @State private var editorHeight: CGFloat = 0
    /// The recipient suggestion ↑ and ↓ have moved to, which Return or Tab takes.
    @State private var suggestion: Int?
    /// Bumped to put the cursor in the editor.
    @State private var editorFocus = 0
    @State private var formatState = FormatState()
    /// The selection's first line in the editor, while text is selected: where the format bar goes.
    @State private var selection: CGRect?
    @State private var caret = CGRect.zero
    @Environment(\.colorScheme) private var scheme
    @State private var linking = false
    @State private var editorHandle = EditorHandle()
    @FocusState private var field: Field?
    /// Bumped to put the cursor in To, Cc or Bcc.
    @State private var toFocus = 0
    @State private var ccFocus = 0
    @State private var bccFocus = 0
    @State private var pickingFiles = false
    @State private var askingToKeep = false
    let onClose: () -> Void

    enum Field: Hashable { case subject }

    /// Under the conversation it answers (MailReply artboard), full column width, instead of floating.
    var inline = false
    /// The tallest the text may grow: less in a short window, so the floating card keeps its header on screen.
    var editorMax: CGFloat = 320

    init(model: AccountModel, draft: Draft, inline: Bool = false, editorMax: CGFloat = 320, onClose: @escaping () -> Void) {
        self.inline = inline
        self.editorMax = editorMax
        _session = State(initialValue: ComposerSession(model: model, draft: draft, chips: true, foldQuote: true))
        _showCc = State(initialValue: !draft.cc.isEmpty)
        _showBcc = State(initialValue: !(draft.bcc ?? []).isEmpty)
        self.onClose = onClose
    }

    static let width: CGFloat = 500

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !inline {
                header
                Rectangle().fill(Theme.cardRule).frame(height: 1)
            }
            fields.disabled(session.sending)
            Rectangle().fill(Theme.cardRule).frame(height: 1)
            editor
            DraftAttachmentChips(session: session).padding(.horizontal, 20).padding(.top, 6)
            if let error = session.model.lastError {
                Text(error).font(.system(size: 12)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20).padding(.top, 4)
            }
            footer
        }
        .frame(width: inline ? nil : Self.width)
        .frame(maxWidth: inline ? .infinity : nil)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius).strokeBorder(inline ? Theme.edge : Theme.raisedEdge))
        .shadow(color: .black.opacity(inline ? 0.06 : 0.18), radius: inline ? 10 : 15, y: inline ? 6 : 8)
        .confirmationDialog("Save this draft?", isPresented: $askingToKeep) {
            Button("Save Draft") { onClose() }
            Button("Delete Draft", role: .destructive) {
                session.discard()
                onClose()
            }
            Button("Cancel", role: .cancel) {}
        }
        .onAppear {
            app.composerSession = session
            // A new composer shows only its own errors, not one left from earlier work.
            session.model.lastError = nil
            focusFirstEmpty()
        }
        .onDisappear {
            if app.composerSession === session { app.composerSession = nil }
            session.close()
        }
        .onChange(of: app.composerFocus) { editorFocus += 1 }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { session.attach(urls: urls) }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in session.attach(urls: [url]) }
                }
            }
            return !providers.isEmpty
        }
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
            Spacer(minLength: 12)
            closeButton
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var fields: some View {
        @Bindable var s = session
        return VStack(alignment: .leading, spacing: 0) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 0, verticalSpacing: 8) {
                GridRow {
                    label("To")
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        RecipientField(chips: $s.toChips, text: $s.toText, focus: toFocus,
                                       commit: { s.commit(.to) }, changed: s.changed,
                                       step: { stepSuggestion($0, .to) }, take: { takeSuggestion(.to) })
                        if !showCc {
                            Button("Cc") { showCc = true; ccFocus += 1 }
                                .buttonStyle(.plain).foregroundStyle(Theme.secondary)
                        }
                        if !showBcc {
                            Button("Bcc") { showBcc = true; bccFocus += 1 }
                                .buttonStyle(.plain).foregroundStyle(Theme.secondary)
                        }
                        // Inline, with no title bar: closing sits at the end of the first row.
                        if inline { closeButton }
                    }
                }
                if showCc {
                    GridRow {
                        label("Cc")
                        RecipientField(chips: $s.ccChips, text: $s.ccText, focus: ccFocus,
                                       commit: { s.commit(.cc) }, changed: s.changed,
                                       step: { stepSuggestion($0, .cc) }, take: { takeSuggestion(.cc) })
                    }
                }
                if showBcc {
                    GridRow {
                        label("Bcc")
                        RecipientField(chips: $s.bccChips, text: $s.bccText, focus: bccFocus,
                                       commit: { s.commit(.bcc) }, changed: s.changed,
                                       step: { stepSuggestion($0, .bcc) }, take: { takeSuggestion(.bcc) })
                    }
                }
                if !s.isReply {
                    GridRow {
                        label("Subject")
                        TextField("", text: $s.subject)
                            .textFieldStyle(.plain)
                            .focused($field, equals: .subject)
                            .onChange(of: s.subject) { s.changed() }
                            .onSubmit { editorFocus += 1 }
                    }
                }
                GridRow {
                    label("From")
                    from
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, inline ? 14 : 16).padding(.vertical, 10)
            .onChange(of: s.toText + "\n" + s.ccText + "\n" + s.bccText) { suggestion = nil }
            // Autocomplete suggestions for whichever recipient field currently has typed text.
            if let activeField: ComposerSession.AddressField = !s.toText.isEmpty ? .to : (!s.ccText.isEmpty ? .cc : (!s.bccText.isEmpty ? .bcc : nil)) {
                let matches = s.recipientSuggestions(for: activeField)
                if !matches.isEmpty {
                    RecipientSuggestionsView(suggestions: matches, highlighted: suggestion) { addr in
                        s.pickRecipient(addr, for: activeField, asChip: true)
                        suggestion = nil
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 6)
                }
            }
        }
    }

    /// ↑ and ↓ in a recipient field move through its suggestions; false when there are none, so the key goes on.
    private func stepSuggestion(_ by: Int, _ field: ComposerSession.AddressField) -> Bool {
        let n = session.recipientSuggestions(for: field).count
        guard n > 0 else { suggestion = nil; return false }
        suggestion = suggestion.map { min(max($0 + by, 0), n - 1) } ?? (by > 0 ? 0 : n - 1)
        return true
    }

    /// Return or Tab takes the suggestion moved to; false when none is, so the key does what it did.
    private func takeSuggestion(_ field: ComposerSession.AddressField) -> Bool {
        let matches = session.recipientSuggestions(for: field)
        guard let i = suggestion, matches.indices.contains(i) else { suggestion = nil; return false }
        session.pickRecipient(matches[i], for: field, asChip: true)
        suggestion = nil
        return true
    }

    /// The artboard's 44 pt label column, wider when it has to fit "Subject".
    private func label(_ text: String) -> some View {
        Text(text).foregroundStyle(Theme.secondary).frame(width: session.isReply ? 44 : 60, alignment: .leading)
    }

    @ViewBuilder private var from: some View {
        let model = session.model
        let ids = model.identities
        let removed = session.identityRemoved
        HStack(spacing: 0) {
            // A From removed from the account is shown as such, with the addresses left to pick from, even just one.
            if ids.count > 1 || removed {
                Menu {
                    ForEach(ids, id: \.id) { i in Button(i.email) { session.identityId = i.id } }
                } label: {
                    Text(removed ? "Address removed, pick another" : session.fromAddress ?? "")
                        .foregroundStyle(removed ? Theme.danger : Theme.ink)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            } else {
                Text(session.fromAddress ?? "No sending address").lineLimit(1).truncationMode(.middle)
            }
        }
        .fontWeight(model.record.isShared ? .medium : .regular)
        .help(session.fromNote ?? "")
    }

    private var editor: some View {
        @Bindable var s = session
        return VStack(alignment: .leading, spacing: 8) {
            MailTextView(text: $s.text, format: $s.format, links: $s.links, height: $editorHeight, state: $formatState,
                         selection: $selection, caret: $caret, focus: editorFocus, editable: !s.sending, handle: editorHandle,
                         onLink: { linking = true }, onChange: s.changed)
                .frame(height: min(max(editorHeight, min(120, editorMax)), editorMax))
                .overlay(alignment: .topLeading) { formatBar }
                .popover(isPresented: $linking, attachmentAnchor: .rect(.rect(caret)), arrowEdge: .bottom) {
                    linkPrompt.preferredColorScheme(scheme)
                }
            if !s.quote.isEmpty {
                Button {
                    s.unfoldQuote()
                    editorFocus += 1
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.secondary)
                        .frame(width: 26, height: 14)
                        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("Show the quoted message")
            }
        }
        .padding(.horizontal, inline ? 14 : 16).padding(.top, 12).padding(.bottom, 6)
    }

    /// Over the selected text (over the From line for the first line of text), or under it when it has scrolled to the
    /// top; kept inside the card.
    @ViewBuilder private var formatBar: some View {
        if let r = selection, !session.sending, !linking {
            GeometryReader { g in
                let width: CGFloat = 330
                let above = r.minY - FormatBar.height - 6
                let y = above >= -48 ? above : r.maxY + 6
                let x = min(max(r.minX - 40, -8), g.size.width - width + 8)
                FormatBar(state: formatState) { editorHandle.run($0) }
                    .offset(x: x, y: y)
            }
            .transition(.opacity)
        }
    }

    private var linkPrompt: some View {
        let view = editorHandle.view
        let existing = view?.selectedLink
        let needsText = (view?.selectedRange().length ?? 0) == 0 && existing == nil
        return LinkPrompt(existing: existing, needsText: needsText, apply: { url, text in
            linking = false
            editorHandle.view?.applyLink(url, text: text)
            if let v = editorHandle.view { v.window?.makeFirstResponder(v) }
        }, cancel: {
            linking = false
            if let v = editorHandle.view { v.window?.makeFirstResponder(v) }
        })
    }

    /// The black Send with its key, Send and done, then attach and discard as icons.
    private var footer: some View {
        HStack(spacing: 8) {
            if !session.model.access.canSend {
                Text("Draft only").foregroundStyle(Theme.secondary)
            } else {
            Button { send(done: false) } label: {
                HStack(spacing: 8) { Text(session.sending ? "Sending…" : "Send"); ButtonKey("⌘↩", dark: true) }
            }
            .buttonStyle(PrimaryButtonStyle())
            .help("Send  ⌘↩")
            if session.thread != nil {
                Button(session.model.sendDoneLabel) { send(done: true) }
                    .buttonStyle(OutlineButtonStyle())
                    .help("Send, then mark the conversation done  ⌘⇧↩").accessibilityLabel(spokenLabel("Send, then mark the conversation done  ⌘⇧↩"))
            }
            }
            Spacer(minLength: 8)
            if session.model.tracksOpens {
                Button { session.tracks.toggle() } label: {
                    Image(systemName: session.tracks ? "checkmark.circle.fill" : "checkmark.circle")
                        .font(.system(size: 13)).foregroundStyle(session.tracks ? Theme.ink : Theme.tertiary)
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .help(session.tracks ? "Tracking opens  ⌘⇧O" : "Not tracking opens  ⌘⇧O").accessibilityLabel(spokenLabel(session.tracks ? "Tracking opens  ⌘⇧O" : "Not tracking opens  ⌘⇧O"))
            }
            Button { pickingFiles = true } label: {
                if session.uploadingAttachment {
                    ProgressView().controlSize(.small).frame(width: 28, height: 28)
                } else {
                    Image(systemName: "paperclip").font(.system(size: 13)).foregroundStyle(Theme.secondary)
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .disabled(session.model.context.isSample || session.uploadingAttachment)
            .help("Attach files").accessibilityLabel(spokenLabel("Attach files"))
            Button {
                session.discard()
                onClose()
            } label: {
                Image(systemName: "trash").font(.system(size: 13)).foregroundStyle(Theme.secondary)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Delete draft").accessibilityLabel(spokenLabel("Delete draft"))
            .accessibilityLabel("Delete draft")
        }
        .disabled(session.sending)
        .padding(.leading, inline ? 14 : 16).padding(.trailing, 10).padding(.top, 8).padding(.bottom, 10)
    }

    // MARK: Behavior

    /// Close and Esc: an untouched draft closes and is kept as it was (a new one, not at all); one with something
    /// typed asks Save Draft or Delete Draft.
    private var closeButton: some View {
        Button(action: requestClose) {
            Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.secondary)
                .frame(width: 18, height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .help("Close  esc").accessibilityLabel(spokenLabel("Close  esc"))
        .accessibilityLabel("Close")
    }

    private func requestClose() {
        if session.edited, !session.sending { askingToKeep = true } else { onClose() }
    }

    private var title: String {
        if session.isForward { return "Forward" }
        guard session.isReply else { return "New message" }
        let names = (session.toChips + AddressList.parse(session.toText)).map(ComposerSession.firstName)
        switch names.count {
        case 0: return "Reply"
        case 1: return "Reply to \(names[0])"
        case 2: return "Reply to \(names[0]) and \(names[1])"
        default: return "Reply to \(names[0]) and \(names.count - 1) others"
        }
    }

    /// The cursor starts where the draft needs something: the recipients, the subject, then the text.
    private func focusFirstEmpty() {
        if session.toChips.isEmpty && session.toText.isEmpty {
            toFocus += 1
        } else if !session.isReply && session.subject.isEmpty {
            // The floating card is still being attached during onAppear.
            DispatchQueue.main.async {
                guard app.composerSession === session else { return }
                field = .subject
            }
        } else {
            editorFocus += 1
        }
    }

    /// `⌘↩` and `⌘⇧↩` are the Message menu's: they send from wherever the cursor is in the window.
    private func send(done: Bool) { app.send(session, done: done) }
}

/// Addresses as chips, then a field for the next one. `,`, `;`, Return or leaving the field turns what was typed
/// into chips; Delete in the empty field removes the last chip.
struct RecipientField: View {
    @Binding var chips: [EmailAddress]
    @Binding var text: String
    /// Bumped to put the cursor here.
    var focus: Int
    let commit: () -> Void
    let changed: () -> Void
    /// ↑ and ↓ through the suggestions, and Return or Tab to take one; each returns whether it used the key.
    var step: (Int) -> Bool = { _ in false }
    var take: () -> Bool = { false }
    @State private var hovered: Int?

    var body: some View {
        Flow(spacing: 6, lineSpacing: 6) {
            ForEach(Array(chips.enumerated()), id: \.offset) { i, a in chip(a, at: i) }
            AddressInput(text: $text, focus: focus, step: step, take: take) {
                if AddressList.endsAddress(text) { commit() } else { changed() }
            } removeLast: {
                guard !chips.isEmpty else { return }
                chips.removeLast()
                changed()
            } finish: {
                if !text.trimmingCharacters(in: .whitespaces).isEmpty { commit() }
            }
        }
    }

    private func chip(_ a: EmailAddress, at i: Int) -> some View {
        HStack(spacing: 4) {
            Text(a.displayName).lineLimit(1)
            if hovered == i {
                Button {
                    chips.remove(at: i)
                    hovered = nil
                    changed()
                } label: {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 2)
        .overlay(Capsule().strokeBorder(a.email.contains("@") ? Theme.chipEdge : Theme.danger, lineWidth: 1))
        .help(a.email)
        .onHover { inside in
            if inside { hovered = i } else if hovered == i { hovered = nil }
        }
    }
}

/// The field an address is typed in: an `NSTextField`, because SwiftUI's text field never sees Delete in an
/// empty field. Return and leaving the field finish the address.
struct AddressInput: NSViewRepresentable {
    @Binding var text: String
    var focus: Int
    var step: (Int) -> Bool = { _ in false }
    var take: () -> Bool = { false }
    var edited: () -> Void
    var removeLast: () -> Void
    var finish: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = NSColor(Theme.ink)
        field.cell?.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byTruncatingHead
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        if context.coordinator.focus != focus {
            context.coordinator.focus = focus
            DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 120, height: nsView.intrinsicContentSize.height)
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AddressInput
        var focus = 0

        init(_ parent: AddressInput) { self.parent = parent }

        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSTextField else { return }
            parent.text = field.stringValue
            parent.edited()
        }

        func controlTextDidEndEditing(_ note: Notification) { parent.finish() }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.deleteBackward(_:)) where textView.string.isEmpty:
                parent.removeLast()
                return true
            case #selector(NSResponder.moveDown(_:)):
                return parent.step(1)
            case #selector(NSResponder.moveUp(_:)):
                return parent.step(-1)
            case #selector(NSResponder.insertTab(_:)):
                return parent.take()
            case #selector(NSResponder.insertNewline(_:)):
                if !parent.take() { parent.finish() }
                return true
            default:
                return false
            }
        }
    }
}

/// Lays its views out in lines, wrapping when one is full. The last view takes the rest of its line, at least
/// `minLast` wide: it is the field being typed in.
struct Flow: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat
    var minLast: CGFloat = 120

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 400
        let frames = frames(width, subviews)
        return CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (v, f) in zip(subviews, frames(bounds.width, subviews)) {
            v.place(at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY), proposal: ProposedViewSize(f.size))
        }
    }

    private func frames(_ width: CGFloat, _ subviews: Subviews) -> [CGRect] {
        // Lines first, then each view centered on its line's height.
        var lines: [[(index: Int, x: CGFloat, size: CGSize)]] = [[]]
        var x: CGFloat = 0
        for (i, v) in subviews.enumerated() {
            let last = i == subviews.count - 1
            var size = v.sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if last {
                if x > 0, width - x < minLast { lines.append([]); x = 0 }
                size.width = width - x
                size.height = v.sizeThatFits(ProposedViewSize(width: size.width, height: nil)).height
            } else if x > 0, x + size.width > width {
                lines.append([])
                x = 0
            }
            lines[lines.count - 1].append((i, x, size))
            x += size.width + spacing
        }
        var out = [CGRect](repeating: .zero, count: subviews.count)
        var y: CGFloat = 0
        for line in lines where !line.isEmpty {
            let height = line.map(\.size.height).max() ?? 0
            for item in line {
                out[item.index] = CGRect(x: item.x, y: y + (height - item.size.height) / 2, width: item.size.width, height: item.size.height)
            }
            y += height + lineSpacing
        }
        return out
    }
}

/// Reaches the open editor from the card: the format bar's buttons and the link popover.
@MainActor final class EditorHandle {
    weak var view: RichTextView?

    func run(_ c: FormatCommand) {
        view?.window?.makeFirstResponder(view)
        view?.perform(c)
    }
}

/// The composer's text: `RichTextView` at 15 pt on 23 pt lines, with the formatting kept as attributes. It reports
/// the height of its text so the card grows with it, the selection's place for the format bar, and takes the cursor
/// each time `focus` changes.
struct MailTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var format: RichFormat
    @Binding var links: [LinkSpan]
    @Binding var height: CGFloat
    /// What the format bar shows; where the selection starts in this view (nil: nothing selected), and where the caret
    /// or the selection's start is, for the link prompt.
    @Binding var state: FormatState
    @Binding var selection: CGRect?
    @Binding var caret: CGRect
    var focus: Int
    var editable: Bool
    let handle: EditorHandle
    var onLink: () -> Void
    var onChange: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let view = RichTextView.make()
        view.load(text, format: format, links: links)
        view.delegate = context.coordinator
        context.coordinator.shown = text
        handle.view = view
        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        wire(view, context.coordinator)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? RichTextView else { return }
        context.coordinator.parent = self
        wire(view, context.coordinator)
        // Only a change made elsewhere, such as the quote unfolded, is written back; typing never is.
        if text != context.coordinator.shown, !view.hasMarkedText(), view.string != text {
            view.load(text, format: format, links: links)
            context.coordinator.shown = text
            context.coordinator.measure(view)
        }
        view.isEditable = editable
        if context.coordinator.focus != focus {
            context.coordinator.focus = focus
            DispatchQueue.main.async {
                view.window?.makeFirstResponder(view)
                view.setSelectedRange(NSRange(location: ComposerSession.cursor(in: view.string), length: 0))
                view.scrollRangeToVisible(view.selectedRange())
            }
        }
    }

    private func wire(_ view: RichTextView, _ c: Coordinator) {
        let onLink = onLink
        view.linkCommand = { DispatchQueue.main.async { onLink() } }
        view.stateChanged = { [weak c, weak view] s in
            // Told after the event, never inside a view update.
            DispatchQueue.main.async {
                guard let c, let view else { return }
                if c.parent.state != s { c.parent.state = s }
                c.place(view)
            }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MailTextView
        var focus = 0
        /// The text the view last reported or was given.
        var shown = ""

        init(_ parent: MailTextView) { self.parent = parent }

        func textDidChange(_ note: Notification) {
            guard let view = note.object as? RichTextView else { return }
            var s = view.string
            s.makeContiguousUTF8()
            shown = s
            parent.text = s
            parent.format = view.format
            parent.links = view.links
            parent.onChange()
            measure(view)
        }

        func textViewDidChangeSelection(_ note: Notification) {
            guard let view = note.object as? RichTextView else { return }
            place(view)
        }

        /// Where the selection starts, in this view's coordinates: the format bar's place, and the link prompt's.
        func place(_ view: RichTextView) {
            let r = view.selectedRange()
            let at = Self.rect(in: view, at: r.location)
            if parent.caret != at { parent.caret = at }
            let shown: CGRect? = r.length > 0 ? at : nil
            if parent.selection != shown { parent.selection = shown }
        }

        /// A caret-wide rect, a line high, at character `i` (after the last one at the end), in the scroll view's
        /// coordinates.
        static func rect(in view: NSTextView, at i: Int) -> CGRect {
            guard let layout = view.layoutManager, let container = view.textContainer, let scroll = view.enclosingScrollView else { return .zero }
            layout.ensureLayout(for: container)
            let s = view.string as NSString
            var r: CGRect
            if i < s.length {
                r = layout.boundingRect(forGlyphRange: NSRange(location: layout.glyphIndexForCharacter(at: i), length: 1), in: container)
            } else if s.length > 0, s.character(at: s.length - 1) != 10 {
                r = layout.boundingRect(forGlyphRange: NSRange(location: layout.glyphIndexForCharacter(at: s.length - 1), length: 1), in: container)
                r.origin.x = r.maxX
            } else {
                r = layout.extraLineFragmentRect
                if r.isEmpty { r = CGRect(x: 0, y: 0, width: 1, height: view.defaultParagraphStyle?.minimumLineHeight ?? 0) }
            }
            r.size.width = 1
            return view.convert(r.offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y), to: scroll)
        }

        func measure(_ view: NSTextView) {
            guard let layout = view.layoutManager, let container = view.textContainer, view.bounds.width > 0 else { return }
            layout.ensureLayout(for: container)
            let h = ceil(layout.usedRect(for: container).height)
            guard abs(h - parent.height) > 0.5 else { return }
            DispatchQueue.main.async { self.parent.height = h }
        }
    }
}

/// Bold, italic, underline, strikethrough; bulleted and numbered list, quote; link and remove formatting: over the
/// selected text (design.md "Composing"). What is on for the selection shows on.
struct FormatBar: View {
    let state: FormatState
    var run: (FormatCommand) -> Void

    static let height: CGFloat = 34

    var body: some View {
        HStack(spacing: 1) {
            button("bold", "Bold", "⌘B", .style(.bold), on: state.styles.contains(.bold))
            button("italic", "Italic", "⌘I", .style(.italic), on: state.styles.contains(.italic))
            button("underline", "Underline", "⌘U", .style(.underline), on: state.styles.contains(.underline))
            button("strikethrough", "Strikethrough", "⌘⇧X", .style(.strike), on: state.styles.contains(.strike))
            separator
            button("list.bullet", "Bulleted List", "⌘⇧8", .list(.bullet), on: state.list == .bullet)
            button("list.number", "Numbered List", "⌘⇧7", .list(.number), on: state.list == .number)
            button("text.quote", "Quote", "⌘⇧9", .quote, on: state.quote)
            separator
            button("link", state.link ? "Edit Link" : "Add a Link", "⌘K", .link, on: state.link)
            button("eraser", "Remove Formatting", "⌘\\", .clear, on: false)
        }
        .padding(4)
        .frame(height: Self.height)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.card).shadow(color: .black.opacity(0.14), radius: 10, y: 3))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.raisedEdge, lineWidth: 1))
        .fixedSize()
    }

    private var separator: some View { Rectangle().fill(Theme.cardRule).frame(width: 1, height: 16).padding(.horizontal, 4) }

    private func button(_ symbol: String, _ label: String, _ keys: String, _ c: FormatCommand, on: Bool) -> some View {
        Button { run(c) } label: {
            Image(systemName: symbol).font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(on ? Theme.accent : Theme.secondary)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(on ? Theme.accent.opacity(0.13) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help("\(label)  \(keys)")
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// ⌘K: the address of a link over the selection, or of the one the caret is in; with nothing selected, its text too.
struct LinkPrompt: View {
    let existing: LinkSpan?
    let needsText: Bool
    var apply: (_ url: String?, _ text: String?) -> Void
    var cancel: () -> Void
    @State private var url: String
    @State private var shown = ""
    @FocusState private var focused: Bool

    init(existing: LinkSpan?, needsText: Bool, apply: @escaping (_ url: String?, _ text: String?) -> Void, cancel: @escaping () -> Void) {
        self.existing = existing
        self.needsText = needsText
        self.apply = apply
        self.cancel = cancel
        _url = State(initialValue: existing?.url ?? "")
    }

    private var valid: String? { ComposeLink.url(url) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(existing == nil ? "Add a link" : "Edit link").font(.system(size: 13, weight: .semibold))
            if needsText {
                TextField("Text", text: $shown).textFieldStyle(.roundedBorder)
            }
            TextField("https://example.com or an address", text: $url)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(done)
            if !url.isEmpty, valid == nil {
                Text("Not a web or email address").font(.system(size: 11)).foregroundStyle(Theme.danger)
            }
            HStack {
                if existing != nil {
                    Button("Remove") { apply(nil, nil) }
                }
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Apply", action: done)
                    .keyboardShortcut(.defaultAction)
                    .disabled(valid == nil || (needsText && shown.trimmingCharacters(in: .whitespaces).isEmpty))
            }
        }
        .padding(14)
        .frame(width: 300)
        .onAppear { focused = true }
    }

    private func done() {
        guard let valid, !needsText || !shown.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        apply(valid, needsText ? shown : nil)
    }
}
