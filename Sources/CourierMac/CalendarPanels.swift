import AppKit
import MailCore
import MailUI
import SwiftUI

// The panels over the calendar: quick add, event details, the editor, the questions before a change, and the toast with
// Undo. Their keys are SwiftUI's while one is open (`MacWindow.handle` leaves them alone).

/// A card over the calendar: white, rounded, with a soft shadow.
struct PanelCard<Content: View>: View {
    var width: CGFloat
    @ViewBuilder var content: Content
    var body: some View {
        content
            .frame(width: width)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.raisedEdge))
            .shadow(color: .black.opacity(0.16), radius: 24, y: 8)
    }
}

/// A key on a dark button.
struct DarkKeyCap: View {
    let key: String
    var body: some View {
        Text(key).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.onPrimary.opacity(0.8))
            .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16)
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Theme.onPrimary.opacity(0.35)))
    }
}

struct DarkButton: View {
    let title: String
    var key: String?
    var wide = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 13, weight: .medium))
                if let key { DarkKeyCap(key: key) }
            }
            .foregroundStyle(Theme.onPrimary)
            .frame(maxWidth: wide ? .infinity : nil)
            .padding(.horizontal, 12).frame(height: 30)
            .background(Theme.primary, in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
    }
}

struct LightButton: View {
    let title: String
    var key: String?
    var on = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 13, weight: on ? .semibold : .regular))
                if let key { if on { DarkKeyCap(key: key) } else { KeyCap(key: key) } }
            }
            .foregroundStyle(on ? Theme.onPrimary : Theme.ink)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 10).frame(height: 28)
            .background(on ? Theme.primary : Theme.card, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(on ? .clear : Theme.chipEdge))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Quick add

/// Take focus once per opening, after the field is in its own window. Never move another window's caret.
private struct QuickAddField: NSViewRepresentable {
    let screen: CalendarScreen
    let text: String

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window,
                      window.makeFirstResponder(self) else { return }
                currentEditor()?.moveToEndOfDocument(nil)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(screen) }

    func makeNSView(context: Context) -> Field {
        let field = Field(string: text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 17)
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setAccessibilityLabel("Quick Add")
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        if field.stringValue != text { field.stringValue = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Field, context: Context) -> CGSize {
        CGSize(width: proposal.width ?? 120, height: nsView.intrinsicContentSize.height)
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        let screen: CalendarScreen
        init(_ screen: CalendarScreen) { self.screen = screen }

        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? Field else { return }
            screen.quickAdd?.text = field.stringValue
            screen.readQuickAdd()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): screen.commitQuickAdd(openEditor: false)
            case #selector(NSResponder.cancelOperation(_:)): screen.quickAdd = nil
            case #selector(NSResponder.insertTab(_:)):
                if screen.quickAdd?.asking != nil { screen.chooseGuest() }
                else { return screen.quickAdd?.pickCalendarRow(in: screen.model.calendars) == true }
            case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
                guard var q = screen.quickAdd else { return false }
                let step = selector == #selector(NSResponder.moveUp(_:)) ? -1 : 1
                if let guest = q.asking { q.choice = min(max(q.choice + step, 0), guest.candidates.count) }
                else if !q.moveCalendarRow(by: step, in: screen.model.calendars) { return false }
                screen.quickAdd = q
            default: return false
            }
            return true
        }
    }
}

/// `C` (MacQuickAdd artboard): one line, the words it understood tinted, what it will add under it, and "Which Priya?"
/// when a name matches more than one person.
struct QuickAddPanel: View {
    @Bindable var screen: CalendarScreen
    /// Over the mail, for an event from an email: adds it and opens a reply.
    var addAndReply: (() -> Void)?
    static func tint(_ k: QuickAdd.Kind) -> Color { CalendarText.tint(k) }

    var body: some View {
        let q = screen.quickAdd ?? QuickAddState()
        PanelCard(width: 600) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "plus").font(.system(size: 16)).foregroundStyle(Theme.secondary)
                    ZStack(alignment: .leading) {
                        // The words read, tinted under the typed text.
                        if let r = q.result, r.text == q.text { Text(Self.tinted(r)).font(.system(size: 17)).foregroundStyle(.clear) }
                        QuickAddField(screen: screen, text: q.text).id(q.id)
                    }
                    Text(CalendarSidebar.accountName(screen.model)).font(.system(size: 12)).foregroundStyle(Theme.secondary)
                }
                .padding(.horizontal, 16).frame(height: 46)
                if let src = q.source, !src.found.isEmpty { Divider(); foundTimes(src) }
                if let r = q.result {
                    Divider()
                    let target = screen.model.quickAddCalendar(for: q)
                    let pending = q.hasCalendarRequest && target == nil
                    let choices = q.calendarChoices(in: screen.model.calendars)
                    if !r.tokens.isEmpty, r.text == q.text {
                        tokenChips(r)
                        Divider()
                    }
                    preview(q.previewed ?? r, source: q.source, target: target)
                    if let g = q.asking { Divider(); chooser(g, choice: q.choice) }
                    else if !choices.isEmpty { Divider(); calendarChooser(choices, row: q.calendarRow) }
                    Divider()
                    HStack(spacing: 14) {
                        Spacer()
                        Button { if q.source != nil, let reply = addAndReply { reply() } else { screen.commitQuickAdd(openEditor: true) } } label: {
                            HStack(spacing: 6) { Text(q.source != nil && addAndReply != nil ? "Add and reply “see you then”" : "Open editor"); KeyCap(key: "⌘↩") }
                        }
                        .buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(Theme.ink)
                        DarkButton(title: "Add", key: "↩") { screen.commitQuickAdd(openEditor: false) }
                    }
                    .disabled(pending).opacity(pending ? 0.5 : 1)
                    .padding(.horizontal, 12).frame(height: 50)
                }
            }
        }
        .onKeyPress(.escape) { screen.quickAdd = nil; return .handled }
    }

    static func tinted(_ r: QuickAdd.Result) -> AttributedString { CalendarText.tinted(r) }

    private func tokenChips(_ r: QuickAdd.Result) -> some View {
        FlowRow(spacing: 6) {
            ForEach(Array(r.tokens.enumerated()), id: \.offset) { _, token in
                let word = String(r.text[token.range])
                Button {
                    screen.quickAdd?.restore(token, using: screen.model.quickAddParser())
                } label: {
                    HStack(spacing: 4) {
                        Text(word)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Theme.secondary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .frame(maxWidth: 260)
                    .background(Self.tint(token.kind), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Keep “\(word)” as title text")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "Times in this conversation": each with the sentence it came from, who wrote it, and whether the user is free.
    private func foundTimes(_ src: EmailSource) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Times in this conversation").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.secondary)
                .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 4)
            ForEach(Array(src.found.prefix(9).enumerated()), id: \.offset) { i, f in
                option(i == src.picked, key: i == src.picked ? "↩" : "⌘\(i + 1)", always: true) {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(Self.foundWhen(f)).fontWeight(.semibold)
                            if src.notes.indices.contains(i) {
                                Text(src.notes[i].text).foregroundStyle(src.notes[i].free ? Theme.free : Theme.warning)
                            }
                        }
                        Text("“\(f.sentence)” · \(f.author ?? "you"), \(f.sent.formatted(.dateTime.month(.abbreviated).day()))")
                            .foregroundStyle(Theme.secondary).lineLimit(1)
                    }
                    .padding(.vertical, 4)
                } action: { screen.pickFound(i) }
            }
        }
        .padding(.bottom, 8)
    }

    /// "Thu, Dec 10 · 3:00 PM", "Fri, Dec 11 · morning".
    static func foundWhen(_ f: EmailTimes.Found) -> String {
        let day = f.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        return "\(day) · \(f.part ?? f.start.formatted(date: .omitted, time: .shortened))"
    }

    private func preview(_ r: QuickAdd.Result, source: EmailSource?, target: CalendarInfo?) -> some View {
        let model = screen.model
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 20, verticalSpacing: 8) {
            row("Title") { Text(r.title.isEmpty ? "New event" : r.title).fontWeight(.semibold) }
            row("When") { when(r) }
            if let p = r.place {
                row("Location") {
                    HStack(spacing: 6) {
                        if let service = MeetingLink.serviceKind(in: p) { MeetingServiceBadge(service: service, size: 14) }
                        Text(p).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            if !r.guests.isEmpty {
                row("Guests") {
                    HStack(spacing: 6) {
                        ForEach(r.guests, id: \.typed) { g in
                            Text(g.chosen?.name ?? g.chosen?.email ?? g.typed)
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(Theme.fill, in: Capsule())
                                .foregroundStyle(g.chosen == nil ? Theme.secondary : Theme.ink)
                        }
                        Text(model.context.isSample ? "sample only" : r.guests.count == 1 ? "gets an invitation" : "get invitations").foregroundStyle(Theme.secondary)
                    }
                }
            }
            if let src = source, !src.guests.isEmpty {
                row("Guests") {
                    HStack(spacing: 6) {
                        ForEach(src.guests.prefix(4), id: \.email) { g in
                            Text(g.name ?? g.email).padding(.horizontal, 8).padding(.vertical, 2).background(Theme.fill, in: Capsule())
                        }
                        if src.guests.count > 4 { Text("and \(src.guests.count - 4) more") }
                        Text("from the conversation").foregroundStyle(Theme.secondary)
                    }
                }
            }
            if source?.messageId != nil { row("Notes") { Text("Links back to this conversation").foregroundStyle(Theme.secondary) } }
            row("Calendar") {
                HStack(spacing: 6) {
                    QuickAddCalendarMenu(calendars: model.calendars, selected: target) { screen.quickAdd?.chooseCalendar($0) }
                    if let a = r.alert {
                        Text("· alert \(CalendarText.alertLabel(Int(a / 60)))").foregroundStyle(Theme.secondary)
                    } else if !r.isAllDay, let def = model.calendarSettings.defaultAlertMinutes {
                        Text("· default alert \(CalendarText.alertLabel(def))").foregroundStyle(Theme.secondary)
                    }
                    if let rule = r.recurrence {
                        Text("· repeats \(AccountContext.repeatWords(rule))").foregroundStyle(Theme.secondary)
                    } else if r.repeatNeedsEditor {
                        Text("· custom repeat").foregroundStyle(Theme.secondary)
                    }
                }
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func when(_ r: QuickAdd.Result) -> some View {
        if let p = r.problem {
            Text(CalendarText.problem(p)).foregroundStyle(Theme.danger)
        } else if let s = r.start, let e = r.end {
            HStack(spacing: 6) {
                Text(Self.whenLine(s, e, allDay: r.isAllDay, zone: r.timeZone))
                let busy = conflicts(s, e)
                if !r.isAllDay {
                    Text(busy.isEmpty ? "Free then" : "Overlaps \(busy[0])").fontWeight(.medium)
                        .foregroundStyle(busy.isEmpty ? Theme.free : Theme.warning)
                }
            }
        } else {
            Text("Add a day or time").foregroundStyle(Theme.secondary)
        }
    }

    /// Timed events of the shown calendars that overlap.
    private func conflicts(_ s: Date, _ e: Date) -> [String] {
        screen.items.filter { !$0.item.allDay && !$0.item.declined && !$0.item.cancelled && $0.item.start < e && $0.item.end > s }.map(\.item.summary)
    }

    /// "Thu, Dec 10 · 3:00 – 3:45 PM Pacific".
    static func whenLine(_ s: Date, _ e: Date, allDay: Bool, zone: TimeZone?) -> String { CalendarText.whenLine(s, e, allDay: allDay, zone: zone) }

    private func row<V: View>(_ label: String, @ViewBuilder _ value: () -> V) -> some View {
        GridRow {
            Text(label).foregroundStyle(Theme.secondary).gridColumnAlignment(.leading)
            value()
        }
    }

    private func calendarChooser(_ choices: [CalendarInfo], row: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Which calendar?").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.secondary)
                .padding(.horizontal, 16).padding(.top, 10)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(Array(choices.enumerated()), id: \.element.href) { i, calendar in
                            option(i == row, key: "Tab") {
                                Circle().fill(CalendarText.color(calendar.color)).frame(width: 9, height: 9)
                                Text(calendar.name)
                            } action: {
                                screen.quickAdd?.chooseCalendar(calendar)
                            }
                            .id(i)
                        }
                    }
                }
                .frame(height: CGFloat(min(choices.count, 5) * 32))
                .onChange(of: row) { _, next in proxy.scrollTo(next) }
            }
        }
        .padding(.bottom, 8)
    }

    private func chooser(_ g: QuickAdd.Guest, choice: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Which \(g.typed)?").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.secondary)
                .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 4)
            ForEach(Array(g.candidates.enumerated()), id: \.offset) { i, c in
                option(i == choice, key: "Tab") {
                    HStack(spacing: 6) { Text(c.name ?? c.email); if c.name != nil { Text(c.email).foregroundStyle(Theme.secondary) } }
                } action: {
                    screen.quickAdd?.choice = i
                    screen.chooseGuest()
                }
            }
            option(choice == g.candidates.count, key: "Tab") {
                Text("Keep “\(g.typed)” in the title, invite no one")
            } action: {
                screen.quickAdd?.choice = g.candidates.count
                screen.chooseGuest()
            }
        }
        .padding(.bottom, 8)
    }

    private func option<L: View>(_ on: Bool, key: String, always: Bool = false, @ViewBuilder label: () -> L, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                label().font(.system(size: 13)).foregroundStyle(Theme.ink)
                Spacer()
                if on || always { KeyCap(key: key) }
            }
            .padding(.horizontal, 10).frame(minHeight: 30)
            .background(on ? Theme.tabOn : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
    }
}

// MARK: - Details

/// Event details beside the block (MacEvent artboard).
struct EventDetailsCard: View {
    @Bindable var screen: CalendarScreen
    let item: CalendarItem

    var body: some View {
        let d = screen.details, model = screen.model
        let cal = model.calendars.first { $0.href == item.calendarHref }
        let also = screen.items.first { $0.id == item.id }?.also ?? []
        PanelCard(width: 340) {
            VStack(alignment: .leading, spacing: 0) {
                // A long guest list or notes scroll in a short window; the footer stays.
                ViewThatFits(in: .vertical) {
                    info(d, model: model, cal: cal, also: also)
                    ScrollView { info(d, model: model, cal: cal, also: also) }
                }
                Divider()
                HStack(spacing: 4) {
                    if d?.readOnly == false {
                        footer("Edit", key: "E") { screen.openEditor() }
                        footer("Duplicate", key: "D") { screen.duplicate() }
                        footer("Delete", key: "⌫") { screen.deleteSelected() }
                    } else if d?.readOnly == true {
                        Text("Read-only calendar").font(.system(size: 12.5)).foregroundStyle(Theme.secondary).padding(.horizontal, 10)
                    }
                    Spacer()
                }
                .padding(8)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Event details")
    }

    @ViewBuilder private func info(_ d: EventDetails?, model: AccountModel, cal: CalendarInfo?, also: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        calendarTag(cal)
                        ForEach(also, id: \.self) { href in
                            Text("· also on").foregroundStyle(Theme.secondary)
                            calendarTag(model.calendars.first { $0.href == href })
                        }
                        if d?.pending == true { Circle().fill(Theme.secondary).frame(width: 5, height: 5).help("Not on the server yet") }
                    }
                    .font(.system(size: 12))
                    Text(item.shownTitle).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.ink)
                        .strikethrough(item.cancelled)
                    TimelineView(.periodic(from: .now, by: 30)) { tl in
                        HStack(spacing: 5) {
                            Text(Self.timeLine(item)).foregroundStyle(Theme.ink)
                            if let c = Self.countdown(item, now: tl.date) { Text(c).fontWeight(.semibold).foregroundStyle(Theme.accent) }
                        }
                        .font(.system(size: 13))
                    }
                    if let p = item.location, !p.isEmpty, item.joinURL?.absoluteString != p {
                        Text(p).font(.system(size: 13)).foregroundStyle(Theme.secondary)
                    }
                    if let r = d?.repeats { Text("Repeats \(r)").font(.system(size: 12.5)).foregroundStyle(Theme.secondary) }
                    if let d, let alert = CalendarText.effectiveAlertLabel(for: d.fields, defaultMinutes: model.calendarSettings.defaultAlertMinutes) {
                        HStack(spacing: 4) {
                            Image(systemName: "bell").font(.system(size: 11))
                            Text(alert)
                        }
                        .font(.system(size: 12.5)).foregroundStyle(Theme.secondary)
                    }
                    if let join = item.joinURL {
                        HStack(spacing: 8) {
                            DarkButton(title: "Join \(Self.host(join))", key: "⌘J", wide: true) { MeetingLink.open(join) }
                            Button("Copy link") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(join.absoluteString, forType: .string)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.top, 4)
                    }
                }
                .padding(16)
                if let d, d.myAnswer != nil, !d.readOnly {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Your answer" + (d.organizer.map { o in " · invited by \(d.attendees.first { $0.email.lowercased() == o.lowercased() }?.name ?? o)" } ?? ""))
                            .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                        HStack(spacing: 6) {
                            ForEach([("Yes", "ACCEPTED", "⌥Y"), ("Maybe", "TENTATIVE", "⌥M"), ("No", "DECLINED", "⌥N")], id: \.1) { t, p, k in
                                LightButton(title: t, key: k, on: d.myAnswer == p) { screen.answer(p) }
                            }
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
                if let d, !d.attendees.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 5) {
                        // An organizer who isn't also listed as a guest still heads the list.
                        if let o = d.organizer, !d.attendees.contains(where: { $0.email.lowercased() == o.lowercased() }) {
                            HStack(spacing: 4) {
                                Text(d.mine ? "You" : o).foregroundStyle(Theme.ink)
                                Text("organizer").foregroundStyle(Theme.secondary)
                            }
                        }
                        ForEach(d.attendees, id: \.email) { a in
                            let me = d.me.contains(a.email.lowercased())
                            HStack {
                                Text(me ? "You" : a.name ?? a.email).foregroundStyle(Theme.ink)
                                if d.organizer?.lowercased() == a.email.lowercased() { Text("organizer").foregroundStyle(Theme.secondary) }
                                Spacer()
                                Text(Self.answer(a.partstat)).foregroundStyle(Theme.secondary)
                            }
                        }
                    }
                    .font(.system(size: 13))
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
                if let e = screen.detailsEmail {
                    Divider()
                    Button { screen.openEmail() } label: {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(e.subject.isEmpty ? "(no subject)" : e.subject).foregroundStyle(Theme.ink).lineLimit(1)
                                Text([e.from, e.date.formatted(.dateTime.month(.abbreviated).day()), "open the email"].compactMap { $0 }.joined(separator: " · "))
                                    .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                            }
                            Spacer()
                            KeyCap(key: "O")
                        }
                        .font(.system(size: 13))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
                if let notes = d?.fields.notes, !notes.isEmpty {
                    Divider()
                    Text(notes).font(.system(size: 13)).foregroundStyle(Theme.ink).lineLimit(8)
                        .textSelection(.enabled)
                        .padding(.horizontal, 16).padding(.vertical, 12)
                }
        }
    }

    private func calendarTag(_ c: CalendarInfo?) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(CalendarStyle.color(c?.color)).frame(width: 8, height: 8)
            Text(c?.name ?? "").foregroundStyle(Theme.secondary)
        }
    }

    private func footer(_ title: String, key: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) { Text(title); KeyCap(key: key) }
                .font(.system(size: 13)).foregroundStyle(Theme.ink)
                .padding(.horizontal, 10).frame(height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    static func answer(_ partstat: String) -> String { CalendarText.answer(partstat) }

    static func host(_ url: URL) -> String { CalendarText.host(url) }

    /// "Tue, Dec 8 · 11:00 AM – 12:00 PM", "Tue, Dec 8 · all day".
    static func timeLine(_ i: CalendarItem) -> String { CalendarText.timeLine(i) }

    /// "in 1h 12m" before it starts on the day, "now" while it runs.
    static func countdown(_ i: CalendarItem, now: Date) -> String? { CalendarText.countdown(i, now: now) }
}

/// Where the open details sit: the selected block's bounds.
struct DetailsAnchorKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

// MARK: - Editor

/// The editor (MacEditor artboard): every field in one card, with the day beside it.
struct EventEditorCard: View {
    @Bindable var screen: CalendarScreen
    @FocusState private var focus: Field?
    enum Field { case title, when, guests, place, notes }

    /// What was last shown: the card can be drawn once more as it closes, after the editor is gone.
    @State private var shown: EditorState?

    var body: some View {
        if let e = screen.editor ?? shown { content(e).onChange(of: screen.editor?.fields, initial: true) { shown = screen.editor ?? shown } }
    }

    @ViewBuilder private func content(_ e: EditorState) -> some View {
        let cal = screen.model.calendars.first { $0.href == e.calendar }
        PanelCard(width: 780) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 3).fill(CalendarStyle.color(cal?.color)).frame(width: 12, height: 12)
                    TextField("Title", text: bind(\.fields.summary)).textFieldStyle(.plain).font(.system(size: 19, weight: .semibold))
                        .focused($focus, equals: .title)
                        .disabled(e.guestOnly)
                    if e.dirty {
                        Text(e.item == nil ? "New" : "Edited · not saved").font(.system(size: 12))
                            .foregroundStyle(e.closing ? Theme.danger : Theme.secondary)
                    }
                }
                .padding(.horizontal, 20).frame(height: 54)
                Divider()
                HStack(alignment: .top, spacing: 0) {
                    form(e).padding(.horizontal, 20).padding(.vertical, 8).frame(maxWidth: .infinity)
                    Rectangle().fill(Theme.hairline).frame(width: 1)
                    DayPreview(screen: screen, fields: e.fields, hex: cal?.color, editing: e.item?.id)
                        .frame(width: 220)
                        .background(Theme.page)
                }
                .frame(height: 430)
                Divider()
                HStack(spacing: 12) {
                    Button("Duplicate") { screen.duplicateEditor() }.buttonStyle(.plain).keyboardShortcut("d", modifiers: .command)
                    if e.item != nil {
                        Button("Delete") {
                            guard let item = e.item else { return }
                            screen.editor = nil
                            screen.selected = item.id
                            screen.deleteSelected()
                        }
                        .buttonStyle(.plain).keyboardShortcut(.delete, modifiers: .command)
                    }
                    Spacer()
                    Button { screen.escapeEditor() } label: { HStack(spacing: 6) { Text("Cancel"); KeyCap(key: "esc") } }
                        .buttonStyle(.bordered)
                    DarkButton(title: "Save", key: "⌘↩") { screen.saveEditor() }.keyboardShortcut(.return, modifiers: .command)
                        .disabled(!e.canSave).opacity(e.canSave ? 1 : 0.4)
                }
                .font(.system(size: 13))
                .padding(.horizontal, 20).frame(height: 54)
            }
        }
        .onAppear { focus = e.item == nil && e.fields.summary.isEmpty ? .title : .when }
        .onExitCommand { screen.escapeEditor() }
    }

    private func bind<T>(_ k: WritableKeyPath<EditorState, T>) -> Binding<T> {
        Binding(get: { (screen.editor ?? shown)![keyPath: k] }, set: { screen.editor?[keyPath: k] = $0; screen.editor?.closing = false })
    }

    private func optional(_ k: WritableKeyPath<EventFields, String?>) -> Binding<String> {
        Binding(get: { screen.editor?.fields[keyPath: k] ?? "" }, set: { v in
            screen.editor?.fields[keyPath: k] = v.isEmpty ? nil : v
            screen.editor?.closing = false
        })
    }

    static var repeats: [(String, String?)] { CalendarText.repeats }
    static func unmatched(_ names: [String]) -> String { CalendarText.unmatched(names) }
    static var alerts: [(String, Int?)] { CalendarText.alerts }

    @ViewBuilder private func form(_ e: EditorState) -> some View {
        let writable = screen.model.calendars.filter { !$0.readOnly }
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 0) {
            field("When") {
                HStack(spacing: 10) {
                    // Read as typed, so the line beside it and the day on the right follow.
                    TextField("thu 3pm 45m", text: Binding(get: { (screen.editor ?? shown)?.when ?? "" }, set: { v in
                        screen.editor?.when = v; screen.editor?.closing = false; screen.readEditorWhen()
                    }))
                        .textFieldStyle(.roundedBorder).frame(width: 150)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(e.whenProblem ? Theme.danger : .clear, lineWidth: 1.5))
                        .focused($focus, equals: .when)
                        .onSubmit { screen.readEditorWhen() }
                        .onChange(of: focus) { old, _ in if old == .when { screen.readEditorWhen() } }
                        .disabled(e.guestOnly)
                    if e.whenProblem {
                        Text("Couldn’t read “\(e.when)”").foregroundStyle(Theme.danger).lineLimit(1)
                    } else {
                        Text(QuickAddPanel.whenLine(e.fields.start, e.fields.end, allDay: e.fields.allDay, zone: e.shownZone))
                            .foregroundStyle(Theme.ink).lineLimit(1)
                    }
                }
            }
            field("Zone") {
                HStack(spacing: 12) {
                    Text((e.shownZone ?? .current).localizedName(for: .generic, locale: .current) ?? "")
                        .padding(.horizontal, 8).padding(.vertical, 3).background(Theme.fill, in: RoundedRectangle(cornerRadius: 5))
                    Toggle("All day", isOn: Binding(get: { screen.editor?.fields.allDay ?? false }, set: { on in
                        screen.editor?.setAllDay(on)
                        screen.editor?.closing = false
                    }))
                    .toggleStyle(.checkbox)
                    .disabled(e.guestOnly)
                }
            }
            field("Repeat") {
                Picker("", selection: bind(\.fields.recurrence)) {
                    ForEach(Self.repeats, id: \.0) { t, r in Text(t).tag(r) }
                    if let r = e.fields.recurrence, !Self.repeats.contains(where: { $0.1 == r }) {
                        let words = AccountContext.repeatWords(r)
                        Text(words.prefix(1).uppercased() + words.dropFirst()).tag(Optional(r))
                    }
                }
                .labelsHidden().fixedSize()
                .disabled(e.guestOnly)
            }
            field("Guests") {
                VStack(alignment: .leading, spacing: 6) {
                    FlowRow(spacing: 6) {
                        ForEach(e.fields.guests, id: \.email) { g in
                            HStack(spacing: 4) {
                                Text(g.name ?? g.email)
                                Button { screen.editor?.fields.guests.removeAll { $0.email == g.email } } label: { Image(systemName: "xmark").font(.system(size: 9)) }
                                    .buttonStyle(.plain).accessibilityLabel("Remove \(g.name ?? g.email)")
                            }
                            .padding(.horizontal, 8).padding(.vertical, 3).background(Theme.fill, in: Capsule())
                        }
                        TextField("Add guests", text: bind(\.guestText)).textFieldStyle(.plain).frame(minWidth: 120)
                            .focused($focus, equals: .guests)
                            .onSubmit { if var x = screen.editor { screen.addGuests(&x); screen.editor = x } }
                            .onChange(of: e.guestText) { if !(screen.editor?.unmatchedGuests.isEmpty ?? true) { screen.editor?.unmatchedGuests = [] } }
                    }
                    if !e.unmatchedGuests.isEmpty {
                        Text(Self.unmatched(e.unmatchedGuests)).foregroundStyle(Theme.danger)
                    }
                    if !screen.model.context.isSample, !e.fields.guests.isEmpty { Toggle("Send invitation", isOn: bind(\.notify)).toggleStyle(.checkbox) }
                }
                .disabled(e.guestOnly)
            }
            field("Location") {
                HStack(spacing: 6) {
                    if let service = MeetingLink.serviceKind(in: e.locationText) { MeetingServiceBadge(service: service, size: 14) }
                    TextField("Add location or meeting link", text: Binding(
                        get: { screen.editor?.locationText ?? "" },
                        set: { screen.editor?.locationText = $0 }
                    ))
                    .textFieldStyle(.plain).focused($focus, equals: .place).disabled(e.guestOnly)
                }
            }
            field("Calendar") {
                HStack(spacing: 10) {
                    Picker("", selection: bind(\.calendar)) {
                        if e.calendar == nil { Text("Choose a calendar").tag(nil as String?) }
                        ForEach(writable) { c in Text(c.name).tag(Optional(c.href)) }
                    }
                    .labelsHidden().fixedSize()
                    .disabled(e.guestOnly)
                    Picker("", selection: bind(\.alertMinutes)) {
                        ForEach(CalendarText.alertChoices(including: e.alertMinutes), id: \.0) { t, m in Text(t).tag(m) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
            field("Notes", last: true) {
                TextField("Add notes", text: optional(\.notes), axis: .vertical).textFieldStyle(.plain).lineLimit(3...6)
                    .focused($focus, equals: .notes)
                    .disabled(e.guestOnly)
            }
        }
        .font(.system(size: 13))
    }

    private func field<V: View>(_ label: String, last: Bool = false, @ViewBuilder _ value: () -> V) -> some View {
        GridRow {
            Text(label).foregroundStyle(Theme.secondary).frame(width: 64, alignment: .leading)
            VStack(alignment: .leading, spacing: 0) {
                value().padding(.vertical, 9)
                if !last { Rectangle().fill(Theme.cardRule).frame(height: 1) }
            }
        }
    }
}

/// The editor's day: its timeline around the event, with the other events of that day.
struct DayPreview: View {
    let screen: CalendarScreen
    let fields: EventFields
    let hex: String?
    let editing: String?

    var body: some View {
        let cal = Calendar.current, day = cal.startOfDay(for: fields.start)
        let others = CalendarGrid.merge(screen.model.calendarItems, calendars: screen.model.calendars, hidden: screen.hidden)
            .map(\.item)
            .filter { $0.id != editing && !$0.allDay && cal.isDate($0.start, inSameDayAs: day) }
        let busy = others.contains { $0.start < fields.end && $0.end > fields.start && !$0.declined }
        let from = fields.allDay ? 8 : max(0, min(Int(CalendarGrid.clockHours(fields.start, on: day)) - 2, 17)), hh: CGFloat = 56
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Text(day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())).fontWeight(.semibold)
                if !fields.allDay { Text(busy ? "· busy then" : "· free then").foregroundStyle(busy ? Theme.warning : Theme.free) }
            }
            .font(.system(size: 12.5))
            .padding(.horizontal, 14).padding(.top, 14)
            ZStack(alignment: .topLeading) {
                ForEach(0..<7, id: \.self) { i in
                    HStack(spacing: 6) {
                        Text(CalendarStyle.hour(from + i)).font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1).fixedSize().frame(width: 34, alignment: .trailing)
                        Rectangle().fill(Theme.hairline).frame(height: 1)
                    }
                    .offset(y: CGFloat(i) * hh)
                }
                ForEach(others) { o in block(o.shownTitle, o.start, o.end, o.color, strong: false, day: day, from: from, hh: hh) }
                if !fields.allDay { block(fields.summary.isEmpty ? "New event" : fields.summary, fields.start, fields.end, hex, strong: true, day: day, from: from, hh: hh) }
            }
            .frame(maxWidth: .infinity, minHeight: 7 * hh, maxHeight: 7 * hh, alignment: .topLeading)
            .padding(.horizontal, 10)
            .clipped()
            Spacer(minLength: 0)
        }
    }

    private func block(_ title: String, _ s: Date, _ e: Date, _ c: String?, strong: Bool, day: Date, from: Int, hh: CGFloat) -> some View {
        let top = (CalendarGrid.clockHours(s, on: day) - Double(from)) * Double(hh), height = max(e.timeIntervalSince(s) / 3600 * Double(hh), 16)
        return Text(title).font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(strong ? CalendarText.onSolid(c) : CalendarText.ink(c))
            .padding(6)
            .frame(width: 150, height: height - 2, alignment: .topLeading)
            .background(strong ? CalendarStyle.color(c) : CalendarText.fill(c), in: RoundedRectangle(cornerRadius: 5))
            .offset(x: 42, y: top + 1)
            .opacity(top + height < 0 ? 0 : 1)
    }
}

// MARK: - Questions

/// "Change which events?" and "Tell the guests?" (MacAsks artboard): `↑ ↓` and `↩`, `D` for Don't send, `Esc` back.
struct CalendarAskCard: View {
    @Bindable var screen: CalendarScreen
    @FocusState private var focused: Bool

    var body: some View {
        if let a = screen.ask { content(a) }
    }

    @ViewBuilder private func content(_ a: CalendarAsk) -> some View {
        PanelCard(width: 380) {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(a.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ink)
                    if let d = a.detail { Text(d).font(.system(size: 12.5)).foregroundStyle(Theme.secondary) }
                }
                .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 10)
                VStack(spacing: 2) {
                    ForEach(Array(a.options.enumerated()), id: \.offset) { i, o in
                        let on = i == a.choice, dark = on && a.kind == .notify
                        Button { screen.answerAsk(i) } label: {
                            HStack {
                                Text(o).font(.system(size: 13, weight: dark ? .semibold : .regular)).foregroundStyle(dark ? Theme.onPrimary : Theme.ink)
                                Spacer()
                                let key = a.keys.indices.contains(i) && !a.keys[i].isEmpty ? a.keys[i] : on ? "↩" : ""
                                if !key.isEmpty { if dark { DarkKeyCap(key: key) } else { KeyCap(key: key) } }
                            }
                            .padding(.horizontal, 10).frame(height: 32)
                            .background(dark ? Theme.primary : on ? Theme.tabOn : .clear, in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 12)
                Divider()
                HStack {
                    Spacer()
                    Button { screen.cancelAsk() } label: { HStack(spacing: 6) { KeyCap(key: "esc"); Text("back") } }
                        .buttonStyle(.plain).font(.system(size: 12.5)).foregroundStyle(Theme.secondary)
                }
                .padding(.horizontal, 16).frame(height: 36)
                .background(Theme.page)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.downArrow) { screen.moveAsk(1); return .handled }
        .onKeyPress(.upArrow) { screen.moveAsk(-1); return .handled }
        .onKeyPress(.return) { screen.answerAsk(); return .handled }
        .onKeyPress(.escape) { screen.cancelAsk(); return .handled }
        .onKeyPress("d") { if a.kind == .notify { screen.answerAsk(1); return .handled }; return .ignored }
    }
}

// MARK: - Toast

