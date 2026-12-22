import MailCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// One thread row, compact (design.md "Density"). The Mac draws one 32 pt line: dot, sender, subject and preview,
/// marks, date (the Main artboard). The iPhone draws two lines: sender and date, then subject and preview
/// (PhoneInbox). Plain value view, compared by value.
public struct ThreadRowView: View, Equatable {
    public let row: ThreadSummary
    /// A search's words and phrases, marked where they appear in the subject and the preview (design.md "Search").
    public let terms: [String]
    /// The Mac's row actions sit where the date and marks are (the hovered or selected row).
    public let hidesTrailing: Bool
    /// The Mac's select circle sits over the unread dot (the hovered or picked row).
    public let hidesDot: Bool
    private let attention: SharedRowAttention?
    private let snooze: SnoozedThread?
    private let isSnoozedView: Bool
    private let sentOpened: Bool
    private let unsnoozeModel: AccountModel?

    public init(row: ThreadSummary, terms: [String] = [], hidesTrailing: Bool = false, hidesDot: Bool = false, model: AccountModel? = nil) {
        self.row = row
        self.terms = terms
        self.hidesTrailing = hidesTrailing
        self.hidesDot = hidesDot
        if let model, model.record.isShared {
            attention = SharedRowAttention(model: model, threadId: row.id)
        } else { attention = nil }
        snooze = model?.activeSnooze(for: row.id)
        let snoozedList = model?.selectedMailbox == .role("snoozed")
        isSnoozedView = snoozedList
        sentOpened = model?.selectedMailbox == .role("sent") && model?.isSentThreadOpened(row.id) == true
        unsnoozeModel = snoozedList ? model : nil
    }

    nonisolated public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.terms == rhs.terms && lhs.hidesTrailing == rhs.hidesTrailing
            && lhs.hidesDot == rhs.hidesDot && lhs.attention == rhs.attention
            && lhs.snooze == rhs.snooze && lhs.isSnoozedView == rhs.isSnoozedView
            && lhs.sentOpened == rhs.sentOpened && lhs.unsnoozeModel === rhs.unsnoozeModel
    }

    private func marked(_ s: String) -> AttributedString {
        var a = AttributedString(s)
        for r in SearchText.ranges(of: terms, in: s) {
            guard let lo = AttributedString.Index(r.lowerBound, within: a), let hi = AttributedString.Index(r.upperBound, within: a) else { continue }
            a[lo..<hi].backgroundColor = Theme.mark
            a[lo..<hi].foregroundColor = Theme.ink
        }
        return a
    }

    private var unread: Bool { row.unreadCount > 0 }
    private var sender: String { row.participants.isEmpty ? "(no sender)" : row.participants }
    private var subject: String { row.subject.isEmpty ? "(no subject)" : row.subject }

    public var body: some View {
        #if os(macOS)
        // The MailInbox artboard: a 16 pt column for the quiet unread dot, a 176 pt sender, the subject in ink and the
        // preview in gray, one quiet note, the date. Semibold marks unread; nothing is blue.
        HStack(spacing: 0) {
            Circle().fill(unread && !hidesDot ? Theme.unreadDot : .clear).frame(width: 5, height: 5).frame(width: 16, alignment: .leading)
            HStack(spacing: 5) {
                Text(marked(sender)).fontWeight(unread ? .semibold : .regular).lineLimit(1)
                if row.messageCount > 1 {
                    Text("\(row.messageCount)").scaledFont(11).foregroundStyle(Theme.tertiary).monospacedDigit()
                }
            }
            .padding(.trailing, 16)
            .frame(width: 208, alignment: .leading)
            Text("\(Text(marked(subject)).fontWeight(unread ? .semibold : .regular).foregroundStyle(Theme.ink))  \(Text(marked(row.preview)).foregroundStyle(Theme.secondary))")
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let attention { attention.scaledFont(12).padding(.leading, 10) }
            if let snooze {
                HStack(spacing: 4) {
                    Image(systemName: snooze.remindOnly ? "bell" : "clock")
                    Text(RowDate.format(snooze.until))
                }
                .scaledFont(11.5, weight: .medium)
                .foregroundStyle(Theme.warning)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Theme.warning.opacity(0.12), in: Capsule())
                .padding(.leading, 8)
            }
            if isSnoozedView, !hidesTrailing, let unsnoozeModel {
                Button("Unsnooze") { unsnoozeModel.unsnooze([row.id]) }
                    .buttonStyle(.plain)
                    .scaledFont(11.5, weight: .medium)
                    .foregroundStyle(Theme.accent)
                    .padding(.leading, 8)
            }
            if !hidesTrailing {
                marks.scaledFont(12).padding(.leading, 12)
                Text(RowDate.format(row.latestAt)).scaledFont(12).foregroundStyle(Theme.secondary)
                    .frame(width: 66, alignment: .trailing)
            } else {
                // Room for Done and More, which the list draws over this end of the row.
                Color.clear.frame(width: 64)
            }
        }
        .scaledFont(14)
        .foregroundStyle(Theme.ink)
        .padding(.leading, 12).padding(.trailing, 24)
        #else
        HStack(alignment: .top, spacing: 0) {
            Circle().fill(unread ? Theme.unreadDot : .clear).frame(width: 6, height: 6)
                .frame(width: 24).padding(.top, 8)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(marked(sender)).scaledFont(16, weight: unread ? .semibold : .regular).tracking(-0.2).lineLimit(1)
                        if row.messageCount > 1 {
                            Text("\(row.messageCount)").scaledFont(12).foregroundStyle(Theme.tertiary).monospacedDigit()
                        }
                    }
                    Spacer(minLength: 4)
                    if let attention { attention.scaledFont(12) }
                    if let snooze {
                        HStack(spacing: 3) {
                            Image(systemName: snooze.remindOnly ? "bell" : "clock")
                            Text(RowDate.format(snooze.until))
                        }
                        .scaledFont(11.5, weight: .medium)
                        .foregroundStyle(Theme.warning)
                    }
                    marks.scaledFont(12)
                    Text(RowDate.format(row.latestAt)).scaledFont(13).foregroundStyle(Theme.secondary)
                }
                Text("\(Text(marked(subject)).fontWeight(unread ? .medium : .regular).foregroundStyle(Theme.ink))  \(Text(marked(row.preview)).foregroundStyle(Theme.secondary))")
                    .scaledFont(14.5).tracking(-0.1)
                    .lineLimit(1)
            }
        }
        .foregroundStyle(Theme.ink)
        // About 72 pt at the default text size, with a rule between rows (`ThreadCollection`).
        .padding(.vertical, 14).padding(.trailing, 20)
        .frame(minHeight: 64)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        #endif
    }

    /// What the row knows beyond its text: a draft, read receipt, a star, an attachment.
    @ViewBuilder private var marks: some View {
        HStack(spacing: 6) {
            // One quiet gray note per row, the same on both (mail-refresh.md "Row status").
            if row.hasDraft { Text("Draft").foregroundStyle(Theme.secondary) }
            if sentOpened { DoubleCheck() }
            if row.flagged { Image(systemName: "star.fill").foregroundStyle(Theme.tertiary) }
            if row.hasAttachment { Image(systemName: "paperclip").foregroundStyle(Theme.tertiary) }
        }
    }
}

/// The mailboxes every account shows by role, in order, with the names courier uses.
public enum PrimaryMailbox {
    public static let all: [(role: String, title: String, icon: String)] = [
        ("inbox", "Inbox", "tray"), ("archive", "Done", "archivebox"), ("drafts", "Drafts", "doc"),
        ("sent", "Sent", "paperplane"), ("junk", "Spam", "xmark.bin"), ("trash", "Trash", "trash"),
    ]
}

/// How a recycling list host moves from one list to the next (spike C1).
public enum RowDiff {
    /// The indexes of `old` to remove to get `new`, if `new` is `old` with rows taken out and none changed.
    public static func removals(from old: [ThreadSummary], to new: [ThreadSummary]) -> IndexSet? {
        var removed = IndexSet(), j = 0
        for (i, r) in old.enumerated() {
            if j < new.count, new[j].id == r.id {
                guard new[j] == r else { return nil }
                j += 1
            } else {
                removed.insert(i)
            }
        }
        return j == new.count ? removed : nil
    }
}

/// Row dates with formatters made once, not per row drawn (the work app's `Formats`).
@MainActor
public enum RowDate {
    private static let time: DateFormatter = { let f = DateFormatter(); f.dateStyle = .none; f.timeStyle = .short; return f }()
    private static let monthDay: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMMd"); return f }()
    private static let numeric: DateFormatter = { let f = DateFormatter(); f.dateStyle = .short; f.timeStyle = .none; return f }()

    static func format(_ d: Date, now: Date = .now) -> String {
        let cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) { return time.string(from: d) }
        if cal.isDate(d, equalTo: now, toGranularity: .year) { return monthDay.string(from: d) }
        return numeric.string(from: d)
    }

    /// For a sentence: "at 2:14 PM" today, "on Dec 5" before.
    public static func when(_ d: Date, now: Date = .now) -> String {
        Calendar.current.isDate(d, inSameDayAs: now) ? "at \(format(d, now: now))" : "on \(format(d, now: now))"
    }
}

/// The open conversation (MacThread and PhoneThread artboards). The latest and unread messages open, the rest one
/// line each. On the Mac each message is a white card on a grey page and the open one carries the accent bar; the
/// iPhone draws the same parts flat on white.
public struct ThreadDetailView: View {
    @Environment(AppState.self) private var app
    let model: AccountModel
    /// Messages opened or closed by hand in the open thread, over the default (latest and unread open).
    @State private var toggled: [String: Bool] = [:]
    @State private var threadId: String?
    /// The thread just scrolled to its first open message and the user hasn't scrolled it since.
    @State private var settling = false

    /// The Mac's selected message and its keys (`ThreadCursor`); nil on the iPhone.
    let cursor: ThreadCursor?
    #if os(macOS)
    @State private var position = ScrollPosition(idType: String.self)
    @State private var offset: CGFloat = 0
    @State private var maxOffset: CGFloat = 0
    @State private var viewport: CGFloat = 0
    @State private var footerScrollTask: Task<Void, Never>?
    #endif

    /// Under the last message: the Mac's reply button or the reply being written in place.
    let footer: AnyView?
    /// Bumped when the footer (e.g. an inline reply composer) opens or refocuses and should scroll into view.
    let scrollToFooter: Int

    let appointment: ((EmailSource, String) -> Void)?
    let onOpenCalendar: ((CalendarItem) -> Void)?

    public init(model: AccountModel, cursor: ThreadCursor? = nil, footer: AnyView? = nil, scrollToFooter: Int = 0,
                appointment: ((EmailSource, String) -> Void)? = nil,
                onOpenCalendar: ((CalendarItem) -> Void)? = nil) {
        self.appointment = appointment
        self.onOpenCalendar = onOpenCalendar
        self.model = model
        self.cursor = cursor
        self.footer = footer
        self.scrollToFooter = scrollToFooter
    }

    /// The messages of the open thread that contain `query`, in thread order: by body when it is loaded, else by
    /// preview, and by subject.
    public static func findMatches(_ model: AccountModel, _ query: String?) -> [String] {
        guard let q = query?.trimmingCharacters(in: .whitespaces), !q.isEmpty else { return [] }
        return model.messages.filter { m in
            (model.bodies[m.id]?.text ?? m.preview).localizedCaseInsensitiveContains(q) || m.subject.localizedCaseInsensitiveContains(q)
        }.map(\.id)
    }

    /// The message replies and keys act on: the one picked with ⇧N, P or a click, else the newest.
    private var selectedId: String? {
        if let m = cursor?.message, model.messages.contains(where: { $0.id == m }) { return m }
        return model.messages.last?.id
    }

    /// The work app's conversation view: the latest message and unread ones open, the rest one line each.
    /// Only open messages lay out their bodies, so a long thread opens as fast as a short one. `unread`: the
    /// messages that were unread when the thread opened, which stay open after opening marks them read.
    static func isOpen(_ m: MessageSummary, last: Bool, toggled: [String: Bool], unread: Set<String> = []) -> Bool {
        toggled[m.id] ?? (last || !m.seen || unread.contains(m.id))
    }

    /// A sign-in code in the newest message, for the key facts strip.
    var code: String? {
        model.messages.last.flatMap { $0.signInCode() }
    }

    public var body: some View {
        if model.messages.isEmpty {
            Color.clear
        } else {
            let lastId = model.messages.last?.id
            let openAppointment = model.canLinkAppointments ? appointment : nil
            let me = model.myAddresses
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                    LazyVStack(alignment: .leading, spacing: Self.gap) {
                        header.id(Self.top)
                        if model.record.isShared, model.access.collaborationMemberId != nil,
                           let threadId = model.messages.first?.threadId {
                            SharedThreadNotes(model: model, threadId: threadId).id([model.id, threadId])
                        }
                        if model.supportsThreadNotes, !model.record.isShared,
                           let threadId = model.messages.first?.threadId {
                            PersonalThreadNotes(model: model).id("notes-\(model.id)-\(threadId)")
                        }
                        if let last = model.messages.last, code != nil || last.loginLink != nil {
                            KeyFactsStrip(code: code, probableCode: last.isProbableCode, loginLink: last.loginLink,
                                          linkKind: last.loginLinkKind, probableLink: last.isProbableLoginLink) {
                                model.markCodeUsed(last.id)
                            }
                        }
                        if let invite = model.shownInvitation {
                            InvitationCard(invitation: invite, model: model, onOpenCalendar: onOpenCalendar)
                        }
                        // Load Images shows once, on the newest open message that has blocked images.
                        let stripId = model.messages.last {
                            model.blocksImages($0.id) && Self.isOpen($0, last: $0.id == lastId, toggled: toggled, unread: model.unreadAtOpen)
                        }?.id
                        let openCount = model.messages.count { Self.isOpen($0, last: $0.id == lastId, toggled: toggled, unread: model.unreadAtOpen) }
                        ForEach(model.messages) { m in
                            let open = Self.isOpen(m, last: m.id == lastId, toggled: toggled, unread: model.unreadAtOpen)
                            let verifiedSender = (m.dmarc?.lowercased() == "pass" && m.from.count == 1) ? m.from.first : nil
                            let canAlwaysLoad = verifiedSender.map { !model.alwaysLoadsImages($0.email) } ?? false
                            MessageView(message: m, content: model.bodies[m.id], images: model.showsImages(m.id), open: open,
                                        current: m.id == (cursor == nil ? lastId : selectedId), selectable: cursor != nil && openCount > 1, me: me,
                                        ownSent: !m.replyTo.isEmpty && model.isOwnSent(m), blocked: m.id == stripId,
                                        loadImages: { [ids = model.imageBlockedIds] in model.loadImages(ids) },
                                        alwaysLoadImages: canAlwaysLoad ? verifiedSender.map { addr in
                                            {
                                                model.setAlwaysLoadImages(addr.email, true)
                                                model.loadImages([m.id])
                                            }
                                        } : nil,
                                        alwaysLoadSender: canAlwaysLoad ? verifiedSender?.displayName : nil,
                                        resolvedHTML: { model.resolvedInlineHTML($0, emailId: m.id) },
                                        unsubscribe: unsubscribe,
                                        oneClick: { await model.context.unsubscribe(emailId: m.id) },
                                        opened: model.readStatus[m.id], opensLine: model.readStatus[m.id] != nil || model.trackedSends[m.id] != nil,
                                        stopTracking: model.trackedSends[m.id] == nil ? nil : { model.stopTracking(m.id) },
                                        remind: m.id == lastId && model.canRemindIfNoReply ? { model.remindIfNoReply($0) } : nil,
                                        editDraft: model.isServerDraftEditable(m) ? { app.edit(serverDraft: m, in: model) } : nil,
                                        deleteDraft: model.isServerDraftEditable(m) ? { model.deleteServerDraft(m) } : nil,
                                        contact: { model.sidePanel = .contact($0) },
                                        appointment: open ? model.appointment(in: m, open: openAppointment) : nil,
                                        foldsQuote: m.id != model.messages.first?.id) {
                                toggled[m.id] = !open
                                cursor?.message = m.id
                            } attachments: {
                                if open, model.bodies[m.id] == nil, model.unfetched.contains(m.id) {
                                    Label("Rest of message when online", systemImage: "wifi.slash")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if open, model.bodies[m.id]?.truncated == true {
                                    Label("Message shortened", systemImage: "scissors")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if open, let files = model.bodies[m.id]?.attachments, !files.isEmpty {
                                    AttachmentChips(model: model, items: files)
                                }
                            }
                            .id(m.id)
                            .environment(\.findHighlight, cursor?.find)
                            .environment(\.findActiveIndex, cursor.flatMap { $0.found == m.id ? $0.findOccurrence : nil })
                            .environment(\.findReportCount, { count in
                                if let cursor, cursor.findCounts[m.id] != count {
                                    cursor.findCounts[m.id] = count
                                }
                            })
                        }
                    }
                    // Outside the lazy stack, so a reply being written is never unloaded while it scrolls.
                    if let footer { footer.id(Self.footer) }
                    }
                    #if os(macOS)
                    // One reading column on the thread's sheet (R2MacThread), clear of the action bar at the bottom.
                    .padding(.horizontal, 48).padding(.top, 40).padding(.bottom, 110)
                    .frame(maxWidth: Metrics.reading)
                    .frame(maxWidth: .infinity)
                    #else
                    // The last message ends clear of the floating controls and the fade above them.
                    .padding(.bottom, 112)
                    #endif
                }
                #if os(iOS)
                // The subject and messages fade softly under the top bar, as the inbox rows do under its title,
                // instead of meeting a hard line there.
                .scrollEdgeEffectStyle(.soft, for: .top)
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: cursor?.step) { _, step in
                    if case .find(let delta) = step?.kind {
                        runFind(delta, proxy: proxy, lastId: lastId)
                    }
                }
                #endif
                .modifier(AttachmentPresenter(model: model))
                #if os(macOS)
                .scrollPosition($position)
                .onScrollGeometryChange(for: [CGFloat].self) { g in
                    [g.contentOffset.y, max(0, g.contentSize.height - g.containerSize.height), g.containerSize.height]
                } action: { _, v in
                    offset = v[0]; maxOffset = v[1]; viewport = v[2]
                }
                .onChange(of: cursor?.step) { _, step in
                    guard let step else { return }
                    run(step, proxy: proxy, lastId: lastId)
                }
                .onChange(of: scrollToFooter, initial: true) { _, token in
                    guard token > 0 else { return }
                    scrollFooterIntoView(proxy)
                }
                #endif
                .onChange(of: model.messages.first?.threadId, initial: true) { _, id in
                    guard id != threadId else { return }
                    threadId = id
                    toggled = [:]
                    cursor?.message = nil
                    cursor?.find = nil
                    cursor?.found = nil
                    cursor?.findOccurrence = 0
                    cursor?.findCounts = [:]
                    let firstOpen = model.messages.first { Self.isOpen($0, last: $0.id == lastId, toggled: [:], unread: model.unreadAtOpen) }
                    settling = false
                    if let firstOpen, firstOpen.id != model.messages.first?.id, scrollToFooter == 0 {
                        proxy.scrollTo(firstOpen.id, anchor: .top)
                        settling = true
                    }
                }
                // A short thread only just scrolls to its open message, which leaves the subject half under the top bar:
                // it shows from the top instead, where that message is in view anyway.
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, offset in
                    guard settling, offset > 0.5, offset < Self.nudge else { return }
                    settling = false
                    proxy.scrollTo(Self.top, anchor: .top)
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting {
                        settling = false
                        #if os(macOS)
                        footerScrollTask?.cancel()
                        #endif
                    }
                }
            }
        }
    }

    #if os(macOS)
    /// A key from the Mac's thread page: scroll, move the selected message, open or close messages.
    private func run(_ step: ThreadCursor.Step, proxy: ScrollViewProxy, lastId: String?) {
        let ids = model.messages.map(\.id)
        switch step.kind {
        case .scroll(let by):
            let page = max(viewport - 60, 120)
            let delta = by.isInfinite ? (by > 0 ? page : -page) : by
            let y = min(max(0, offset + delta), maxOffset)
            withAnimation(.easeOut(duration: 0.12)) { position.scrollTo(y: y) }
        case .ends(let bottom):
            withAnimation(.easeOut(duration: 0.15)) { position.scrollTo(y: bottom ? maxOffset : 0) }
        case .message(let delta):
            guard let current = selectedId, let i = ids.firstIndex(of: current) else { return }
            let next = ids[max(0, min(ids.count - 1, i + delta))]
            cursor?.message = next
            if let m = model.messages.first(where: { $0.id == next }), !Self.isOpen(m, last: next == lastId, toggled: toggled, unread: model.unreadAtOpen) {
                toggled[next] = true
            }
            withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(next, anchor: .top) }
        case .toggle:
            guard let current = selectedId, let m = model.messages.first(where: { $0.id == current }) else { return }
            toggled[current] = !Self.isOpen(m, last: current == lastId, toggled: toggled, unread: model.unreadAtOpen)
        case .toggleAll:
            let anyClosed = model.messages.contains { !Self.isOpen($0, last: $0.id == lastId, toggled: toggled, unread: model.unreadAtOpen) }
            for m in model.messages { toggled[m.id] = anyClosed || m.id == lastId }
        case .find(let delta):
            runFind(delta, proxy: proxy, lastId: lastId)
        }
    }
    /// Scrolls the inline reply composer into view once it mounts and again after message bodies finish sizing.
    private func scrollFooterIntoView(_ proxy: ScrollViewProxy) {
        settling = false
        footerScrollTask?.cancel()
        footerScrollTask = Task { @MainActor in
            for delay in [0, 60, 220] {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                guard !Task.isCancelled else { return }
                if maxOffset > 0 {
                    position.scrollTo(y: maxOffset)
                } else {
                    proxy.scrollTo(Self.footer, anchor: .bottom)
                }
            }
        }
    }
    #endif

    private func runFind(_ delta: Int, proxy: ScrollViewProxy, lastId: String?) {
        let hits = Self.findMatches(model, cursor?.find)
        guard !hits.isEmpty else {
            cursor?.found = nil
            cursor?.findOccurrence = 0
            return
        }
        let currentId = cursor?.found
        let currentCount = currentId.flatMap { cursor?.findCounts[$0] }.map { max($0, 1) } ?? 1
        let currentOcc = cursor?.findOccurrence ?? 0
        let nextMessage: String
        let nextOccurrence: Int
        if delta == 0 || currentId == nil || !hits.contains(currentId!) {
            nextMessage = hits[0]
            nextOccurrence = 0
        } else if delta > 0 && currentOcc + 1 < currentCount {
            nextMessage = currentId!
            nextOccurrence = currentOcc + 1
        } else if delta < 0 && currentOcc > 0 {
            nextMessage = currentId!
            nextOccurrence = currentOcc - 1
        } else {
            let i = hits.firstIndex(of: currentId!) ?? 0
            nextMessage = hits[((i + delta) % hits.count + hits.count) % hits.count]
            let targetCount = max(cursor?.findCounts[nextMessage] ?? 1, 1)
            nextOccurrence = delta < 0 ? targetCount - 1 : 0
        }
        cursor?.found = nextMessage
        cursor?.findOccurrence = nextOccurrence
        cursor?.message = nextMessage
        if let m = model.messages.first(where: { $0.id == nextMessage }), !Self.isOpen(m, last: nextMessage == lastId, toggled: toggled, unread: model.unreadAtOpen) {
            toggled[nextMessage] = true
        }
        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(nextMessage, anchor: .top) }
    }

    private static let top = "thread-top"
    private static let footer = "thread-footer"
    /// The most a thread may scroll to its open message before it shows from the top instead.
    private static let nudge: CGFloat = 96

    #if os(macOS)
    static let gap: CGFloat = 0
    #else
    static let gap: CGFloat = 0
    #endif

    @ViewBuilder private var header: some View {
        let subject = model.messages.first?.subject ?? ""
        let activeSnooze = model.messages.first.flatMap { model.activeSnooze(for: $0.threadId) }
        #if os(macOS)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                Text(subject.isEmpty ? "(no subject)" : subject)
                    .scaledFont(Theme.current == .vellum ? 26 : 22, weight: .semibold, design: Theme.titleDesign).tracking(-0.2)
                    .textSelection(.enabled)
                ForEach(model.threadLabels, id: \.self) { LabelChip(name: $0) }
            }
            if let activeSnooze {
                snoozeBanner(activeSnooze)
            }
        }
        .padding(.top, 8).padding(.bottom, 14)
        #else
        VStack(alignment: .leading, spacing: 4) {
            Text(subject.isEmpty ? "(no subject)" : subject)
                .scaledFont(24, weight: .bold, design: Theme.titleDesign).tracking(-0.4)
                .textSelection(.enabled)
            if !model.threadLabels.isEmpty {
                Text(model.threadLabels.joined(separator: " · ")).scaledFont(13).foregroundStyle(Theme.secondary)
            }
            if let activeSnooze {
                snoozeBanner(activeSnooze).padding(.top, 2)
            }
        }
        .padding(.horizontal, 24).padding(.top, 4).padding(.bottom, 14)
        #endif
    }

    private func snoozeBanner(_ snooze: SnoozedThread) -> some View {
        HStack(spacing: 8) {
            Image(systemName: snooze.remindOnly ? "bell" : "clock")
                .scaledFont(12)
                .foregroundStyle(Theme.warning)
            Text(snooze.remindOnly
                 ? "Reminder \(RowDate.when(snooze.until))"
                 : "Snoozed until \(RowDate.when(snooze.until))")
                .scaledFont(12.5, weight: .medium)
                .foregroundStyle(Theme.ink)
            Button(snooze.remindOnly ? "Clear" : "Unsnooze") {
                model.unsnooze([snooze.id])
            }
            .buttonStyle(.plain)
            .scaledFont(12, weight: .semibold)
            .foregroundStyle(Theme.accent)
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(Theme.warning.opacity(0.12), in: Capsule())
    }

    private func unsubscribe(_ u: Unsubscribe) {
        if let web = u.web {
            #if os(macOS)
            NSWorkspace.shared.open(web)
            #else
            UIApplication.shared.open(web)
            #endif
        } else if let mail = u.mail {
            app.compose(mailto: mail)
        }
    }
}

/// A tap is consent for a signed one-click POST. A fallback always requires a separate choice.
private struct UnsubscribeButton: View {
    let header: Unsubscribe
    let content: MessageBody?
    let perform: () async -> UnsubscribeResult
    let open: (Unsubscribe) -> Void
    @State private var running = false
    @State private var result: UnsubscribeResult?
    @State private var alternative: Unsubscribe?
    @State private var showOptions = false

    var body: some View {
        if result == .accepted {
            Text("Unsubscribed").scaledFont(12).foregroundStyle(Theme.secondary)
        } else {
            Button(running ? "Unsubscribing…" : "Unsubscribe") {
                guard !running else { return }
                running = true
                Task {
                    let outcome: UnsubscribeResult
                    if let result { outcome = result } else { outcome = await perform() }
                    result = outcome
                    if outcome != .accepted {
                        alternative = await Task.detached { [header, content] in
                            header.fallback(after: outcome, body: content)
                        }.value
                        showOptions = true
                    }
                    running = false
                }
            }
            .buttonStyle(.plain).scaledFont(12).foregroundStyle(Theme.secondary).underline()
            .disabled(running)
            .confirmationDialog(title, isPresented: $showOptions, titleVisibility: .visible) {
                if let alternative {
                    if let host = alternative.web?.host() {
                        Button("Open \(host)") { open(alternative) }
                    }
                    if alternative.mail != nil {
                        Button("Write Unsubscribe Email") {
                            var draft = alternative
                            draft.web = nil
                            open(draft)
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                if alternative == nil { Text("Check the sender’s instructions in the message.") }
            }
        }
    }

    private var title: String {
        switch result {
        case .unknown: "Couldn’t confirm the unsubscribe request"
        case .rejected: "The sender didn’t accept the request"
        case .unavailable: "One-click unsubscribe unavailable"
        default: "Unsubscribe options"
        }
    }
}

/// The Mac's selected message in the open thread and the keys that act on it (design.md "Client niceties": `↓`/`↑`
/// scroll, `⇧N`/`P` next and previous message, `Space`/`O` open or close it, `⇧O` all). The thread page sends
/// steps; `ThreadDetailView` runs them.
@MainActor @Observable
public final class ThreadCursor {
    public struct Step: Equatable {
        public enum Kind: Equatable {
            /// By points; ±infinity is a page.
            case scroll(CGFloat)
            case ends(bottom: Bool)
            case message(Int)
            case toggle, toggleAll
            /// Find in conversation: the next (1) or previous (-1) message matching `find`, or the first (0).
            case find(Int)
        }
        let id: Int
        public let kind: Kind
    }

    /// The message picked by hand; nil is the newest.
    public var message: String?
    /// Find in conversation (`⌘F`): what is looked for, nil while the find bar is closed.
    public var find: String?
    /// The matching message the find is on, its text highlighted.
    public var found: String?
    /// 0-based match index inside `found`.
    public var findOccurrence = 0
    /// Reported DOM match counts per message id for `find`.
    public var findCounts: [String: Int] = [:]
    public private(set) var step: Step?
    private var count = 0

    public init() {}

    public func send(_ kind: Step.Kind) {
        count += 1
        step = Step(id: count, kind: kind)
    }

    public func totalFindMatches(in hitIds: [String]) -> Int {
        hitIds.reduce(0) { $0 + max(findCounts[$1] ?? 1, 1) }
    }

    public func currentFindOrdinal(in hitIds: [String]) -> Int? {
        guard let found, let index = hitIds.firstIndex(of: found) else { return nil }
        let before = hitIds[..<index].reduce(0) { $0 + max(findCounts[$1] ?? 1, 1) }
        let inCurrent = min(findOccurrence, max((findCounts[found] ?? 1) - 1, 0))
        return before + inCurrent + 1
    }
}

/// Inline personal notes for a thread (`ThreadNote`), shown when the server advertises `thread-notes`.
struct PersonalThreadNotes: View {
    let model: AccountModel
    @State private var adding = false
    @State private var draftBody = ""
    @State private var editingId: String?
    @State private var editBody = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "note.text").scaledFont(12).foregroundStyle(Theme.secondary)
                Text("Note").scaledFont(12.5, weight: .semibold).foregroundStyle(Theme.ink)
                Spacer()
                if !adding {
                    Button(model.threadNotes.isEmpty ? "Add note" : "New note") {
                        draftBody = ""
                        adding = true
                    }
                    .buttonStyle(.plain)
                    .scaledFont(12, weight: .medium)
                    .foregroundStyle(Theme.accent)
                }
            }
            ForEach(model.threadNotes) { note in
                if editingId == note.id {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Edit note", text: $editBody, axis: .vertical)
                            .lineLimit(1...6).textFieldStyle(.plain).scaledFont(13.5)
                            .padding(8).background(Theme.card, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.edge))
                        HStack {
                            Spacer()
                            Button("Cancel") { editingId = nil }.buttonStyle(.plain).scaledFont(12).foregroundStyle(Theme.secondary)
                            Button("Save") { saveEdit(note.id) }
                                .buttonStyle(PrimaryButtonStyle())
                                .disabled(busy || editBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        Text(verbatim: note.body)
                            .scaledFont(13.5).foregroundStyle(Theme.ink)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button {
                            editBody = note.body
                            editingId = note.id
                        } label: {
                            Image(systemName: "pencil").scaledFont(11).foregroundStyle(Theme.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Edit note")
                        Button { delete(note.id) } label: {
                            Image(systemName: "trash").scaledFont(11).foregroundStyle(Theme.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete note")
                    }
                    .padding(8)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 6))
                }
            }
            if adding {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Private note on this conversation", text: $draftBody, axis: .vertical)
                        .lineLimit(1...6).textFieldStyle(.plain).scaledFont(13.5)
                        .padding(8).background(Theme.card, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.edge))
                    HStack {
                        Spacer()
                        Button("Cancel") { adding = false; draftBody = "" }
                            .buttonStyle(.plain).scaledFont(12).foregroundStyle(Theme.secondary)
                        Button("Save") { create() }
                            .buttonStyle(PrimaryButtonStyle())
                            .disabled(busy || draftBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            if let error {
                Text(error).scaledFont(12).foregroundStyle(Theme.danger)
            }
        }
        .padding(12)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 10))
        #if os(iOS)
        .padding(.horizontal, 20)
        #endif
    }

    private func create() {
        let body = draftBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, !busy else { return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            do {
                try await model.createThreadNote(body: body)
                draftBody = ""
                adding = false
            } catch {
                self.error = "Couldn’t save note."
            }
        }
    }

    private func saveEdit(_ id: String) {
        let body = editBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, !busy else { return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            do {
                try await model.updateThreadNote(id: id, body: body)
                editingId = nil
            } catch {
                self.error = "Couldn’t update note."
            }
        }
    }

    private func delete(_ id: String) {
        guard !busy else { return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            do {
                try await model.deleteThreadNote(id: id)
            } catch {
                self.error = "Couldn’t delete note."
            }
        }
    }
}

/// Remind Me If No Reply and Stop Tracking Opens for the open thread, in its More menu.
public struct FollowUpItems: View {
    let model: AccountModel
    public init(model: AccountModel) { self.model = model }

    public var body: some View {
        if model.canRemindIfNoReply {
            Menu("Remind Me If No Reply", systemImage: "bell") {
                ForEach(ReminderTime.allCases, id: \.self) { t in
                    Button(t.title.prefix(1).uppercased() + t.title.dropFirst()) { model.remindIfNoReply(t) }
                }
            }
        }
        if let id = model.newestTrackedSend {
            Button("Stop Tracking Opens", systemImage: "eye.slash") { model.stopTracking(id) }
        }
    }
}

/// A user label as a small filled chip.
struct LabelChip: View {
    let name: String
    var body: some View {
        #if os(macOS)
        // An outlined gray chip (mail-refresh.md "Labels").
        Text(name).scaledFont(11.5, weight: .medium).foregroundStyle(Theme.secondary)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.edge, lineWidth: 1))
        #else
        Text(name).scaledFont(11, weight: .semibold).foregroundStyle(Theme.onAccent)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Theme.label, in: RoundedRectangle(cornerRadius: 4))
        #endif
    }
}

extension MessageSummary {
    /// Only addresses on this message. Never infer recipients from the rest of the thread.
    var addressFields: [(label: String, addresses: [EmailAddress])] {
        [("From", from), ("To", to), ("Cc", cc), ("Bcc", bcc), ("Reply-To", replyTo)]
            .filter { !$0.1.isEmpty }
    }
}

struct MessageView<Files: View>: View {
    let message: MessageSummary
    /// The stored body, or nil until it has been fetched.
    let content: MessageBody?
    /// Remote images were loaded for this conversation (⇧L).
    var images = false
    var open = true
    /// The newest message: the one replies and keys act on.
    var current = false
    /// More than one message is open, so which one the keys act on needs a mark.
    var selectable = false
    /// This account's addresses, for `me` and `to me`.
    var me: Set<String> = []
    /// This account sent it: a reply goes to its recipients, not its Reply-To (`AccountModel.reply`).
    var ownSent = false
    /// Remote images are blocked in this message and can be loaded.
    var blocked = false
    var loadImages: () -> Void = {}
    var alwaysLoadImages: (() -> Void)? = nil
    var alwaysLoadSender: String? = nil
    var resolvedHTML: ((String) -> String)? = nil
    var unsubscribe: (Unsubscribe) -> Void = { _ in }
    var oneClick: () async -> UnsubscribeResult = { .unavailable }
    /// Its opens, when it was sent tracked and opened; `opensLine`: it was sent tracked, so the collapsed opens line
    /// ("Opened 2 times" or "Unopened") goes under it.
    var opened: ReadStatus? = nil
    var opensLine = false
    /// Set while its opens are recorded: the message's menu offers Stop Tracking Opens.
    var stopTracking: (() -> Void)? = nil
    /// Set on the thread's last message when it is this account's own and the server can remind.
    var remind: ((ReminderTime) -> Void)? = nil
    /// Set on an editable server draft message: opens it in the composer.
    var editDraft: (() -> Void)? = nil
    /// Set with `editDraft`: deletes the draft, with Undo.
    var deleteDraft: (() -> Void)? = nil
    /// A name was picked: the contact view opens.
    var contact: (EmailAddress) -> Void = { _ in }
    var appointment: EmailAppointment? = nil
    /// Only collapse history when an earlier message is available in the conversation.
    var foldsQuote = false
    var toggle: () -> Void = {}
    @ViewBuilder var attachments: () -> Files
    /// This message's header shows every address and the full date.
    @State private var details = false
    /// Show Original from the message's menu: nil follows whether the mail is designed (`MailDocument.isDesigned`).
    @State private var originalPick: Bool?
    @State private var showsFullMessage = false
    @Environment(\.findHighlight) private var findHighlight

    private var reading: ReadingBody? {
        content.map { ReadingBody.cached(id: message.id, body: $0, foldsQuote: foldsQuote) }
    }

    private var original: Bool { originalPick ?? reading?.designed ?? false }

    var body: some View {
        #if os(macOS)
        // Flat on white with a hairline above each message; the message keys act on gets a quiet mark in the margin.
        VStack(spacing: 0) {
            Rectangle().fill(Theme.cardRule).frame(height: 1)
            if open { full } else { collapsed }
        }
        .overlay(alignment: .leading) {
            if open && current && selectable { Capsule().fill(Theme.edge).frame(width: 2).padding(.vertical, 14).offset(x: -12) }
        }
        #else
        VStack(spacing: 0) {
            if open { full } else { collapsed }
            Rectangle().fill(Theme.hairline).frame(height: 0.5)
        }
        #endif
    }

    /// Mail names this account's own messages "Me" and "to me", as the list's "Dana, me" does.
    static var you: String { "Me" }

    private var fromMe: Bool { message.from.contains { me.contains($0.email.lowercased()) } }
    private var sender: String { fromMe ? "me" : message.from.first?.displayName ?? "(unknown)" }

    /// `to me`, or the first other recipient's name.
    private var recipients: String {
        let all = message.to + message.cc
        let you = "me"
        if all.contains(where: { me.contains($0.email.lowercased()) }) { return all.count > 1 ? "to \(you) and \(all.count - 1) more" : "to \(you)" }
        guard let first = all.first else { return "" }
        return all.count > 1 ? "to \(first.displayName) and \(all.count - 1) more" : "to \(first.displayName)"
    }

    /// Show the full part while searching, so a hit in a folded section can be highlighted.
    @ViewBuilder private func page(_ reading: ReadingBody) -> some View {
        let canFold = reading.hasFoldedContent && !original && !message.isDraft && message.listUnsubscribe == nil
            && !QuotedHistory.isForwardSubject(message.subject) && (findHighlight ?? "").isEmpty
        let expanded = !canFold || showsFullMessage
        let onWhite = original || (reading.designedHistory && expanded && originalPick == nil)
        let shown = reading.visible(expanded: expanded)
        let renderedHTML = reading.isHTML ? (resolvedHTML?(shown) ?? shown) : shown
        let mode: RemoteContent.Mode = images ? .images : .none
        let document = reading.isHTML
            ? MailDocument.html(renderedHTML, mode: mode, original: onWhite, designed: reading.designed || (reading.designedHistory && expanded))
            : MailDocument.text(shown)
        let placeholder = reading.isHTML ? message.preview : String(shown.prefix(20_000))
        let key = message.id + (onWhite ? "#original" : "") + (expanded ? "" : "#folded")
        // Keep the same WebView when a section opens. Only its remembered height changes keys.
        let linkTimes = !onWhite && !(reading.hasFoldedContent && expanded)
        let view = BodyView(document: document, mode: mode, key: key, placeholder: placeholder, onWhite: onWhite,
                            appointment: linkTimes ? appointment : nil).id(message.id)
        if onWhite {
            view.padding(12)
                .background(Theme.mailCard, in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
                .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius).strokeBorder(Theme.raisedEdge))
                #if os(iOS)
                // Put the card border in the gutter and align the HTML with the message header.
                .padding(.horizontal, -12)
                #endif
        } else {
            view
        }
        if canFold { messageToggle }
    }

    private var collapsed: some View {
        HStack(spacing: 12) {
            #if os(macOS)
            HStack(spacing: 6) {
                Text(sender == "me" ? "Me" : sender).scaledFont(13.5, weight: .medium).lineLimit(1)
                if message.isDraft { Text("Draft").scaledFont(12.5).foregroundStyle(Theme.danger) }
                if opened != nil { DoubleCheck() }
            }
            .frame(width: 150, alignment: .leading)
            Text(message.preview).scaledFont(13.5).foregroundStyle(Theme.secondary).lineLimit(1)
            #else
            if message.isDraft {
                Text("\(Text(sender == "me" ? "Me" : sender).foregroundStyle(Theme.ink))  \(Text("Draft").foregroundStyle(Theme.danger))  \(Text(message.preview).foregroundStyle(Theme.secondary))")
                    .scaledFont(15).lineLimit(1)
            } else {
                Text("\(Text(sender == "me" ? "Me" : sender).foregroundStyle(Theme.ink))  \(Text(message.preview).foregroundStyle(Theme.secondary))")
                    .scaledFont(15).lineLimit(1)
            }
            if opened != nil { DoubleCheck() }
            #endif
            Spacer(minLength: 8)
            if let editDraft {
                Button("Edit", action: editDraft)
                    .buttonStyle(.plain).scaledFont(13, weight: .semibold).foregroundStyle(Theme.accent)
            }
            if let deleteDraft {
                Button("Delete", action: deleteDraft)
                    .buttonStyle(.plain).scaledFont(13).foregroundStyle(Theme.secondary)
            }
            Text(RowDate.format(message.receivedAt)).scaledFont(12).foregroundStyle(Theme.secondary)
        }
        #if os(macOS)
        .frame(height: 38)
        #else
        .padding(.horizontal, 24).padding(.vertical, 12)
        #endif
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
    }

    private func toggleDetails() {
        withAnimation(.snappy(duration: 0.2)) { details.toggle() }
    }

    /// A name opens the contact. The address and recipient summary open this message's details.
    @ViewBuilder private var addressHeader: some View {
        let from = message.from.first
        let hasName = !fromMe && from != nil && sender != from?.email && !sender.contains("@")
        let summary = recipients
        if hasName, let from {
            Button { contact(from) } label: {
                Text(sender).scaledFont(14, weight: .semibold).foregroundStyle(Theme.ink).lineLimit(1)
            }
            .buttonStyle(.plain)
        }
        Button(action: toggleDetails) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !hasName {
                    Text(fromMe ? Self.you : sender).scaledFont(14, weight: .semibold).foregroundStyle(Theme.ink)
                }
                #if os(macOS)
                if hasName, let from { Text(from.email) }
                #endif
                if !summary.isEmpty { Text(summary) }
                Image(systemName: "chevron.down").scaledFont(10, weight: .semibold)
                    .rotationEffect(.degrees(details ? 180 : 0))
            }
            .scaledFont(13).foregroundStyle(Theme.secondary).lineLimit(1)
            #if os(iOS)
            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(details ? "Hide details" : "Show details")
        .accessibilityValue([fromMe ? Self.you : from?.email, summary].compactMap { $0 }.joined(separator: ", "))
        #if os(iOS)
        .padding(.vertical, -10)
        #else
        .help(details ? "Hide message details" : "Show message details")
        #endif
    }

    private var full: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    addressHeader
                    if message.isDraft { Text("Draft").scaledFont(13).foregroundStyle(Theme.danger) }
                    if let editDraft {
                        Button("Edit", action: editDraft)
                            .buttonStyle(.plain).scaledFont(13, weight: .semibold).foregroundStyle(Theme.accent)
                    }
                    if let deleteDraft {
                        Button("Delete", action: deleteDraft)
                            .buttonStyle(.plain).scaledFont(13).foregroundStyle(Theme.secondary)
                    }
                    // Keep collapse off the parent so it never competes with the address buttons.
                    Spacer(minLength: 8).frame(height: 18).layoutPriority(-1)
                        .contentShape(Rectangle()).onTapGesture(perform: toggle)
                    if message.unsubscribed {
                        Text("Unsubscribed").scaledFont(12).foregroundStyle(Theme.secondary)
                    } else if let u = Unsubscribe(header: message.listUnsubscribe) {
                        UnsubscribeButton(header: u, content: content, perform: oneClick, open: unsubscribe)
                            .id(message.id)
                    }
                    Button(action: toggle) {
                        HStack(spacing: 6) {
                            if opened != nil { DoubleCheck() }
                            Text(RowDate.format(message.receivedAt)).scaledFont(12).foregroundStyle(Theme.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Collapse message")
                }
                .contextMenu { followUps }
                if details { detailRows.padding(.top, 6).transition(.opacity) }
                // Shown whenever it differs from the sender, because Reply goes there (not for one's own sent mail).
                if !details, !ownSent, !message.replyTo.isEmpty, Set(message.replyTo.map { $0.email.lowercased() }) != Set(message.from.map { $0.email.lowercased() }) {
                    let targets = message.replyTo.map { a in
                        a.displayName == a.email ? a.email : "\(a.displayName) <\(a.email)>"
                    }
                    Button(action: toggleDetails) {
                        Text("Replies go to " + targets.joined(separator: ", "))
                            .font(.caption).foregroundStyle(Theme.warning).lineLimit(2)
                    }
                    .buttonStyle(.plain)
                }
            }
            if blocked {
                imagesStrip
            } else if message.dmarc?.lowercased() == "fail" {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.shield").foregroundStyle(Theme.warning)
                    Text("Sender authentication failed").foregroundStyle(Theme.warning)
                    Spacer()
                }
                .scaledFont(12)
            }
            if let reading {
                page(reading)
            } else {
                Text(message.preview).modifier(BodyFont()).foregroundStyle(Theme.secondary)
            }
            attachments()
            if opensLine { OpenedLine(status: opened, remind: remind) }
        }
        #if os(macOS)
        .padding(.top, 16).padding(.bottom, 4)
        #else
        .padding(.horizontal, 24).padding(.vertical, 14)
        #endif
    }

    @ViewBuilder private var followUps: some View {
        if content?.html != nil {
            Toggle("Show Original", systemImage: "paintpalette", isOn: Binding(get: { original }, set: { originalPick = $0 }))
        }
        // The thread's More menu has these too (`FollowUpItems`).
        if let stopTracking { Button("Stop Tracking Opens", systemImage: "eye.slash", action: stopTracking) }
        if let remind {
            Menu("Remind Me If No Reply", systemImage: "bell") {
                ForEach(ReminderTime.allCases, id: \.self) { t in Button(t.title.prefix(1).uppercased() + t.title.dropFirst()) { remind(t) } }
            }
        }
    }

    /// A name in ink and its address beside it, or the address alone.
    private func addressLine(_ a: EmailAddress) -> Text {
        let name = a.displayName
        guard name != a.email else { return Text(a.email).foregroundStyle(Theme.ink) }
        let address = Text(" " + a.email).foregroundStyle(Theme.secondary)
        return Text("\(Text(name).foregroundStyle(Theme.ink))\(address)")
    }

    private var detailRows: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 5) {
            ForEach(message.addressFields, id: \.label) { field in
                GridRow {
                    Text(field.label).foregroundStyle(Theme.secondary).gridColumnAlignment(.trailing)
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(field.addresses.enumerated()), id: \.offset) { _, a in
                            addressLine(a)
                                .contextMenu {
                                    Button("Copy address") { Pasteboard.copy(a.email) }
                                    Button("Show contact") { contact(a) }
                                }
                        }
                    }
                }
            }
            GridRow {
                Text("Date").foregroundStyle(Theme.secondary)
                Text(message.receivedAt.formatted(date: .complete, time: .shortened)).foregroundStyle(Theme.ink)
            }
        }
        .scaledFont(13)
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var messageToggle: some View {
        Button { showsFullMessage.toggle() } label: {
            Image(systemName: "ellipsis")
                .scaledFont(12, weight: .bold)
                .foregroundStyle(Theme.secondary)
                .frame(width: 34, height: 16)
                .background(Theme.fill, in: Capsule())
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                #else
                .frame(minHeight: 22)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showsFullMessage ? "Collapse message" : "Show full message")
        .accessibilityValue(showsFullMessage ? "Expanded" : "Collapsed")
        #if os(iOS)
        .padding(.vertical, -7)
        #endif
    }

    private var imagesStrip: some View {
        let verified = message.dmarc?.lowercased() == "pass" && message.from.count == 1
        return HStack(spacing: 6) {
            #if os(macOS)
            Text(verified ? "Images not loaded ·" : "Sender unverified ·").foregroundStyle(Theme.secondary)
            Button("Load images", action: loadImages).buttonStyle(.plain).foregroundStyle(Theme.accent).help("⇧L")
            if verified, let alwaysLoadImages, let senderName = alwaysLoadSender {
                Text("·").foregroundStyle(Theme.secondary)
                Button("Always load from \(senderName)", action: alwaysLoadImages)
                    .buttonStyle(.plain).foregroundStyle(Theme.accent).lineLimit(1)
            }
            Spacer()
            #else
            Text(verified ? "Remote images not loaded" : "Sender unverified").foregroundStyle(Theme.secondary)
            Text("·").foregroundStyle(Theme.secondary)
            Button("Load images", action: loadImages).buttonStyle(.plain).foregroundStyle(Theme.accent).fontWeight(.medium)
            if verified, let alwaysLoadImages {
                Text("·").foregroundStyle(Theme.secondary)
                Button("Always", action: alwaysLoadImages).buttonStyle(.plain).foregroundStyle(Theme.accent).fontWeight(.medium)
            }
            Spacer()
            #endif
        }
        .scaledFont(12)
    }
}

/// A message body in a `MailWebView`, as tall as its content. Until the page has drawn, the message shows as text in
/// the page's own font (a plain-text message in full, an HTML one by its preview) and the page fades in over it, so
/// opening a message never shows a blank. The last measured height is reused, scaled to the width now, so a reopened
/// message, or one shown again after the Duo folds or unfolds, lays out without a jump.
struct BodyView: View {
    let document: String
    let mode: RemoteContent.Mode
    let key: String
    var placeholder = ""
    /// Drawn on a white card (designed mail): the placeholder text stays dark in either appearance.
    var onWhite = false
    let appointment: EmailAppointment?
    @State private var height: CGFloat
    @State private var ready = false
    /// The body text's size at the text size setting: the page is zoomed by as much.
    @ScaledMetric(relativeTo: TextSize.style(for: BodyFont.size)) private var textSize = BodyFont.size

    init(document: String, mode: RemoteContent.Mode, key: String, placeholder: String = "", onWhite: Bool = false,
         appointment: EmailAppointment? = nil) {
        self.appointment = appointment
        self.onWhite = onWhite
        self.document = document
        self.mode = mode
        self.key = key
        self.placeholder = placeholder
        _height = State(initialValue: MailWebView.height(for: key, width: nil) ?? 0)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            MailWebView(document: document, mode: mode, heightKey: key, height: $height, ready: $ready,
                        textZoom: textSize / BodyFont.size, onWhite: onWhite)
                .linkAppointments(appointment)
                .frame(height: max(height, 1))
                .opacity(ready ? 1 : 0)
            if !ready {
                Text(placeholder).modifier(BodyFont()).foregroundStyle(onWhite ? Theme.onMailCard : Theme.ink)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: ready)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if !ready, let h = MailWebView.height(for: key, width: width) { height = h }
        }
        .id(mode)
    }
}

/// `MailDocument.layout`'s body text, 15 px on a 1.45 line, grown as the page is at the text size setting: a body's
/// text before WebKit draws it, which then does not move.
struct BodyFont: ViewModifier {
    static let size: CGFloat = 15
    @ScaledMetric(relativeTo: TextSize.style(for: BodyFont.size)) private var points = BodyFont.size

    func body(content: Content) -> some View { content.font(.system(size: points)).lineSpacing(points * 3.8 / Self.size) }
}

/// The one feedback surface (design.md "Feedback"): every screen of both apps shows it at its bottom. One thing at a
/// time, newest kind first: a send that can still be called back, a calendar change, a deleted draft, a mail action,
/// each with Undo (`Z` on the Mac); then an error, with Retry; then a short notice.
public struct UndoToast: View {
    @Environment(AppState.self) private var app
    let model: AccountModel
    @State private var dismissedKey: String?
    @State private var dragY: CGFloat = 0

    public init(model: AccountModel) { self.model = model }

    private var activeKey: String? {
        if let pending = model.undoSend { return "send:\(pending.id)" }
        if model.sendingFromComposer { return "sending" }
        if let problem = model.sendProblem { return "problem:\(problem)" }
        if let t = model.calendarToast { return "cal:\(t)" }
        if let d = model.discardedDraft { return "draft:\(d.id)" }
        if let t = model.toast { return "toast:\(t.id)" }
        if let e = model.lastError, app.composerSession?.model !== model { return "err:\(e)" }
        if let n = model.notice { return "notice:\(n)" }
        return nil
    }

    public var body: some View {
        let key = activeKey
        Group {
            if let key, key != dismissedKey {
                if let pending = model.undoSend {
                    bar("Sending…", action: "Undo", countdown: Double(max(model.undoSendSeconds, 1)), key: key) {
                        #if os(iOS)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        #endif
                        app.undoSend(pending, in: model)
                    }
                } else if model.sendingFromComposer {
                    bar("Sending…", key: key)
                } else if let problem = model.sendProblem {
                    bar(problem, dismiss: { model.sendProblem = nil }, key: key)
                } else if let t = model.calendarToast {
                    bar(t, action: "Undo", countdown: 5, key: key) {
                        #if os(iOS)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        #endif
                        Task { await model.undoCalendar() }
                    }
                } else if model.discardedDraft != nil {
                    bar("Draft deleted", action: "Undo", countdown: 8, key: key) {
                        #if os(iOS)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        #endif
                        if let d = model.restoreDiscardedDraft() { app.edit(d, in: model) }
                    }
                } else if let t = model.toast {
                    bar(t.threadIds.count == 1 ? t.label : "\(t.label): \(t.threadIds.count) conversations", action: "Undo", countdown: 8, key: key) { [shown = model.toast] in
                        #if os(iOS)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        #endif
                        model.undo(shown)
                    }
                } else if let e = model.lastError, app.composerSession?.model !== model {
                    // The composer shows its own errors beside what they are about.
                    bar(e, action: "Retry", dismiss: { model.lastError = nil }, key: key) { model.retry() }
                } else if let n = model.notice {
                    bar(n, key: key)
                }
            }
        }
        .onChange(of: key) { _, next in
            if next != dismissedKey { dismissedKey = nil }
            dragY = 0
        }
        .animation(.snappy, value: key)
        .animation(.snappy, value: dismissedKey)
    }

    private func bar(_ text: String, action: String? = nil, dismiss: (() -> Void)? = nil, countdown: Double? = nil, key: String, run: @escaping () -> Void = {}) -> some View {
        HStack(spacing: 8) {
            if let countdown {
                ToastCountdownRing(duration: countdown)
                    .id(key)
            }
            Text(text).foregroundStyle(Theme.onStrip).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let action {
                Button(action: run) {
                    Text(action).fontWeight(.semibold).foregroundStyle(Theme.stripAction)
                        .padding(.horizontal, 6).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                #if os(macOS)
                .help(action == "Undo" ? "Z" : "")
                #endif
            }
            if let dismiss {
                Button(action: dismiss) {
                    Image(systemName: "xmark").scaledFont(12, weight: .semibold).foregroundStyle(Theme.stripSecondary)
                        .frame(width: 32, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
        .scaledFont(15)
        .padding(.leading, countdown == nil ? 20 : 14).padding(.trailing, action == nil ? 20 : 10).padding(.vertical, 4)
        .frame(minHeight: 52)
        #if os(macOS)
        .frame(minWidth: 320, maxWidth: 460)
        #endif
        .stripSurface(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        #if os(iOS)
        .offset(y: max(0, dragY))
        .opacity(Double(max(0.25, 1 - max(0, dragY) / 80)))
        .gesture(
            DragGesture(minimumDistance: 8)
                .onChanged { value in
                    if value.translation.height > 0 { dragY = value.translation.height }
                }
                .onEnded { value in
                    if value.translation.height > 28 || value.predictedEndTranslation.height > 56 {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        if let dismiss { dismiss() }
                        dismissedKey = key
                        dragY = 0
                    } else {
                        withAnimation(.snappy) { dragY = 0 }
                    }
                }
        )
        #endif
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// Subtle circular countdown indicator inside timed Undo toasts.
private struct ToastCountdownRing: View {
    let duration: Double
    @State private var remaining: CGFloat = 1

    var body: some View {
        ZStack {
            Circle()
                .stroke(Theme.stripSecondary.opacity(0.32), lineWidth: 2)
            Circle()
                .trim(from: 0, to: remaining)
                .stroke(Theme.stripAction, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 15, height: 15)
        .accessibilityHidden(true)
        .onAppear {
            remaining = 1
            withAnimation(.linear(duration: max(0.5, duration))) {
                remaining = 0
            }
        }
    }
}
