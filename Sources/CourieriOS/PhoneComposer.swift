#if os(iOS)
import MailCore
import MailUI
import PhotosUI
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
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var session: ComposerSession
    /// Cc, Bcc and From as rows of their own; otherwise one line names the From address.
    @State private var showDetails: Bool
    @FocusState private var field: Field?
    /// Bumped to put the cursor in the text.
    @State private var textFocus = 0
    @State private var userInteracted = false
    @State private var editor = PhoneEditorHandle()
    /// The link prompt: open, the link it edits, whether it asks for the text too, and what is typed.
    @State private var linking = false
    @State private var linkEditing: LinkSpan?
    @State private var linkNeedsText = false
    @State private var linkURL = ""
    @State private var linkText = ""
    @State private var linkValidationError: String?
    @State private var pickingFiles = false
    @State private var pickingPhotos = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var takingPhoto = false
    @State private var isDropTargeted = false
    @State private var askingToKeep = false
    @State private var schedulingSendLater = false
    @State private var pickingRemindNoReply = false
    @State private var pendingMissingAttachmentSend: (done: Bool?, sendAt: Date?)?
    let close: () -> Void

    enum Field: Hashable { case to, cc, bcc, subject }

    init(model: AccountModel, draft: Draft, close: @escaping () -> Void) {
        _session = State(initialValue: ComposerSession(model: model, draft: draft, chips: false, foldQuote: draft.forwardOf == nil))
        _showDetails = State(initialValue: !draft.cc.isEmpty || !(draft.bcc ?? []).isEmpty)
        self.close = close
    }

    private var canSend: Bool { !session.sending && session.model.access.canSend }
    private var canAttach: Bool { !session.model.context.isSample && !session.sending && !session.uploadingAttachment }

    private var addressFieldForFocus: ComposerSession.AddressField? {
        switch field {
        case .to: .to
        case .cc: .cc
        case .bcc: .bcc
        default: nil
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                fields.disabled(session.sending)
                scheduleAndReminderChips
                message
            }
        }
        .scrollDismissesKeyboard(.interactively)
        // Text scrolled up goes under Cancel and Send behind the system's hard edge, which keeps them legible over it.
        .safeAreaBar(edge: .top) {
            VStack(spacing: 0) {
                top
                if let warning = session.attachmentWarning {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.warning)
                        Text(warning).foregroundStyle(Theme.ink).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scaledFont(13.5)
                    .padding(.horizontal, 24).padding(.vertical, 8)
                    .background(Theme.warning.opacity(0.12))
                }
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
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(Theme.accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        // A swipe down while a send is out would close on a send whose outcome is not in yet.
        .interactiveDismissDisabled(session.sending)
        .userActivity(CourierActivityType.composeDraft) { activity in
            CourierHandoff.configureCompose(activity, accountId: session.model.id, draftId: session.draft.id, subject: session.subject)
        }
        .onAppear {
            app.composerSession = session
            // A new composer shows only its own errors, not one left from earlier work.
            session.model.lastError = nil
            // In a sheet still coming up, focus set at once can be dropped: retry once only if nothing took focus yet.
            DispatchQueue.main.async { focusFirstEmpty() }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(450))
                guard !userInteracted, field == nil, editor.view?.isFirstResponder != true, !session.edited else { return }
                focusFirstEmpty()
            }
        }
        .onDisappear {
            if app.composerSession === session { app.composerSession = nil }
            session.close()
        }
        .onChange(of: field) { _, now in
            if now != nil { userInteracted = true }
            session.refreshSuggestions(for: addressFieldForFocus)
        }
        .onChange(of: session.toText) { _, _ in if field == .to { session.refreshSuggestions(for: .to) } }
        .onChange(of: session.ccText) { _, _ in if field == .cc { session.refreshSuggestions(for: .cc) } }
        .onChange(of: session.bccText) { _, _ in if field == .bcc { session.refreshSuggestions(for: .bcc) } }
        .onChange(of: app.composerFocus) { textFocus += 1 }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                session.attach(urls: urls)
                Haptics.light()
            }
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $selectedPhotos, maxSelectionCount: 10, matching: .any(of: [.images, .videos]))
        .onChange(of: selectedPhotos) { _, items in
            guard !items.isEmpty else { return }
            selectedPhotos = []
            attachPhotos(items)
        }
        .fullScreenCover(isPresented: $takingPhoto) {
            CameraPicker { image in
                takingPhoto = false
                guard let image, let jpg = image.jpegData(compressionQuality: 0.85) else { return }
                let name = "photo-\(Int(Date().timeIntervalSince1970)).jpg"
                session.attach(data: jpg, name: name, contentType: "image/jpeg")
                Haptics.light()
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $schedulingSendLater) {
            ComposerScheduleSheet(title: "Send Later", mode: .sendLater) { when in
                schedulingSendLater = false
                session.scheduledSendAt = when
                attemptSend(done: nil, sendAt: when)
            }
            .tint(Theme.ink)
        }
        .sheet(isPresented: $pickingRemindNoReply) {
            ComposerScheduleSheet(title: "Remind If No Reply", mode: .remindIfNoReply) { when in
                pickingRemindNoReply = false
                session.remindIfNoReply = when
                Haptics.light()
            }
            .tint(Theme.ink)
        }
        .alert("Did you forget an attachment?", isPresented: Binding(
            get: { pendingMissingAttachmentSend != nil },
            set: { if !$0 { pendingMissingAttachmentSend = nil } }
        )) {
            Button("Attach File") {
                pendingMissingAttachmentSend = nil
                pickingFiles = true
            }
            Button("Send Anyway") {
                if let pending = pendingMissingAttachmentSend {
                    pendingMissingAttachmentSend = nil
                    performSend(done: pending.done, sendAt: pending.sendAt)
                }
            }
            Button("Cancel", role: .cancel) { pendingMissingAttachmentSend = nil }
        } message: {
            Text("Your message mentions an attachment, but no files are attached.")
        }
        .alert(linkEditing == nil ? "Add a link" : "Edit link", isPresented: $linking) {
            if linkNeedsText { TextField("Text", text: $linkText) }
            TextField("https://example.com or an address", text: $linkURL)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Apply") { validateAndApplyLink() }
            if linkEditing != nil { Button("Remove", role: .destructive) { applyLink(nil, removing: true) } }
            Button("Cancel", role: .cancel) {
                linkValidationError = nil
                editor.view?.becomeFirstResponder()
            }
        } message: {
            if let linkValidationError {
                Text(linkValidationError)
            }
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
        linkValidationError = nil
        linking = true
    }

    private func validateAndApplyLink() {
        let trimmedText = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        if linkNeedsText && trimmedText.isEmpty {
            linkValidationError = "Enter link text."
            linking = true
            return
        }
        guard let valid = ComposeLink.url(linkURL) else {
            linkValidationError = "Enter a valid link (http://, https://, mailto:, or a domain)."
            linking = true
            return
        }
        linkValidationError = nil
        applyLink(valid, removing: false)
    }

    private func applyLink(_ url: String?, removing: Bool) {
        guard let v = editor.view else { return }
        v.becomeFirstResponder()
        if url == nil, !removing || linkEditing == nil { return }
        let text = linkText.trimmingCharacters(in: .whitespaces)
        if url != nil, linkNeedsText, text.isEmpty { return }
        v.applyLink(url, text: linkNeedsText ? text : nil)
    }

    private func cancelComposer() {
        guard !session.sending else { return }
        if session.edited { askingToKeep = true } else { close() }
    }

    // MARK: Parts

    /// Cancel, not while a send is out.
    private var top: some View {
        let showChevron = !session.model.context.isSample || session.thread != nil
        let primaryLabel = session.sending ? "Sending…" : (session.scheduledSendAt != nil ? "Schedule" : session.primarySendLabel)
        return HStack(spacing: 4) {
            Button(action: cancelComposer) {
                Text("Cancel").scaledFont(17).foregroundStyle(Theme.secondary)
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
            .disabled(session.sending)
            .opacity(session.sending ? 0.4 : 1)
            .confirmationDialog("", isPresented: $askingToKeep, titleVisibility: .hidden) {
                Button("Delete Draft", role: .destructive) {
                    session.discard()
                    Haptics.rigid()
                    close()
                }
                Button("Save Draft") { close() }
            }
            Spacer(minLength: 4)
            if session.model.canSnooze {
                Button { pickingRemindNoReply = true } label: {
                    Image(systemName: session.remindIfNoReply != nil ? "bell.fill" : "bell")
                        .scaledFont(17, weight: .medium)
                        .foregroundStyle(session.remindIfNoReply != nil ? Theme.warning : Theme.secondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(session.sending)
                .accessibilityLabel(session.remindIfNoReply != nil ? "Reminder if no reply set" : "Remind me if no reply")
            }
            if session.model.tracksOpens {
                Button {
                    session.tracks.toggle()
                    Haptics.selection()
                } label: {
                    Image(systemName: session.tracks ? "eye.fill" : "eye.slash")
                        .scaledFont(17, weight: .medium)
                        .foregroundStyle(session.tracks ? Theme.accent : Theme.secondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .accessibilityLabel(session.tracks ? "Tracking opens" : "Not tracking opens")
            }
            attachmentMenu
            // Keep Send Later and plain Send in reach alongside the primary Send / Send & Done action.
            HStack(spacing: 0) {
                Button { attemptSend(done: nil, sendAt: session.scheduledSendAt) } label: {
                    ViewThatFits(in: .horizontal) {
                        Text(primaryLabel).fixedSize()
                        if session.scheduledSendAt != nil {
                            HStack(spacing: 4) { Image(systemName: "clock"); Text("Schedule") }.fixedSize()
                        } else if session.thread != nil {
                            HStack(spacing: 4) { Text("Send"); Image(systemName: "checkmark") }.fixedSize()
                        }
                        Image(systemName: session.scheduledSendAt != nil ? "clock.fill" : "paperplane.fill")
                    }
                    .accessibilityLabel(primaryLabel)
                    .scaledFont(17, weight: .semibold).foregroundStyle(Theme.onPrimary)
                    .padding(.leading, 14).padding(.trailing, showChevron ? 6 : 14)
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
                if showChevron {
                    Rectangle().fill(Theme.onPrimary.opacity(0.28)).frame(width: 1, height: 22)
                    Menu {
                        if session.thread != nil {
                            Button { attemptSend(done: false, sendAt: nil) } label: {
                                Label("Send", systemImage: "paperplane")
                            }
                            if session.scheduledSendAt != nil {
                                Button { attemptSend(done: true, sendAt: nil) } label: {
                                    Label(session.model.sendDoneLabel, systemImage: "checkmark.circle")
                                }
                            }
                        } else if session.scheduledSendAt != nil {
                            Button { attemptSend(done: false, sendAt: nil) } label: {
                                Label("Send Now", systemImage: "paperplane")
                            }
                        }
                        if !session.model.context.isSample {
                            Divider()
                            Button { schedulingSendLater = true } label: {
                                Label("Send Later…", systemImage: "clock")
                            }
                        }
                        if session.model.canSnooze {
                            Button { pickingRemindNoReply = true } label: {
                                Label(session.remindIfNoReply == nil ? "Remind If No Reply…" : "Change Follow-Up Reminder…", systemImage: "bell")
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.down").scaledFont(13, weight: .bold).foregroundStyle(Theme.onPrimary)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .menuIndicator(.hidden)
                    .accessibilityLabel("Send Options")
                }
            }
            .background(Theme.primary, in: Capsule().inset(by: 2))
            .opacity(canSend ? 1 : 0.4)
            .disabled(!canSend)
            if !session.model.access.canSend { Text("Draft only").font(.caption).foregroundStyle(Theme.secondary) }
        }
        .padding(.leading, 20).padding(.trailing, 16).padding(.vertical, heightClass == .compact ? 4 : 10)
    }

    private var attachmentMenu: some View {
        Menu {
            Button { pickingPhotos = true } label: {
                Label("Photo Library", systemImage: "photo.on.rectangle")
            }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button { takingPhoto = true } label: {
                    Label("Take Photo", systemImage: "camera")
                }
            }
            Button { pickingFiles = true } label: {
                Label("Choose File", systemImage: "folder")
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                if session.uploadingAttachment {
                    ProgressView().controlSize(.small).frame(width: 44, height: 44)
                } else {
                    Image(systemName: "paperclip")
                        .scaledFont(17, weight: .medium)
                        .foregroundStyle(session.attachments.isEmpty ? Theme.secondary : Theme.accent)
                        .frame(width: 44, height: 44)
                }
                if !session.attachments.isEmpty {
                    Text("\(session.attachments.count)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(Theme.accent, in: Capsule())
                        .offset(x: -4, y: 6)
                }
            }
        }
        .disabled(!canAttach)
        .opacity(canAttach ? 1 : 0.4)
        .accessibilityLabel(session.attachments.isEmpty ? "Attach" : "Attach, \(session.attachments.count) attached")
    }

    @ViewBuilder private var scheduleAndReminderChips: some View {
        if session.scheduledSendAt != nil || session.remindIfNoReply != nil {
            FlowRow(spacing: 8) {
                if let when = session.scheduledSendAt {
                    HStack(spacing: 6) {
                        Image(systemName: "clock").scaledFont(12).foregroundStyle(Theme.accent)
                        Text("Send \(RowDate.when(when))").scaledFont(13, weight: .medium).foregroundStyle(Theme.ink)
                        Button { session.scheduledSendAt = nil } label: {
                            Image(systemName: "xmark").scaledFont(10, weight: .bold).foregroundStyle(Theme.secondary)
                                .frame(minWidth: 28, minHeight: 28).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear scheduled send")
                    }
                    .padding(.leading, 10).padding(.trailing, 4)
                    .background(Theme.fill, in: Capsule())
                }
                if let remind = session.remindIfNoReply {
                    HStack(spacing: 6) {
                        Image(systemName: "bell.fill").scaledFont(12).foregroundStyle(Theme.warning)
                        Text("Remind \(RowDate.when(remind))").scaledFont(13, weight: .medium).foregroundStyle(Theme.ink)
                        Button { session.remindIfNoReply = nil } label: {
                            Image(systemName: "xmark").scaledFont(10, weight: .bold).foregroundStyle(Theme.secondary)
                                .frame(minWidth: 28, minHeight: 28).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear follow-up reminder")
                    }
                    .padding(.leading, 10).padding(.trailing, 4)
                    .background(Theme.fill, in: Capsule())
                }
            }
            .padding(.horizontal, 24).padding(.top, 10)
        }
    }

    private var fields: some View {
        @Bindable var s = session
        return VStack(alignment: .leading, spacing: 0) {
            row("To") { recipients(text: $s.toText, field: .to) }
            if field == .to, s.cachedSuggestionsField == .to, !s.cachedSuggestions.isEmpty {
                RecipientSuggestionsView(suggestions: s.cachedSuggestions) { addr in
                    s.pickRecipient(addr, for: .to, asChip: false)
                    s.refreshSuggestions(for: .to)
                }
                .padding(.horizontal, 20).padding(.vertical, 6)
            }
            if showDetails {
                row("Cc") { recipients(text: $s.ccText, field: .cc) }
                if field == .cc, s.cachedSuggestionsField == .cc, !s.cachedSuggestions.isEmpty {
                    RecipientSuggestionsView(suggestions: s.cachedSuggestions) { addr in
                        s.pickRecipient(addr, for: .cc, asChip: false)
                        s.refreshSuggestions(for: .cc)
                    }
                    .padding(.horizontal, 20).padding(.vertical, 6)
                }
                row("Bcc") { recipients(text: $s.bccText, field: .bcc) }
                if field == .bcc, s.cachedSuggestionsField == .bcc, !s.cachedSuggestions.isEmpty {
                    RecipientSuggestionsView(suggestions: s.cachedSuggestions) { addr in
                        s.pickRecipient(addr, for: .bcc, asChip: false)
                        s.refreshSuggestions(for: .bcc)
                    }
                    .padding(.horizontal, 20).padding(.vertical, 6)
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

    /// A field row: flexible label that stays on one line at standard sizes and stacks cleanly at accessibility sizes.
    private func row(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(label).scaledFont(15).foregroundStyle(Theme.secondary)
                    HStack(alignment: .top, spacing: 8) { content() }
                }
            } else {
                // Top, not baseline: an empty multi-line field has no baseline and would drop below its label.
                HStack(alignment: .top, spacing: 8) {
                    Text(label).scaledFont(16).foregroundStyle(Theme.secondary)
                        .frame(minWidth: 48, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                    content()
                }
            }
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
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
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
            PhoneTextView(
                text: $s.text, format: $s.format, links: $s.links, focus: textFocus,
                editable: !s.sending, theme: Theme.current, handle: editor,
                onLink: startLink,
                onSend: { attemptSend(done: nil, sendAt: session.scheduledSendAt) },
                onSendOnly: { attemptSend(done: false, sendAt: nil) },
                onCancel: cancelComposer,
                onPasteImage: { data, name, mime in
                    guard canAttach else { return }
                    s.attach(data: data, name: name, contentType: mime)
                    Haptics.light()
                },
                onBeginEditing: { userInteracted = true },
                onChange: s.changed
            )
            // Keep attachment chips above the folded quote so they are immediately visible.
            DraftAttachmentChips(session: s)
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
        }
        .padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 40)
    }

    // MARK: Behavior

    private func attemptSend(done: Bool?, sendAt: Date?) {
        guard canSend else { return }
        if session.mentionsMissingAttachment {
            pendingMissingAttachmentSend = (done, sendAt)
            Haptics.warning()
            return
        }
        performSend(done: done, sendAt: sendAt)
    }

    private func performSend(done: Bool? = nil, sendAt: Date? = nil) {
        // Disabling a focused UITextView during a SwiftUI update can reenter the focus graph.
        // Commit marked text and give up focus in the button action, before collecting the draft.
        if let view = editor.view, view.isFirstResponder {
            view.unmarkText()
            guard view.resignFirstResponder() else { return }
        }
        Haptics.success()
        app.send(session, done: done, sendAt: sendAt, remindIfNoReply: session.remindIfNoReply)
    }

    private func attachPhotos(_ items: [PhotosPickerItem]) {
        guard canAttach else { return }
        Task { @MainActor in
            var attachedAny = false
            for (index, item) in items.enumerated() {
                let preferredType = item.supportedContentTypes.first
                if let data = try? await item.loadTransferable(type: Data.self), !data.isEmpty {
                    let ext = preferredType?.preferredFilenameExtension ?? "jpg"
                    let mime = preferredType?.preferredMIMEType ?? "image/jpeg"
                    let name = "photo-\(Int(Date().timeIntervalSince1970))-\(index + 1).\(ext)"
                    session.attach(data: data, name: name, contentType: mime)
                    attachedAny = true
                }
            }
            if attachedAny { Haptics.light() }
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard canAttach, !providers.isEmpty else { return false }
        for provider in providers {
            if provider.canLoadObject(ofClass: URL.self) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        session.attach(urls: [url])
                        Haptics.light()
                    }
                }
            } else if provider.canLoadObject(ofClass: UIImage.self) {
                let suggested = provider.suggestedName
                _ = provider.loadObject(ofClass: UIImage.self) { obj, _ in
                    guard let image = obj as? UIImage else { return }
                    let stamp = Int(Date().timeIntervalSince1970)
                    let base = suggested?.isEmpty == false ? suggested! : "image-\(stamp)"
                    if let png = image.pngData(), png.count <= 2 * 1024 * 1024 {
                        let name = base.lowercased().hasSuffix(".png") ? base : "\(base).png"
                        Task { @MainActor in
                            session.attach(data: png, name: name, contentType: "image/png")
                            Haptics.light()
                        }
                    } else if let jpg = image.jpegData(compressionQuality: 0.85) {
                        let name = base.lowercased().hasSuffix(".jpg") ? base : "\(base).jpg"
                        Task { @MainActor in
                            session.attach(data: jpg, name: name, contentType: "image/jpeg")
                            Haptics.light()
                        }
                    }
                }
            }
        }
        return true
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

/// Sheet for Send Later (`HOLDUNTIL`) and Remind Me If No Reply inside the iPhone composer.
private struct ComposerScheduleSheet: View {
    enum Mode { case sendLater, remindIfNoReply }
    let title: String
    let mode: Mode
    let choose: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var custom = SnoozeTime.tomorrow.date(after: .now) ?? Date.now.addingTimeInterval(3600)

    var body: some View {
        NavigationStack {
            TimelineView(.everyMinute) { clock in
                let now = clock.date
                let parsed = TimeText.reminder(input, now: now)
                Form {
                    Section {
                        TextField(mode == .sendLater ? "e.g. tomorrow 9am, Fri 2pm" : "e.g. in 3 days, Mon 9am", text: $input)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .submitLabel(.done)
                            .onSubmit {
                                if let when = parsed, when > .now { choose(when) }
                            }
                        if let when = parsed, when > now {
                            Button {
                                choose(when)
                            } label: {
                                HStack {
                                    Text(mode == .sendLater ? "Schedule" : "Remind").foregroundStyle(Theme.accent).fontWeight(.semibold)
                                    Spacer()
                                    Text(when, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
                                        .font(.subheadline).foregroundStyle(Theme.secondary)
                                }
                                .frame(minHeight: 36)
                            }
                        }
                    }
                    .listRowBackground(Theme.card)
                    Section {
                        if mode == .sendLater {
                            let presets: [(String, Date)] = [
                                SnoozeTime.laterToday.date(after: now).map { ("Later today", $0) },
                                SnoozeTime.tomorrow.date(after: now).map { ("Tomorrow morning", $0) },
                                SnoozeTime.nextWeek.date(after: now).map { ("Next Monday", $0) },
                            ].compactMap { $0 }
                            ForEach(presets, id: \.0) { label, when in
                                presetRow(label, date: when)
                            }
                        } else {
                            ForEach(ReminderTime.allCases, id: \.self) { preset in
                                presetRow(preset.title.prefix(1).uppercased() + preset.title.dropFirst(), date: preset.date(after: now))
                            }
                        }
                        NavigationLink {
                            customPicker
                        } label: {
                            Label("Choose Date & Time", systemImage: "calendar.badge.clock")
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    .listRowBackground(Theme.card)
                }
                .scrollContentBackground(.hidden)
                .background(Theme.ground)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func presetRow(_ label: String, date: Date) -> some View {
        Button {
            if date > .now { choose(date) }
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(label).foregroundStyle(Theme.ink)
                    Spacer(minLength: 12)
                    Text(date, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
                        .font(.subheadline).foregroundStyle(Theme.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).foregroundStyle(Theme.ink)
                    Text(date, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
                        .font(.subheadline).foregroundStyle(Theme.secondary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    private var customPicker: some View {
        TimelineView(.everyMinute) { clock in
            Form {
                Section {
                    DatePicker("Date", selection: $custom, in: Calendar.current.startOfDay(for: clock.date)..., displayedComponents: .date)
                    DatePicker("Time", selection: $custom, displayedComponents: .hourAndMinute)
                } footer: {
                    if custom <= clock.date { Text("Choose a future time.").foregroundStyle(Theme.danger) }
                }
                .listRowBackground(Theme.card)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.ground)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(mode == .sendLater ? "Schedule" : "Set") { if custom > .now { choose(custom) } }
                        .disabled(custom <= clock.date)
                }
            }
        }
        .navigationTitle("Date & Time")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Lightweight camera wrapper for attaching a photo directly from the composer.
private struct CameraPicker: UIViewControllerRepresentable {
    let completion: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let completion: (UIImage?) -> Void
        init(completion: @escaping (UIImage?) -> Void) { self.completion = completion }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            completion(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            completion(nil)
        }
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
    var theme: MailTheme = Theme.current
    let handle: PhoneEditorHandle
    var onLink: () -> Void
    var onSend: () -> Void = {}
    var onSendOnly: () -> Void = {}
    var onCancel: () -> Void = {}
    var onPasteImage: (Data, String, String) -> Void = { _, _, _ in }
    var onBeginEditing: () -> Void = {}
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
        v.applyAppearance(textScale: textSize / 17, theme: theme)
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
                let wasEditing = v.isFirstResponder
                v.becomeFirstResponder()
                if !wasEditing {
                    v.selectedRange = NSRange(location: ComposerSession.cursor(in: v.text), length: 0)
                }
            }
        }
    }

    private func wire(_ v: PhoneRichTextView, _ c: Coordinator) {
        let onLink = onLink
        let onSend = onSend
        let onSendOnly = onSendOnly
        let onCancel = onCancel
        let onPasteImage = onPasteImage
        let onBeginEditing = onBeginEditing
        v.linkCommand = { onLink() }
        v.sendCommand = { onSend() }
        v.sendOnlyCommand = { onSendOnly() }
        v.cancelCommand = { onCancel() }
        v.onPasteImage = { data, name, mime in onPasteImage(data, name, mime) }
        v.onBeginEditing = { onBeginEditing() }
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
