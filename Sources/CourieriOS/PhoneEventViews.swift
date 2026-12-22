#if os(iOS)
import MailCore
import MailUI
import SwiftUI

// MARK: - Event details

/// PhoneEvent: the calendar, title, time with its countdown, Join, the answer, guests, the email it came from, notes and
/// the alert. Edit in the header; Duplicate and Delete under More.
struct PhoneEventDetails: View {
    let cal: PhoneCalendar
    let item: CalendarItem
    let openThread: (String) -> Void
    /// Beside the days on a wide screen, with its own Close, Edit and More, rather than pushed.
    var panel = false
    @State private var details: EventDetails?
    @State private var confirmDelete = false

    /// The occurrence as stored now: an answer or an edit shows at once.
    private var live: CalendarItem { cal.model.calendarItems.first { $0.id == item.id } ?? item }

    var body: some View {
        let item = live
        Group {
            if panel {
                VStack(spacing: 0) {
                    HStack(spacing: 18) {
                        Button { cal.open = nil } label: { Image(systemName: "xmark").scaledFont(16, weight: .medium) }
                            .accessibilityLabel("Close")
                        Spacer()
                        if let d = details, !d.readOnly { Button("Edit") { cal.edit(item, d) } }
                        more(item)
                    }
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 20).frame(minHeight: 48)
                    content(item)
                }
            } else {
                content(item)
                    .toolbar {
                        if let d = details, !d.readOnly {
                            ToolbarItem(placement: .topBarTrailing) { Button("Edit") { cal.edit(item, d) } }
                        }
                        ToolbarItem(placement: .topBarTrailing) { more(item) }
                    }
                    .toolbar(.visible, for: .navigationBar)
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .background(Theme.ground)
        .modifier(CalendarAskDialog(cal: cal, onDetails: true))
        .confirmationDialog("Delete this event?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { if let d = details { cal.delete(item, d) } }
        }
        .task(id: item) { details = await cal.model.eventDetails(item) }
        // An answer or an edit read again.
        .onChange(of: cal.model.calendarItems) { Task { details = await cal.model.eventDetails(live) } }
    }

    private func content(_ item: CalendarItem) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    top(item, now: context.date)
                    if let d = details {
                        if d.myAnswer != nil { answers(item, d) }
                        if !d.attendees.isEmpty { guests(d) }
                        if let link = d.fields.emailLink, let e = cal.model.linkedEmail(messageId: link) { email(e) }
                        if let notes = d.fields.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                            section("text.alignleft") { Text(notes).scaledFont(16).foregroundStyle(Theme.ink).textSelection(.enabled) }
                        }
                        if let alert = CalendarText.effectiveAlertLabel(for: d.fields, defaultMinutes: cal.model.calendarSettings.defaultAlertMinutes) {
                            section("bell") { Text(alert).scaledFont(16) }
                        }
                        if let r = d.repeats { section("repeat") { Text("Repeats \(r)").scaledFont(16) } }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 40)
            }
        }
    }

    private func more(_ item: CalendarItem) -> some View {
        Menu {
            if let d = details {
                Button { cal.duplicate(item, d) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                if let url = item.joinURL { Button { Pasteboard.copy(url.absoluteString) } label: { Label("Copy Join Link", systemImage: "link") } }
                Button { Pasteboard.copy(Self.oneLine(item)) } label: { Label("Copy Event", systemImage: "doc.on.doc") }
                if !cal.readOnly(item) {
                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
                }
            }
        } label: { Image(systemName: "ellipsis") }
        .accessibilityLabel("More")
    }

    /// "Thu, Dec 10, 3:00 to 3:45 PM, Sightglass Coffee", for pasting.
    static func oneLine(_ i: CalendarItem) -> String {
        [i.shownTitle, CalendarText.timeLine(i).replacingOccurrences(of: " · ", with: ", "), i.location].compactMap { $0 }.filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    private func top(_ item: CalendarItem, now: Date) -> some View {
        let also = cal.items.first { $0.item.id == item.id }?.also ?? []
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Circle().fill(CalendarText.color(item.color)).frame(width: 8, height: 8)
                Text(item.calendarName).foregroundStyle(Theme.ink)
                if !also.isEmpty {
                    let names = also.compactMap { h in cal.model.calendars.first { $0.href == h }?.name }
                    Text("· also on \(names.joined(separator: ", ")), shown once").foregroundStyle(Theme.secondary)
                }
            }
            .scaledFont(13)
            Text(item.shownTitle).scaledFont(26, weight: .bold).foregroundStyle(Theme.ink)
                .strikethrough(item.cancelled)
            HStack(spacing: 6) {
                Text(CalendarText.timeLine(item))
                if let c = CalendarText.countdown(item, now: now) { Text(c).fontWeight(.semibold).foregroundStyle(Theme.accent) }
            }
            .scaledFont(16).foregroundStyle(Theme.ink)
            if let p = item.location, !p.isEmpty, !p.hasPrefix("http"), !(item.joinURL.map { CalendarText.host($0).localizedCaseInsensitiveContains(p) } ?? false) {
                Text(p).scaledFont(15).foregroundStyle(Theme.secondary)
            }
            if let url = item.joinURL, !item.cancelled {
                HStack(spacing: 10) {
                    Button { MeetingLink.open(url) } label: {
                        Text("Join \(CalendarText.host(url))").scaledFont(16, weight: .semibold).foregroundStyle(Theme.onPrimary)
                            .padding(.vertical, 8).frame(maxWidth: .infinity).frame(minHeight: 48)
                            .background(Theme.primary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    Button { Pasteboard.copy(url.absoluteString) } label: {
                        Image(systemName: "doc.on.doc").scaledFont(16).foregroundStyle(Theme.ink)
                            .frame(width: 48, height: 48).overlay(Circle().strokeBorder(Theme.chipEdge))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy Join Link")
                }
                .padding(.top, 4)
            }
        }
        .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 14)
    }

    private func answers(_ item: CalendarItem, _ d: EventDetails) -> some View {
        let by = d.organizer.flatMap { o in d.attendees.first { $0.email.lowercased() == o.lowercased() }?.name ?? o }
        return VStack(alignment: .leading, spacing: 8) {
            Text(["Your answer", by.map { "invited by \($0)" }].compactMap { $0 }.joined(separator: " · "))
                .scaledFont(13).foregroundStyle(Theme.secondary)
            HStack(spacing: 8) {
                ForEach([("Yes", "ACCEPTED"), ("Maybe", "TENTATIVE"), ("No", "DECLINED")], id: \.1) { label, p in
                    let on = d.myAnswer == p
                    Button { cal.answer(item, p) } label: {
                        Text(label).scaledFont(16, weight: .semibold).foregroundStyle(on ? Theme.onPrimary : Theme.ink)
                            .padding(.vertical, 6).frame(maxWidth: .infinity).frame(minHeight: 44)
                            .background(on ? Theme.primary : Theme.ground, in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(on ? .clear : Theme.chipEdge))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 20).padding(.bottom, 16)
    }

    private func guests(_ d: EventDetails) -> some View {
        section("person.2") {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Self.ordered(d), id: \.email) { a in
                    let me = d.me.contains(a.email.lowercased())
                    let organizer = d.organizer?.lowercased() == a.email.lowercased()
                    HStack(spacing: 10) {
                        Text(Self.initials(me ? "You" : a.name ?? a.email)).font(.system(size: 10, weight: .semibold)).foregroundStyle(me ? Theme.onPrimary : Theme.onAccent)
                            .frame(width: 26, height: 26).background(me ? Theme.primary : Theme.tertiary, in: Circle())
                        Text(me ? "You" : a.name ?? a.email).scaledFont(16).foregroundStyle(Theme.ink).lineLimit(1)
                        Text(organizer ? "organizer" : CalendarText.answer(a.partstat)).scaledFont(13).foregroundStyle(Theme.secondary)
                    }
                }
            }
        }
    }

    /// The organizer first, then the user, then the rest as written.
    static func ordered(_ d: EventDetails) -> [ICalEvent.Attendee] {
        var list = d.attendees
        if let o = d.organizer, !list.contains(where: { $0.email.lowercased() == o.lowercased() }) {
            list.insert(ICalEvent.Attendee(email: o, name: nil, partstat: "ACCEPTED"), at: 0)
        }
        func rank(_ a: ICalEvent.Attendee) -> Int {
            if a.email.lowercased() == d.organizer?.lowercased() { return 0 }
            return d.me.contains(a.email.lowercased()) ? 1 : 2
        }
        return list.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    static func initials(_ name: String) -> String {
        let parts = name.split(separator: " ").prefix(2)
        return parts.compactMap { $0.first.map(String.init) }.joined().uppercased()
    }

    private func email(_ e: LinkedEmail) -> some View {
        Button {
            cal.open = nil
            openThread(e.threadId)
        } label: {
            section("envelope") {
                VStack(alignment: .leading, spacing: 2) {
                    Text(e.subject).scaledFont(16).foregroundStyle(Theme.ink).lineLimit(1)
                    Text([e.from, e.date.formatted(.dateTime.month(.abbreviated).day()), "open the email"].compactMap { $0 }.joined(separator: " · "))
                        .scaledFont(13).foregroundStyle(Theme.secondary)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func section<V: View>(_ icon: String, @ViewBuilder _ content: () -> V) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: icon).scaledFont(16).foregroundStyle(Theme.ink).frame(width: 22).padding(.top, 2)
                content().frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Quick add

/// PhoneQuickAdd: the typed line with the words read tinted, a preview card, whether the user is free then, fix-up chips,
/// and Add event above the keyboard.
struct PhoneQuickAdd: View {
    @Bindable var cal: PhoneCalendar
    @FocusState private var typing: Bool

    var body: some View {
        let q = cal.quickAdd ?? QuickAddState()
        let target = cal.model.quickAddCalendar(for: q)
        let pending = q.hasCalendarRequest && target == nil
        let canAdd = !pending && q.event != nil
        let choices = q.calendarChoices(in: cal.model.calendars)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("New event").scaledFont(13).foregroundStyle(Theme.secondary)
                Spacer()
                Button("Cancel") { cal.quickAdd = nil }.scaledFont(16).foregroundStyle(Theme.accent).frame(minHeight: 44)
            }
            .padding(.top, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ZStack(alignment: .topLeading) {
                        if let r = q.result, r.text == q.text {
                            Text(CalendarText.tinted(r)).scaledFont(22).foregroundStyle(.clear).padding(.top, 0.5)
                        }
                        TextField("Lunch with Sam fri 1pm", text: Binding(get: { cal.quickAdd?.text ?? "" }, set: { cal.quickAdd?.text = $0; cal.readQuickAdd() }),
                                  axis: .vertical)
                            .scaledFont(22)
                            .focused($typing)
                            .submitLabel(.done)
                            .onSubmit { if canAdd { cal.addQuickAdd() } }
                    }
                    if let r = q.result {
                        if !choices.isEmpty { calendarChooser(choices) }
                        card(q.previewed ?? r, target: target)
                        if let g = q.asking { chooser(g) }
                        chips(r)
                    }
                }
            }
            .scrollDismissesKeyboard(.never)
            HStack {
                Button("More details") { cal.quickAddDetails() }.scaledFont(16).foregroundStyle(pending ? Theme.tertiary : Theme.accent)
                    .disabled(pending)
                Spacer()
                Button { cal.addQuickAdd() } label: {
                    Text("Add event").scaledFont(16, weight: .semibold).foregroundStyle(canAdd ? Theme.onPrimary : Theme.tertiary)
                        .padding(.horizontal, 26).padding(.vertical, 8).frame(minHeight: 46)
                        .background(canAdd ? Theme.primary : Theme.fill, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!canAdd)
            }
            .padding(.bottom, 10)
        }
        .padding(.horizontal, 20)
        .background(Theme.ground)
        // Focused at once and again once the sheet has settled: focus set mid-presentation can be dropped.
        .onAppear { typing = true }
        .task {
            try? await Task.sleep(for: .milliseconds(450))
            typing = true
        }
    }

    private func card(_ r: QuickAdd.Result, target: CalendarInfo?) -> some View {
        let model = cal.model
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(r.title.isEmpty ? "New event" : r.title).scaledFont(17, weight: .semibold).foregroundStyle(Theme.ink)
                if let p = r.problem {
                    Text(CalendarText.problem(p)).scaledFont(14).foregroundStyle(Theme.danger)
                } else if let s = r.start, let e = r.end {
                    Text(CalendarText.whenLine(s, e, allDay: r.isAllDay, zone: r.timeZone)).scaledFont(14).foregroundStyle(Theme.secondary)
                } else {
                    Text("Add a day or time").scaledFont(14).foregroundStyle(Theme.secondary)
                }
            }
            .padding(14)
            if let p = r.place { cardRow("mappin.and.ellipse") { Text(p) } }
            if !r.guests.isEmpty {
                cardRow("person") {
                    Text(r.guests.map { $0.chosen?.name ?? $0.chosen?.email ?? $0.typed }.joined(separator: ", "))
                    Text(model.context.isSample || cal.quietQuickAdd ? "added without an invitation" : r.guests.count == 1 ? "gets an invitation" : "get invitations")
                        .scaledFont(13).foregroundStyle(Theme.secondary)
                }
            }
            cardRow(nil) {
                QuickAddCalendarMenu(calendars: model.calendars, selected: target) { cal.quickAdd?.chooseCalendar($0) }
                if let a = r.alert { Text("· alert \(Int(a / 60)) min before").scaledFont(13).foregroundStyle(Theme.secondary) }
                if r.recurrence != nil { Text("· repeats").scaledFont(13).foregroundStyle(Theme.secondary) }
            }
            if r.problem == nil, let s = r.start, let e = r.end, !r.isAllDay {
                let busy = cal.model.busy(s, e)
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: busy.isEmpty ? "checkmark" : "exclamationmark.circle").scaledFont(13, weight: .semibold)
                    Text(busy.isEmpty ? "Free then" : "Overlaps \(busy[0])").lineLimit(1)
                }
                .scaledFont(14)
                .foregroundStyle(busy.isEmpty ? Theme.good : Theme.danger)
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
        }
        .background(Theme.ground, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.hairline))
    }

    private func cardRow<V: View>(_ icon: String?, @ViewBuilder _ content: () -> V) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                if let icon { Image(systemName: icon).scaledFont(15).frame(width: 20) }
                HStack(spacing: 4) { content() }.scaledFont(15).foregroundStyle(Theme.ink).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
        }
    }

    private func calendarChooser(_ choices: [CalendarInfo]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Which calendar?").scaledFont(13, weight: .semibold).foregroundStyle(Theme.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 12, alignment: .leading)], spacing: 0) {
                ForEach(choices) { calendar in
                    Button { cal.quickAdd?.chooseCalendar(calendar) } label: {
                        HStack(spacing: 8) {
                            Circle().fill(CalendarText.color(calendar.color)).frame(width: 9, height: 9)
                            Text(calendar.name).scaledFont(15).foregroundStyle(Theme.ink)
                            Spacer()
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// "Which Priya?": each match, and keeping the name in the title.
    private func chooser(_ g: QuickAdd.Guest) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Which \(g.typed)?").scaledFont(13, weight: .semibold).foregroundStyle(Theme.secondary).padding(.bottom, 6)
            ForEach(g.candidates, id: \.email) { c in
                Button { cal.choose(c) } label: {
                    HStack(spacing: 8) {
                        Text(c.name ?? c.email).foregroundStyle(Theme.ink)
                        if c.name != nil { Text(c.email).foregroundStyle(Theme.secondary) }
                        Spacer()
                    }
                    .scaledFont(15).padding(.vertical, 8).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Button { cal.choose(nil) } label: {
                Text("Keep “\(g.typed)” in the title, invite no one").scaledFont(15).foregroundStyle(Theme.secondary).padding(.vertical, 8)
            }
            .buttonStyle(.plain)
        }
    }

    /// Fix-ups the line can't easily say: a repeat, and guests added without an invitation.
    private func chips(_ r: QuickAdd.Result) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if r.recurrence == nil {
                    Menu {
                        ForEach(["every day", "every weekday", "every week", "every month"], id: \.self) { w in
                            Button(w.prefix(1).uppercased() + w.dropFirst()) { append(w) }
                        }
                    } label: { chip("Repeat") }
                }
                if !cal.model.context.isSample, !r.guests.isEmpty {
                    Button { cal.quietQuickAdd.toggle() } label: { chip(cal.quietQuickAdd ? "Send invitation" : "No invitation") }
                        .buttonStyle(.plain)
                }
                if !r.isAllDay, r.start != nil {
                    Button { append("all day") } label: { chip("All day") }.buttonStyle(.plain)
                }
            }
        }
    }

    private func append(_ words: String) {
        guard let text = cal.quickAdd?.text else { return }
        cal.quickAdd?.text = text.trimmingCharacters(in: .whitespaces) + " " + words
        cal.readQuickAdd()
    }

    private func chip(_ title: String) -> some View {
        Text(title).scaledFont(15).foregroundStyle(Theme.ink)
            .padding(.horizontal, 14).padding(.vertical, 6).frame(minHeight: 38)
            .overlay(Capsule().strokeBorder(Theme.chipEdge))
    }
}

// MARK: - Editor

/// PhoneEdit: the Mac editor's fields in a sheet, When in words. Save in the header, Duplicate and Delete at the bottom.
struct PhoneEventEditor: View {
    @Bindable var cal: PhoneCalendar
    @State private var confirmDelete = false
    @State private var discarding = false

    var body: some View {
        if let e = cal.editor {
            NavigationStack {
                Form {
                    Section {
                        TextField("Title", text: bind(e, \.fields.summary)).scaledFont(20, weight: .semibold)
                            .disabled(e.guestOnly)
                    }
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(CalendarText.whenLine(e.fields.start, e.fields.end, allDay: e.fields.allDay, zone: e.shownZone))
                                Spacer()
                                if !e.fields.allDay {
                                    let busy = cal.model.busy(e.fields.start, e.fields.end).filter { $0 != e.original.summary }
                                    Text(busy.isEmpty ? "Free" : "Overlaps \(busy[0])").scaledFont(13, weight: .semibold)
                                        .foregroundStyle(busy.isEmpty ? Theme.good : Theme.danger).lineLimit(1)
                                }
                            }
                            .scaledFont(15)
                            TextField("thu 3pm 45m", text: bind(e, \.when)).textInputAutocapitalization(.never).autocorrectionDisabled()
                                .onSubmit { cal.readEditorWhen() }
                                .onChange(of: e.when) { if let now = cal.editor, now.when != EditorState.whenText(now.fields) { cal.readEditorWhen() } }
                            if e.whenProblem {
                                Label("Couldn’t read “\(e.when)”", systemImage: "exclamationmark.triangle.fill")
                                    .scaledFont(13).foregroundStyle(Theme.danger)
                            }
                        }
                        DatePicker("Starts", selection: Binding(get: { (cal.editor ?? e).fields.start }, set: { setTimes(start: $0) }),
                                   displayedComponents: e.fields.allDay ? [.date] : [.date, .hourAndMinute])
                        DatePicker("Ends", selection: Binding(get: { (cal.editor ?? e).fields.allDay ? (cal.editor ?? e).fields.end.addingTimeInterval(-1) : (cal.editor ?? e).fields.end },
                                                              set: { setTimes(end: $0) }),
                                   in: e.fields.start...,
                                   displayedComponents: e.fields.allDay ? [.date] : [.date, .hourAndMinute])
                        Toggle("All day", isOn: Binding(get: { (cal.editor ?? e).fields.allDay }, set: { cal.editor?.setAllDay($0) }))
                        Picker("Repeat", selection: bind(e, \.fields.recurrence)) {
                            ForEach(CalendarText.repeats, id: \.0) { Text($0.0).tag($0.1) }
                        }
                    }
                    .disabled(e.guestOnly)
                    Section("Guests") {
                        ForEach(e.fields.guests, id: \.email) { g in Text(g.name ?? g.email) }
                            .onDelete { cal.editor?.fields.guests.remove(atOffsets: $0) }
                        TextField("Add", text: bind(e, \.guestText)).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .onSubmit {
                                guard var ed = cal.editor else { return }
                                ed.addGuests(cal.model)
                                cal.editor = ed
                            }
                            .onChange(of: e.guestText) { if !(cal.editor?.unmatchedGuests.isEmpty ?? true) { cal.editor?.unmatchedGuests = [] } }
                        if !e.unmatchedGuests.isEmpty {
                            Text(CalendarText.unmatched(e.unmatchedGuests)).scaledFont(13).foregroundStyle(Theme.danger)
                        }
                        if !cal.model.context.isSample, !e.fields.guests.isEmpty { Toggle("Send invitation", isOn: bind(e, \.notify)) }
                    }
                    .disabled(e.guestOnly)
                    Section {
                        // Someone else's meeting: only the alert is the user's own.
                        Group {
                            TextField("Where", text: optional(\.location))
                            TextField("Video link", text: optional(\.url)).textInputAutocapitalization(.never).keyboardType(.URL)
                            Picker("Calendar", selection: bind(e, \.calendar)) {
                                if e.calendar == nil { Text("Choose a calendar").tag(nil as String?) }
                                ForEach(cal.model.calendars.filter { !$0.readOnly }) { c in Text(c.name).tag(Optional(c.href)) }
                            }
                        }
                        .disabled(e.guestOnly)
                        Picker("Alert", selection: bind(e, \.alertMinutes)) {
                            ForEach(CalendarText.alertChoices(including: e.alertMinutes), id: \.0) { Text($0.0).tag($0.1) }
                        }
                    }
                    Section("Notes") {
                        TextField("Notes", text: optional(\.notes), axis: .vertical).lineLimit(3...12)
                    }
                    .disabled(e.guestOnly)
                    if e.item != nil {
                        Section {
                            HStack(spacing: 12) {
                                Button("Duplicate") { cal.editor?.duplicate() }.frame(maxWidth: .infinity)
                                Divider()
                                Button("Delete", role: .destructive) { confirmDelete = true }.frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                .navigationTitle(e.item == nil ? "New event" : "")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { if e.dirty { discarding = true } else { cal.editor = nil } }
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("Save") { cal.saveEditor() }.fontWeight(.semibold).disabled(!e.canSave) }
                }
                .confirmationDialog("Discard changes?", isPresented: $discarding, titleVisibility: .visible) {
                    Button("Discard", role: .destructive) { cal.editor = nil }
                }
                .confirmationDialog("Delete this event?", isPresented: $confirmDelete, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) {
                        guard let item = e.item, let d = cal.detailsCache else { return }
                        cal.deleteFromEditor(item, d)
                    }
                }
            }
            .interactiveDismissDisabled(e.dirty)
        }
    }

    /// A start picked keeps the length; an end picked before the start is refused by the picker's range.
    private func setTimes(start: Date? = nil, end: Date? = nil) {
        guard var ed = cal.editor else { return }
        let length = ed.fields.end.timeIntervalSince(ed.fields.start)
        let day = Calendar.current
        var s = ed.fields.start, e = ed.fields.end
        if let start {
            s = ed.fields.allDay ? day.startOfDay(for: start) : start
            // All day keeps its days by the calendar, so a DST change inside it moves nothing.
            if ed.fields.allDay, let days = day.dateComponents([.day], from: ed.fields.start, to: ed.fields.end).day {
                e = day.date(byAdding: .day, value: days, to: s)!
            } else {
                e = s.addingTimeInterval(length)
            }
        }
        if let end {
            e = ed.fields.allDay ? day.date(byAdding: .day, value: 1, to: day.startOfDay(for: end))! : end
        }
        ed.setTimes(start: s, end: e)
        cal.editor = ed
    }

    /// Falls back to the editor as drawn: the sheet still reads its fields while it closes after Save.
    private func bind<T>(_ e: EditorState, _ k: WritableKeyPath<EditorState, T>) -> Binding<T> {
        Binding(get: { (cal.editor ?? e)[keyPath: k] }, set: { cal.editor?[keyPath: k] = $0 })
    }

    private func optional(_ k: WritableKeyPath<EventFields, String?>) -> Binding<String> {
        Binding(get: { cal.editor?.fields[keyPath: k] ?? "" }, set: { cal.editor?.fields[keyPath: k] = $0.isEmpty ? nil : $0 })
    }
}

/// Offer the same draft as tapping the proposed time in its message.
struct FoundTimeStrip: View {
    let model: AccountModel
    let add: (EmailSource, String) -> Void
    @State private var found: (source: EmailSource, title: String)?

    var body: some View {
        // Not a Group: a Group's modifiers go to its children, so with nothing found yet the task would never run.
        VStack(spacing: 0) {
            if let found, let first = found.source.found.first, let note = found.source.notes.first {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("From this email · " + Self.note(note))
                            .scaledFont(12).foregroundStyle(Theme.stripSecondary)
                        Text(Self.when(first)).scaledFont(15, weight: .semibold).foregroundStyle(Theme.onStrip)
                    }
                    Spacer(minLength: 8)
                    Button { add(found.source, found.title) } label: {
                        Text("Add event").scaledFont(14, weight: .semibold).foregroundStyle(Theme.onStripButton)
                            .padding(.horizontal, 14).padding(.vertical, 6).frame(minHeight: 34)
                            .background(Capsule().fill(Theme.onStrip))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 14).fill(Theme.strip))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.stripEdge, lineWidth: 1))
                .padding(.horizontal, 16)
                .accessibilityElement(children: .combine)
            }
        }
        .task(id: Self.key(model)) { read() }
    }

    /// Read again when the thread or a body changes.
    static func key(_ model: AccountModel) -> String {
        "\(model.messages.last?.id ?? "")-\(model.messages.count { model.bodies[$0.id] != nil })"
    }

    private func read() {
        found = model.firstAppointment()
    }

    /// "you are free", "overlaps Standup", "free 11 AM – 2 PM".
    static func note(_ n: (text: String, free: Bool)) -> String { n.text == "free" ? "you are free" : n.text }

    /// "Thu, Dec 10 · 3:00 PM", or "Fri, Dec 11 · morning".
    static func when(_ f: EmailTimes.Found) -> String {
        let day = f.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        return day + " · " + (f.part ?? f.start.formatted(date: .omitted, time: .shortened))
    }
}
#endif
