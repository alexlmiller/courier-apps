#if os(iOS)
import MailCore
import MailUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The iPhone composer (PhoneCompose artboard), in a full-height sheet: Cancel and Send on top, then To, one
/// "Cc/Bcc, From" line that opens into those rows, the subject, and the text with a reply's quote folded under
/// `•••`. It opens ready to type: in To when nobody is addressed yet, such as a forward, otherwise in the text,
/// where a new reply starts at the top. Cancel on a draft with something typed asks Delete Draft or Save Draft; on an
/// untouched one it closes and keeps nothing. A swipe down keeps the draft.
struct PhoneComposer: View {
    @Environment(AppState.self) private var app
    /// An iPhone turned sideways: the keyboard leaves little height, so the top bar sits tighter.
    @Environment(\.verticalSizeClass) private var heightClass
    @State private var session: ComposerSession
    /// Cc, Bcc and From as rows of their own; otherwise one line names the From address.
    @State private var showDetails: Bool
    @FocusState private var field: Field?
    /// Bumped to put the cursor in the text.
    @State private var textFocus = 0
    @State private var editor = PhoneEditorHandle()
    /// The link prompt: open, the link it edits, whether it asks for the text too, and what is typed.
    @State private var linking = false
    @State private var linkEditing: LinkSpan?
    @State private var linkNeedsText = false
    @State private var linkURL = ""
    @State private var linkText = ""
    @State private var pickingFiles = false
    @State private var askingToKeep = false
    let close: () -> Void

    enum Field: Hashable { case to, cc, bcc, subject }

    init(model: AccountModel, draft: Draft, close: @escaping () -> Void) {
        _session = State(initialValue: ComposerSession(model: model, draft: draft, chips: false, foldQuote: draft.forwardOf == nil))
        _showDetails = State(initialValue: !draft.cc.isEmpty || !(draft.bcc ?? []).isEmpty)
        self.close = close
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                fields.disabled(session.sending)
                message
            }
        }
        .scrollDismissesKeyboard(.interactively)
        // Text scrolled up goes under Cancel and Send behind the system's hard edge, which keeps them legible over it.
        .safeAreaBar(edge: .top) {
            VStack(spacing: 0) {
                top
                // Under Send, where it is seen whatever is scrolled into view.
                if let error = session.model.lastError {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
                        Text(error).foregroundStyle(Theme.ink).frame(maxWidth: .infinity, alignment: .leading)
                        Button { session.model.lastError = nil } label: {
                            Image(systemName: "xmark").foregroundStyle(Theme.secondary).frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain).accessibilityLabel("Dismiss")
                    }
                    .scaledFont(14)
                    .padding(.leading, 24).padding(.trailing, 8)
                    .background(Theme.danger.opacity(0.1))
                }
            }
        }
        .scrollEdgeEffectStyle(.hard, for: .top)
        .background(Theme.ground)
        // A swipe down while a send is out would close on a send whose outcome is not in yet.
        .interactiveDismissDisabled(session.sending)
        .onAppear {
            app.composerSession = session
            // A new composer shows only its own errors, not one left from earlier work.
            session.model.lastError = nil
            // In a sheet still coming up, focus set at once can be dropped: set it now and again once it has settled.
            DispatchQueue.main.async { focusFirstEmpty() }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(450))
                if field == nil { focusFirstEmpty() }
            }
        }
        .onDisappear {
            if app.composerSession === session { app.composerSession = nil }
            session.close()
        }
        .onChange(of: app.composerFocus) { textFocus += 1 }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { session.attach(urls: urls) }
        }
        .alert(linkEditing == nil ? "Add a link" : "Edit link", isPresented: $linking) {
            if linkNeedsText { TextField("Text", text: $linkText) }
            TextField("https://example.com or an address", text: $linkURL)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            // An address that is not a link changes nothing: only Remove takes a link away.
            Button("Apply") { applyLink(ComposeLink.url(linkURL), removing: false) }
            if linkEditing != nil { Button("Remove", role: .destructive) { applyLink(nil, removing: true) } }
            Button("Cancel", role: .cancel) { editor.view?.becomeFirstResponder() }
        }
    }

    /// The link button and ⌘K: the address of a link over the selection, or of the one the cursor is in; with nothing
    /// selected, its text too.
    private func startLink() {
        guard let v = editor.view else { return }
        linkEditing = v.selectedLink
        linkNeedsText = v.selectedRange.length == 0 && linkEditing == nil
        linkURL = linkEditing?.url ?? ""
        linkText = ""
        linking = true
    }

    private func applyLink(_ url: String?, removing: Bool) {
        guard let v = editor.view else { return }
        v.becomeFirstResponder()
        if url == nil, !removing || linkEditing == nil { return } // an address no link may have: nothing changes
        let text = linkText.trimmingCharacters(in: .whitespaces)
        if url != nil, linkNeedsText, text.isEmpty { return }
        v.applyLink(url, text: linkNeedsText ? text : nil)
    }

    // MARK: Parts

    /// Cancel, not while a send is out.
    private var top: some View {
        HStack {
            Button {
                if session.edited { askingToKeep = true } else { close() }
            } label: {
                Text("Cancel").scaledFont(17).foregroundStyle(Theme.secondary)
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(session.sending)
            .confirmationDialog("", isPresented: $askingToKeep, titleVisibility: .hidden) {
                Button("Delete Draft", role: .destructive) {
                    session.discard()
                    close()
                }
                Button("Save Draft") { close() }
            }
            Spacer(minLength: 8)
            if session.model.tracksOpens {
                Button { session.tracks.toggle() } label: {
                    Image(systemName: session.tracks ? "checkmark.circle.fill" : "checkmark.circle")
                        .scaledFont(17, weight: .medium)
                        .foregroundStyle(session.tracks ? Theme.ink : Theme.secondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .accessibilityLabel(session.tracks ? "Tracking opens" : "Not tracking opens")
            }
            Button { pickingFiles = true } label: {
                if session.uploadingAttachment {
                    ProgressView().controlSize(.small).frame(width: 44, height: 44)
                } else {
                    Image(systemName: "paperclip")
                        .scaledFont(17, weight: .medium)
                        .foregroundStyle(Theme.secondary)
                        .frame(width: 44, height: 44)
                }
            }
            .buttonStyle(.plain)
            .disabled(session.model.context.isSample || session.sending || session.uploadingAttachment)
            .accessibilityLabel("Attach files")
            // Keep plain Send in reach when the primary action also finishes the conversation.
            HStack(spacing: 0) {
                Button { send() } label: {
                    ViewThatFits(in: .horizontal) {
                        Text(session.sending ? "Sending…" : session.primarySendLabel).fixedSize()
                        if session.thread != nil {
                            HStack(spacing: 4) { Text("Send"); Image(systemName: "checkmark") }.fixedSize()
                        }
                        Image(systemName: "paperplane.fill")
                    }
                        .accessibilityLabel(session.primarySendLabel)
                        .scaledFont(17, weight: .semibold).foregroundStyle(Theme.ground)
                        .padding(.leading, 14).padding(.trailing, session.thread != nil ? 6 : 14)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if session.thread != nil {
                    Rectangle().fill(Theme.ground.opacity(0.3)).frame(width: 1, height: 22)
                    Menu {
                        Button { send(done: false) } label: { Label("Send", systemImage: "paperplane") }
                    } label: {
                        Image(systemName: "chevron.down").scaledFont(13, weight: .bold).foregroundStyle(Theme.ground)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .menuIndicator(.hidden)
                    .accessibilityLabel("Send Options")
                }
            }
            .background(Theme.ink, in: Capsule().inset(by: 2))
            .disabled(session.sending || !session.model.access.canSend)
            if !session.model.access.canSend { Text("Draft only").font(.caption) }
        }
        .padding(.leading, 24).padding(.trailing, 16).padding(.vertical, heightClass == .compact ? 4 : 10)
    }

    private var fields: some View {
        @Bindable var s = session
        return VStack(alignment: .leading, spacing: 0) {
            row("To") { recipients(text: $s.toText, field: .to) }
            if field == .to {
                let matches = s.recipientSuggestions(for: .to)
                if !matches.isEmpty {
                    RecipientSuggestionsView(suggestions: matches) { addr in
                        s.pickRecipient(addr, for: .to, asChip: false)
                    }
                    .padding(.horizontal, 20).padding(.vertical, 6)
                }
            }
            if showDetails {
                row("Cc") { recipients(text: $s.ccText, field: .cc) }
                if field == .cc {
                    let matches = s.recipientSuggestions(for: .cc)
                    if !matches.isEmpty {
                        RecipientSuggestionsView(suggestions: matches) { addr in
                            s.pickRecipient(addr, for: .cc, asChip: false)
                        }
                        .padding(.horizontal, 20).padding(.vertical, 6)
                    }
                }
                row("Bcc") { recipients(text: $s.bccText, field: .bcc) }
                if field == .bcc {
                    let matches = s.recipientSuggestions(for: .bcc)
                    if !matches.isEmpty {
                        RecipientSuggestionsView(suggestions: matches) { addr in
                            s.pickRecipient(addr, for: .bcc, asChip: false)
                        }
                        .padding(.horizontal, 20).padding(.vertical, 6)
                    }
                }
            }
            if showDetails || session.model.record.isShared {
                // Always show the actual shared sender, including on replies and reopened drafts.
                row("From") {
                    from
                    if !showDetails {
                        Spacer(minLength: 8)
                        Button("Cc/Bcc") {
                            showDetails = true
                            field = .cc
                        }
                        .fixedSize()
                        .scaledFont(16).foregroundStyle(Theme.secondary)
                    }
                }
            } else {
                details
            }
            TextField("Subject", text: $s.subject, axis: .vertical)
                .scaledFont(17, weight: .semibold).foregroundStyle(Theme.ink)
                .focused($field, equals: .subject)
                .onChange(of: s.subject) {
                    // `\r\n` is one Character, not `\n`: any line break counts.
                    if s.subject.contains(where: \.isNewline) {
                        s.subject = String(s.subject.filter { !$0.isNewline })
                        textFocus += 1
                    }
                    s.changed()
                }
                .padding(.horizontal, 24).padding(.top, 14)
        }
    }

    /// A field row: its grey label in a 56 pt column, the content, and a hairline under it.
    private func row(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        // Top, not baseline: an empty multi-line field has no baseline and would drop below its label.
        HStack(alignment: .top, spacing: 0) {
            Text(label).scaledFont(16).foregroundStyle(Theme.secondary).frame(width: 56, alignment: .leading)
            content()
        }
        .padding(.horizontal, 24).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 0.5) }
    }

    /// "Cc/Bcc, From: alex@…" on one line; a tap opens it into the Cc, Bcc and From rows.
    private var details: some View {
        Button {
            showDetails = true
            field = .cc
        } label: {
            Text("Cc/Bcc, From: \(session.identityRemoved ? Self.removedFrom : session.fromAddress ?? "")")
                .scaledFont(16).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                .padding(.horizontal, 24).padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 0.5) }
        .accessibilityHint("Shows the Cc, Bcc and From fields")
    }

    /// Addresses as names while not being edited, as editable text once tapped.
    @ViewBuilder private func recipients(text: Binding<String>, field f: Field) -> some View {
        if field == f || text.wrappedValue.isEmpty {
            TextField("", text: text, axis: .vertical)
                .scaledFont(16).foregroundStyle(Theme.ink)
                .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($field, equals: f)
                .onChange(of: text.wrappedValue) { old, new in
                    guard new.contains(where: \.isNewline) else { return session.changed() }
                    // Return adds one line break and nothing else; anything more is a paste, over a selection or not.
                    let typedReturn = new.filter(\.isNewline).count == 1 && new.filter { !$0.isNewline } == old
                    if typedReturn {
                        // A multi-line field takes Return as a new line: here it moves on instead.
                        text.wrappedValue = old
                        focusAfter(f)
                    } else {
                        // A paste of several lines: each line is an address, so the line breaks separate them.
                        text.wrappedValue = AddressList.joiningLines(new)
                    }
                    session.changed()
                }
        } else {
            Text(Self.names(text.wrappedValue)).scaledFont(16).foregroundStyle(Theme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { field = f }
                .accessibilityAddTraits(.isButton)
        }
    }

    static let removedFrom = "Address removed, pick another"

    static func names(_ text: String) -> String {
        let list = AddressList.parse(text)
        return list.isEmpty ? text : list.map(\.displayName).joined(separator: ", ")
    }

    /// The sending address; with a choice, a menu of them, headed by why a reply's is chosen ("Dana wrote to …").
    @ViewBuilder private var from: some View {
        let ids = session.model.identities, current = session.identity?.id, removed = session.identityRemoved
        let address = Text(removed ? Self.removedFrom : session.fromAddress ?? "Unavailable").scaledFont(16)
            .foregroundStyle(removed ? Theme.danger : Theme.ink)
            .lineLimit(session.model.record.isShared ? 2 : 1).truncationMode(.middle)
        // A From removed from the account is shown as such, with the addresses left to pick from, even just one.
        if ids.count > 1 || removed {
            let choices = ForEach(ids, id: \.id) { i in
                Button { session.identityId = i.id } label: {
                    if i.id == current { Label(i.email, systemImage: "checkmark") } else { Text(i.email) }
                }
            }
            Menu {
                if let note = session.fromNote { Section(note) { choices } } else { choices }
            } label: {
                address.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            address
        }
    }

    private var message: some View {
        @Bindable var s = session
        return VStack(alignment: .leading, spacing: 12) {
            PhoneTextView(text: $s.text, format: $s.format, links: $s.links, focus: textFocus, editable: !s.sending, handle: editor,
                          onLink: startLink, onChange: s.changed)
            if !s.quote.isEmpty {
                Button {
                    // Text still being composed (an input method's marked text) is committed first, or the editor
                    // would skip reloading with the quote and the next keystroke would drop it.
                    editor.view?.unmarkText()
                    s.unfoldQuote()
                    textFocus += 1
                } label: {
                    Image(systemName: "ellipsis").scaledFont(13, weight: .bold).foregroundStyle(Theme.secondary)
                        .frame(width: 48, height: 28)
                        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 8))
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show the quoted message")
            }
            DraftAttachmentChips(session: s)
        }
        .padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 40)
    }

    // MARK: Behavior

    private func send(done: Bool? = nil) {
        // Disabling a focused UITextView during a SwiftUI update can reenter the focus graph.
        // Commit marked text and give up focus in the button action, before collecting the draft.
        if let view = editor.view, view.isFirstResponder {
            view.unmarkText()
            guard view.resignFirstResponder() else { return }
        }
        app.send(session, done: done)
    }

    /// The cursor starts where the draft needs something: the recipients, the subject of a new message, then the
    /// text.
    private func focusFirstEmpty() {
        if session.toText.isEmpty { field = .to }
        else if !session.isReply && session.subject.isEmpty { field = .subject }
        else { textFocus += 1 }
    }

    private func focusAfter(_ f: Field) {
        if f == .to && showDetails && session.ccText.isEmpty { field = .cc }
        else if f == .cc && session.bccText.isEmpty { field = .bcc }
        else if !session.isReply && session.subject.isEmpty { field = .subject }
        else { textFocus += 1 }
    }
}

/// Reaches the open text view from the composer: the link prompt's answer.
@MainActor final class PhoneEditorHandle {
    weak var view: PhoneRichTextView?
}

/// The composer's text: `PhoneRichTextView`, which grows with what is typed, inside the composer's scroll view, with
/// the format bar above the keyboard. Each change of `focus` puts the cursor in it, at the end of what was typed and
/// before trailing blank lines, which for a new reply or forward is the top.
struct PhoneTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var format: RichFormat
    @Binding var links: [LinkSpan]
    var focus: Int
    var editable = true
    let handle: PhoneEditorHandle
    var onLink: () -> Void
    var onChange: () -> Void
    /// The text's size at the text size setting.
    @ScaledMetric(relativeTo: .body) private var textSize: CGFloat = 17

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PhoneRichTextView {
        let v = PhoneRichTextView.make(textScale: textSize / 17)
        v.isScrollEnabled = false
        v.load(text, format: format, links: links)
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.accessibilityLabel = "Message"
        context.coordinator.shown = text
        handle.view = v
        wire(v, context.coordinator)
        return v
    }

    func updateUIView(_ v: PhoneRichTextView, context: Context) {
        context.coordinator.parent = self
        wire(v, context.coordinator)
        if v.isEditable != editable { v.isEditable = editable }
        // Only a change made elsewhere, such as the quote unfolded, is written back; typing never is.
        if text != context.coordinator.shown, v.markedTextRange == nil, v.text != text {
            v.load(text, format: format, links: links)
            context.coordinator.shown = text
        }
        if context.coordinator.focus != focus {
            context.coordinator.focus = focus
            DispatchQueue.main.async { [weak coordinator = context.coordinator] in
                guard v.window != nil, v.isEditable, coordinator?.parent.editable == true else { return }
                v.becomeFirstResponder()
                v.selectedRange = NSRange(location: ComposerSession.cursor(in: v.text), length: 0)
            }
        }
    }

    private func wire(_ v: PhoneRichTextView, _ c: Coordinator) {
        let onLink = onLink
        v.linkCommand = { onLink() }
        v.changed = { [weak c, weak v] in
            guard let c, let v else { return }
            c.shown = v.text
            c.parent.text = v.text
            c.parent.format = v.format
            c.parent.links = v.links
            c.parent.onChange()
            v.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PhoneRichTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        let fit = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        // Two lines before a reply's folded quote, so the fold stays in view above the format bar even on the Duo's
        // outer screen at the largest text size, and moves down as the reply grows.
        return CGSize(width: width, height: max(fit.height, 2 * uiView.lineHeight))
    }

    @MainActor final class Coordinator {
        var parent: PhoneTextView
        var focus: Int
        /// The text the view last reported or was given.
        var shown = ""

        init(_ parent: PhoneTextView) {
            self.parent = parent
            focus = parent.focus
        }
    }
}
#endif
