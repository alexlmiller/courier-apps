import MailCore
import SwiftUI
import UniformTypeIdentifiers

/// What a composer edits, shared by the iPhone sheet and the Mac's floating card. Every pause in typing saves the
/// draft on this device; after 5 s idle it is saved to the server (design.md "Drafts").
///
/// Recipients are chips plus the text still being typed: the iPhone sheet keeps them all as text, the Mac card
/// turns each finished address into a chip. The card shows a reply's quote folded: `text` is what the editor
/// shows and `quote` is kept below it unchanged, so `draft.body` is always `text + quote`.
@MainActor @Observable
public final class ComposerSession {
    public let model: AccountModel
    public private(set) var draft: Draft
    public var toChips: [EmailAddress]
    public var toText: String
    public var ccChips: [EmailAddress]
    public var ccText: String
    public var bccChips: [EmailAddress]
    public var bccText: String
    public var subject: String
    public var text: String
    /// The formatting and links of `text` (UTF-16 ranges), as the editor reports them.
    public var format: RichFormat
    public var links: [LinkSpan]
    public private(set) var quote: String
    /// Files sent by reference, such as a forward's attachments or newly uploaded local files.
    public private(set) var attachments: [DraftAttachment]
    /// True while one or more local files are uploading to the server's JMAP upload endpoint.
    public private(set) var uploadingAttachment = false
    /// Non-blocking size warning when attached files exceed typical mail provider limits.
    public private(set) var attachmentWarning: String?
    /// Pre-attach / total attachment size threshold for warning (25 MB).
    public static let attachmentSizeWarningBytes = 25 * 1024 * 1024
    /// Optional scheduled delivery time (`HOLDUNTIL`). Nil sends immediately.
    public var scheduledSendAt: Date?
    /// Optional follow-up reminder time if no reply arrives after sending.
    public var remindIfNoReply: Date?
    /// Async recipient autocomplete results populated off the main actor.
    public private(set) var cachedSuggestions: [EmailAddress] = []
    public private(set) var cachedSuggestionsField: AddressField?
    @ObservationIgnored private var suggestionsGeneration = 0
    public var identityId: String? {
        get { draft.identityId }
        set { draft.identityId = newValue; changed() }
    }
    /// The send asks the server to track opens (`⌘⇧O`), where it tracks them.
    public var tracks: Bool {
        get { draft.track == true }
        set { draft.track = newValue; changed() }
    }
    public private(set) var sending = false
    /// Set by Discard or once sending takes ownership of the draft. Closing then saves nothing.
    public private(set) var finished = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var pushTask: Task<Void, Never>?
    /// Not stored when the composer opened: a new message, reply or forward. Nothing is written until it is edited.
    @ObservationIgnored private let fresh: Bool
    /// The draft as it opened, to tell whether anything was typed since.
    @ObservationIgnored private var baseline = Draft()
    /// A save was asked for since the composer opened.
    @ObservationIgnored private var saved = false

    /// `chips`: finished addresses become chips (the Mac card). `foldQuote`: a reply's quote stays out of the editor.
    public init(model: AccountModel, draft: Draft, chips: Bool, foldQuote: Bool) {
        self.model = model
        self.draft = draft
        if let source = model.sourceThread(draft),
           (try? model.context.inboxEmailIds(threadIds: [source]).isEmpty) == false {
            inboxThread = source
        } else {
            inboxThread = nil
        }
        toChips = chips ? draft.to : []
        toText = chips ? "" : Self.format(draft.to)
        ccChips = chips ? draft.cc : []
        ccText = chips ? "" : Self.format(draft.cc)
        bccChips = chips ? (draft.bcc ?? []) : []
        bccText = chips ? "" : Self.format(draft.bcc ?? [])
        subject = draft.subject
        let (shown, folded) = foldQuote ? Self.splitQuote(draft.body) : (draft.body, "")
        text = shown
        quote = folded
        // `text` starts the body, so the draft's ranges stand on it; any over the folded quote are cut off.
        format = (draft.format ?? RichFormat()).fitted(to: shown)
        links = LinkSpan.fitted(draft.links ?? [], to: shown)
        attachments = draft.attachments ?? []
        fresh = !model.drafts.contains { $0.id == draft.id } && draft.serverEmailId == nil
        baseline = collected()
    }

    /// Something was typed, picked or attached since the composer opened.
    public var edited: Bool { !Self.sameContent(collected(), baseline) }

    /// A new message nothing was done to: closing it keeps nothing.
    public var untouched: Bool { fresh && !edited }

    /// True when the draft appears to mention an attachment in subject/body while no files are attached.
    public var mentionsMissingAttachment: Bool {
        Draft.mentionsMissingAttachment(subject: subject, body: text, attachmentCount: attachments.count)
    }

    nonisolated static func sameContent(_ a: Draft, _ b: Draft) -> Bool {
        a.to == b.to && a.cc == b.cc && (a.bcc ?? []) == (b.bcc ?? []) && a.subject == b.subject && a.body == b.body
            && (a.attachments ?? []) == (b.attachments ?? []) && a.identityId == b.identityId
            && a.format == b.format && (a.links ?? []) == (b.links ?? []) && (a.track ?? false) == (b.track ?? false)
    }

    public var isReply: Bool { draft.inReplyTo != nil }
    public var isForward: Bool { draft.forwardOf != nil }

    /// The message this draft answers, while its thread is the one loaded.
    public var original: MessageSummary? {
        guard let id = draft.inReplyTo else { return nil }
        return model.messages.last { $0.messageId == id }
    }

    /// Only offer Done for an inbox conversation identified by the draft, never by the current selection.
    private let inboxThread: String?
    public var thread: String? {
        guard model.access.canDismiss, model.mailboxes.contains(where: { $0.role == "archive" }) else { return nil }
        return inboxThread
    }
    public var primarySendLabel: String { thread == nil ? "Send" : model.sendDoneLabel }

    /// The identity the draft goes out from. Nil when the one picked was removed from the account: another is never
    /// shown in its place, since saving and sending stop until the user picks one (`identityRemoved`).
    public var identity: IdentityDTO? {
        guard let identityId else { return model.identities.first }
        return model.identities.first { $0.id == identityId }
    }

    /// Organizers can draft while sending is off. This label never selects a sending identity.
    public var fromAddress: String? {
        if let identity { return identity.email }
        guard model.record.isShared, identityId == nil, !model.access.canSend else { return nil }
        return model.access.primary ?? model.record.name
    }

    /// The From picked for the draft is no longer one of the account's identities: the user has to pick another.
    public var identityRemoved: Bool { identityId != nil && identity == nil && !model.identities.isEmpty }

    /// Why a reply goes out from its address, when it is the one the sender wrote to: "Dana wrote to alex@…". Shown
    /// only where the address is chosen, never as a line of its own.
    public var fromNote: String? {
        guard let identity, let o = original, let sender = o.from.first,
              (o.to + o.cc).contains(where: { $0.email.lowercased() == identity.email.lowercased() }) else { return nil }
        return "\(Self.firstName(sender)) wrote to \(identity.email)"
    }

    /// Where the cursor goes in the editor's text, in UTF-16 units: the end of the user's own text, before the blank
    /// lines it ends with. A forward's own text is what comes before the forwarded copy, so a new reply or forward
    /// starts at the top.
    public nonisolated static func cursor(in text: String) -> Int {
        let s = text as NSString
        let copy = s.range(of: AccountModel.forwardHeader)
        var end = copy.location == NSNotFound ? s.length : copy.location
        while end > 0, s.character(at: end - 1) == 10 { end -= 1 }
        return end
    }

    /// "Dana" for "Dana Whitlock <dana@…>", the address when there is no name.
    public nonisolated static func firstName(_ a: EmailAddress) -> String {
        // The name only as `displayName` lets it show: never one that names another address.
        let name = a.displayName.trimmingCharacters(in: .whitespaces)
        guard name != a.email, !name.isEmpty else { return a.email }
        return name.split(separator: " ").first.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ",")) } ?? name
    }

    /// Whether the draft has blind copies, so their field shows.
    public var hasBcc: Bool { !bccChips.isEmpty || !bccText.isEmpty }

    /// Edits count only while the draft is open to edit: not while a send is out, nor after Send or Discard finished it.
    private var editable: Bool { !finished && !sending }

    /// Turns the address being typed into a chip.
    public func commit(_ field: AddressField) {
        guard editable else { return }
        let typed = field == .to ? toText : field == .cc ? ccText : bccText
        // Two addresses run together stay as typed for the user to separate, not one chip for the last of them.
        if let joined = AddressList.ambiguous(typed).first {
            model.lastError = Self.separate(joined)
            return
        }
        switch field {
        case .to: toChips += Self.parse(toText); toText = ""
        case .cc: ccChips += Self.parse(ccText); ccText = ""
        case .bcc: bccChips += Self.parse(bccText); bccText = ""
        }
        changed()
    }

    public enum AddressField: Hashable, Sendable { case to, cc, bcc }

    /// The token currently being typed at the end of `field`, for recipient autocomplete.
    public func activeToken(for field: AddressField) -> String {
        let raw = field == .to ? toText : field == .cc ? ccText : bccText
        let tail = raw.split(separator: ",", omittingEmptySubsequences: false).last.map(String.init) ?? raw
        return tail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Emails already entered in To, Cc, or Bcc so autocomplete won't suggest duplicates.
    public func enteredEmails() -> Set<String> {
        let all = toChips + ccChips + bccChips + Self.parse(toText) + Self.parse(ccText) + Self.parse(bccText)
        return Set(all.map { $0.email.lowercased() })
    }

    /// Suggestions for the currently typed token in `field`.
    public func recipientSuggestions(for field: AddressField) -> [EmailAddress] {
        let token = activeToken(for: field)
        guard !token.isEmpty else { return [] }
        return model.context.suggestRecipients(matching: token, excluding: enteredEmails(), limit: 6)
    }

    /// Refreshes `cachedSuggestions` off the main actor so typing in recipient fields never stutters.
    public func refreshSuggestions(for field: AddressField?) {
        suggestionsGeneration += 1
        let generation = suggestionsGeneration
        guard let field else {
            cachedSuggestionsField = nil
            cachedSuggestions = []
            return
        }
        let token = activeToken(for: field)
        guard !token.isEmpty else {
            cachedSuggestionsField = field
            cachedSuggestions = []
            return
        }
        let excluded = enteredEmails()
        let ctx = model.context
        cachedSuggestionsField = field
        Task.detached(priority: .userInitiated) {
            let results = ctx.suggestRecipients(matching: token, excluding: excluded, limit: 6)
            await MainActor.run {
                guard generation == self.suggestionsGeneration else { return }
                self.cachedSuggestionsField = field
                self.cachedSuggestions = results
            }
        }
    }

    /// Inserts an autocomplete suggestion into `field` (as a chip on Mac, or replacing the trailing token on iPhone).
    public func pickRecipient(_ address: EmailAddress, for field: AddressField, asChip: Bool) {
        guard editable else { return }
        if asChip {
            switch field {
            case .to: toChips.append(address); toText = ""
            case .cc: ccChips.append(address); ccText = ""
            case .bcc: bccChips.append(address); bccText = ""
            }
        } else {
            let formatted = Self.format([address])
            func replaceTail(_ text: String) -> String {
                var parts = text.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.isEmpty { return formatted + ", " }
                parts[parts.count - 1] = formatted
                return parts.filter { !$0.isEmpty }.joined(separator: ", ") + ", "
            }
            switch field {
            case .to: toText = replaceTail(toText)
            case .cc: ccText = replaceTail(ccText)
            case .bcc: bccText = replaceTail(bccText)
            }
        }
        changed()
    }

    /// Uploads local files (from file importer or drag-and-drop) and attaches them to this draft.
    public func attach(urls: [URL]) {
        guard editable, !model.context.isSample, !urls.isEmpty else { return }
        uploadingAttachment = true
        model.lastError = nil
        let ctx = model.context
        Task {
            defer { self.uploadingAttachment = false }
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    if let fileSize = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                       fileSize > Self.attachmentSizeWarningBytes {
                        let mb = Double(fileSize) / (1024 * 1024)
                        self.attachmentWarning = String(format: "Large attachment (%.1f MB) may be rejected by some mail servers.", mb)
                    }
                    let data = try Data(contentsOf: url)
                    let name = url.lastPathComponent.isEmpty ? "attachment" : url.lastPathComponent
                    let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                    let attached = try await ctx.uploadAttachment(data: data, name: name, contentType: mime)
                    guard self.editable else { return }
                    self.attachments.append(attached)
                    self.updateAttachmentSizeWarning()
                    self.changed()
                } catch {
                    self.model.lastError = "Couldn't attach \(url.lastPathComponent): \(AccountModel.describe(error))"
                }
            }
        }
    }

    /// Uploads raw bytes (e.g. a pasted screenshot or clipboard image) and attaches them to this draft.
    public func attach(data: Data, name: String, contentType: String) {
        guard editable, !model.context.isSample, !data.isEmpty else { return }
        uploadingAttachment = true
        model.lastError = nil
        if data.count > Self.attachmentSizeWarningBytes {
            let mb = Double(data.count) / (1024 * 1024)
            attachmentWarning = String(format: "Large attachment (%.1f MB) may be rejected by some mail servers.", mb)
        }
        let ctx = model.context
        Task {
            defer { self.uploadingAttachment = false }
            do {
                let attached = try await ctx.uploadAttachment(data: data, name: name, contentType: contentType)
                guard self.editable else { return }
                self.attachments.append(attached)
                self.updateAttachmentSizeWarning()
                self.changed()
            } catch {
                self.model.lastError = "Couldn't attach \(name): \(AccountModel.describe(error))"
            }
        }
    }

    private func updateAttachmentSizeWarning() {
        let total = attachments.reduce(0) { $0 + $1.size }
        if total > Self.attachmentSizeWarningBytes {
            let mb = Double(total) / (1024 * 1024)
            attachmentWarning = String(format: "Attachments total %.1f MB — some mail servers reject messages over 25 MB.", mb)
        } else {
            attachmentWarning = nil
        }
    }

    private static func separate(_ joined: String) -> String { "Separate the addresses in “\(joined)” with commas." }

    public func remove(_ file: DraftAttachment) {
        guard editable, let i = attachments.firstIndex(of: file) else { return }
        attachments.remove(at: i)
        updateAttachmentSizeWarning()
        changed()
    }

    /// The file at `index` only: two forwarded copies of one file are equal.
    public func remove(at index: Int, _ file: DraftAttachment) {
        guard editable, attachments.indices.contains(index), attachments[index] == file else { return }
        attachments.remove(at: index)
        updateAttachmentSizeWarning()
        changed()
    }

    /// Puts the quote back in the editor, to edit it.
    public func unfoldQuote() {
        guard editable else { return }
        text += quote
        quote = ""
    }

    /// Called on every edit: saves here after a pause, and to the server after 5 s idle. Ignored while a send is out
    /// or after the draft was finished: a save then would bring the sent text back as a second draft.
    public func changed() {
        guard editable else { return }
        collect()
        // A new message is first written when something is in it.
        if untouched, !saved { return }
        saved = true
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { model.save(draft) }
        }
        pushTask?.cancel()
        pushTask = Task {
            try? await Task.sleep(for: .seconds(5))
            // Suspended, or the server asked to wait (`Retry-After`): the draft is saved here, and the resume or the
            // next sync uploads it.
            guard !Task.isCancelled, await !model.context.holdsAutomaticUploads, !Task.isCancelled else { return }
            model.pushDraft(draft.id)
        }
    }

    /// The composer went away: the draft is saved and pushed, unless a send or discard finished it.
    public func close() {
        guard Self.flushesOnClose(finished: finished, sending: sending) else { return }
        saveTask?.cancel()
        pushTask?.cancel()
        collect()
        if untouched {
            // Typed and erased again: the copy saved meanwhile goes too.
            finish()
            if saved { model.discard(draft.id) }
            return
        }
        model.save(draft)
        model.pushDraft(draft.id)
    }

    /// The app is going to the background with the composer open: what is typed is saved now rather than after the
    /// pause, so the suspension's draft upload (`AccountModel.suspend`) has it. The composer stays as it is.
    public func flush() {
        guard Self.flushesOnClose(finished: finished, sending: sending), !untouched || saved else { return }
        saveTask?.cancel()
        // The suspension uploads it, or the resume does: no timer sends it while suspended.
        pushTask?.cancel()
        collect()
        model.save(draft)
    }

    /// Deletes the draft, with Undo for a draft that had something in it.
    public func discard() {
        guard !finished, !sending else { return }
        collect()
        let stored = !fresh || saved
        let keep = !untouched
        finish()
        if stored { model.discard(draft.id) }
        if keep { model.offerUndoDiscard(draft) }
    }

    /// The card or sheet can close once the final edits are safe locally, before the first network request.
    public func send(done: Bool? = nil, sendAt: Date? = nil, remindIfNoReply: Date? = nil, onSaved: (() -> Void)? = nil) async -> Bool {
        guard model.access.canSend else { model.lastError = "Sending is unavailable. You can keep editing the draft."; return false }
        guard editable else { return false }
        guard !uploadingAttachment else { model.lastError = "Wait for the attachments to finish uploading."; return false }
        // Two addresses run together would go only to the last: the user separates them first.
        // A chip saved from such text (closed and reopened) holds it whole, and is refused the same way.
        let chips = (toChips + ccChips + bccChips).map(\.email)
        if let joined = ([toText, ccText, bccText] + chips).flatMap(AddressList.ambiguous).first {
            model.lastError = Self.separate(joined)
            return false
        }
        collect()
        guard draft.hasRecipients else { model.lastError = AccountModel.describe(SendError.noRecipients); return false }
        guard identity != nil else {
            model.lastError = AccountModel.describe(identityRemoved ? SendError.fromRemoved : SendError.noIdentity)
            return false
        }
        saveTask?.cancel()
        pushTask?.cancel()
        sending = true
        model.lastError = nil
        let handoff: (() -> Void)? = onSaved.map { close in
            { self.finish(); close() }
        }
        let ok = await model.sendComposed(draft, done: done ?? (thread != nil),
                                          sendAt: sendAt ?? scheduledSendAt,
                                          remindIfNoReply: remindIfNoReply ?? self.remindIfNoReply,
                                          onSaved: handoff)
        sending = false
        if ok && !finished { finish() }
        return ok
    }

    private func finish() {
        finished = true
        saveTask?.cancel()
        pushTask?.cancel()
    }

    func collect() { draft = collected() }

    private func collected() -> Draft {
        var draft = draft
        draft.to = toChips + Self.parse(toText)
        draft.cc = ccChips + Self.parse(ccText)
        let bcc = bccChips + Self.parse(bccText)
        draft.bcc = bcc.isEmpty ? nil : bcc
        draft.subject = subject
        draft.body = text + quote
        let f = format.fitted(to: text), l = LinkSpan.fitted(links, to: text)
        draft.format = f.isEmpty ? nil : f
        draft.links = l.isEmpty ? nil : l
        draft.attachments = attachments.isEmpty ? nil : attachments
        return draft
    }

    /// Closing saves and pushes the draft, except after a send finished it or while one is out: the fields are
    /// locked then, and a save would bump the revision so the sent text came back as a second draft.
    nonisolated static func flushesOnClose(finished: Bool, sending: Bool) -> Bool { !finished && !sending }

    /// Splits off the quote `replyDraft` writes: an "On …, … wrote:" line, then only quoted or blank lines to the
    /// end, with the blank lines before it. Anything else is all text. `text + quote` is always `body`.
    nonisolated static func splitQuote(_ body: String) -> (text: String, quote: String) { ReplyQuote.split(body) }

    nonisolated static func format(_ list: [EmailAddress]) -> String { AddressList.format(list) }

    nonisolated static func parse(_ text: String) -> [EmailAddress] { AddressList.parseKeepingAmbiguous(text) }
}

/// Only sends that need attention belong above the inbox. Routine progress stays in the Undo toast.
public struct SendIssuesView: View {
    @Environment(AppState.self) private var app
    let model: AccountModel

    public init(model: AccountModel) { self.model = model }

    public var body: some View {
        let open = model.sendIssues
        if !open.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(open) { row($0) }
            }
            #if os(iOS)
            .padding(.horizontal, 16).padding(.top, 2).padding(.bottom, 8)
            #else
            .padding(10)
            .background(Theme.warning.opacity(0.1))
            #endif
        }
    }

    @ViewBuilder private func row(_ i: SendIntent) -> some View {
        #if os(iOS)
        // A waiting send is one line with Edit at its end; one that needs a decision gets its choices under it.
        let waiting = i.state == .queued
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: icon(i.state)).foregroundStyle(tint(i.state)).frame(width: 18)
                words(i)
                if waiting {
                    Spacer(minLength: 4)
                    actions(i).buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small).tint(Theme.ink)
                }
            }
            if !waiting {
                HStack(spacing: 8) { actions(i) }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small).tint(Theme.ink)
                    .padding(.leading, 28)
            }
        }
        .scaledFont(14)
        .padding(.horizontal, 14).padding(.vertical, waiting ? 8 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 14))
        .contentShape(Rectangle())
        .onTapGesture { if i.state == .queued { app.edit(waiting: i, in: model) } }
        #else
        HStack {
            Image(systemName: icon(i.state)).foregroundStyle(tint(i.state))
            words(i)
            Spacer()
            actions(i)
        }
        #endif
    }

    private func words(_ i: SendIntent) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            // A held send with a reason was held by a sync (its draft changed elsewhere), not by a restore.
            Text("\(Text(i.state == .held && i.error != nil ? "Held for review" : title(i.state)).fontWeight(.semibold))  \(Text(subject(i)).foregroundStyle(Theme.secondary))")
                .foregroundStyle(Theme.ink).lineLimit(i.state == .queued ? 1 : 2)
            if let e = i.error, i.state == .failed || i.state == .unknown || i.state == .held {
                Text(e).font(.caption).foregroundStyle(Theme.secondary).lineLimit(2)
            }
        }
    }

    @ViewBuilder private func actions(_ i: SendIntent) -> some View {
        switch i.state {
        case .queued:
            Button("Edit") { app.edit(waiting: i, in: model) }
        case .failed, .unknown, .held:
            Button(i.state == .held ? "Send Now" : "Send Again") { model.resend(i) }.disabled(!model.access.canSend)
            Button("Keep as Draft") { model.dismiss(i) }
        case .sending, .submitted:
            EmptyView()
        }
    }

    private func subject(_ i: SendIntent) -> String {
        let s = model.draftSubjects[i.draftId] ?? ""
        return s.isEmpty ? "(no subject)" : s
    }

    private func title(_ s: SendState) -> String {
        switch s {
        case .queued: "Waiting to send"
        case .sending, .submitted: "Sending"
        case .failed: "Not sent"
        case .unknown: "May or may not have been sent"
        case .held: "Held after restore"
        }
    }

    private func icon(_ s: SendState) -> String {
        switch s {
        case .queued: "clock"
        case .failed: "xmark.octagon"
        case .unknown: "questionmark.circle"
        case .held: "pause.circle"
        case .sending, .submitted: "paperplane"
        }
    }

    private func tint(_ s: SendState) -> Color {
        switch s {
        case .queued, .sending, .submitted: Theme.secondary
        case .failed: Theme.danger
        case .unknown, .held: Theme.warning
        }
    }
}
