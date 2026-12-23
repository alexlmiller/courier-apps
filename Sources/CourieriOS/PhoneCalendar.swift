#if os(iOS)
import MailCore
import MailUI
import SwiftUI

// The iPhone calendar (spec "iPhone": Day timeline, Schedule, Month, Quick add, Event details, Editor).
// The day shown, the layout, the calendars hidden (synced with AccountModel.hiddenCalendars),
// and every change's flow through "Change which events?" and "Tell the guests?".

@MainActor @Observable
final class PhoneCalendar {
    enum Layout: String { case timeline, schedule, month }
    static let layoutKey = "phone.calendar.layout", hiddenKey = "calendar.hidden", wideDaysKey = "phone.calendar.wideDays"
    private static let copiesKey = "phone.calendar.hiddenCopies", locationsKey = "phone.calendar.hideLocations"
    static let hoursKey = "phone.calendar.visibleHours"

    let model: AccountModel
    @ObservationIgnored let defaults: UserDefaults
    var calendar: Calendar { .current }

    /// The start of the day shown.
    private(set) var day: Date
    var layout: Layout {
        didSet {
            defaults.set(layout.rawValue, forKey: Self.layoutKey)
            if layout == .month || oldValue == .month { load() }
        }
    }
    /// The layout to return to when leaving Month view.
    var lastDayLayout: Layout = .timeline
    /// Calendar hrefs not shown; kept in sync with `model.hiddenCalendars`.
    var hidden: Set<String> {
        didSet {
            defaults.set(Array(hidden).sorted(), forKey: Self.hiddenKey)
            if model.hiddenCalendars != hidden { model.hiddenCalendars = hidden }
        }
    }
    var showCopies: Bool { didSet { defaults.set(showCopies, forKey: Self.copiesKey) } }
    var showLocations: Bool { didSet { defaults.set(!showLocations, forKey: Self.locationsKey) } }
    /// Days side by side on a wide screen (the Duo open sideways): 3, 5 or 7.
    var wideDays: Int { didSet { defaults.set(wideDays, forKey: Self.wideDaysKey) } }
    /// Columns the screen shows now: 1, or the wide or sideways count. Set by the screen from its size.
    var columns = 1 { didSet { if span != oldSpan { load() } } }
    /// A day's header was tapped on a wide screen: that day alone until the days come back.
    var single = false
    @ObservationIgnored private var oldSpan: CalendarSpan?

    var pages: [CalendarSpan] { trail ?? [span.shifted(-1, calendar), span, span.shifted(1, calendar)] }
    private var trail: [CalendarSpan]?
    @ObservationIgnored let motion = PageMotion()
    /// 1 after a move to a later day, -1 to an earlier one: the side a new title comes in from.
    private(set) var heading = 1
    /// Bumped by a jump, so the hours come to that day's first event or now.
    private(set) var jumps = 0
    @ObservationIgnored private var slide = 0
    @ObservationIgnored private var pendingStep: Int?

    var quickAdd: QuickAddState?
    var quietQuickAdd = false
    var editor: EditorState?
    var ask: CalendarAsk?
    /// The event pushed for details.
    var open: CalendarItem?
    @ObservationIgnored var detailsCache: EventDetails?
    @ObservationIgnored private var pending: PendingChange?
    @ObservationIgnored private var scope: EventScope = .all

    init(model: AccountModel, defaults: UserDefaults = .standard, now: Date = Date()) {
        self.model = model
        self.defaults = defaults
        day = Calendar.current.startOfDay(for: now)
        let savedLayout = defaults.string(forKey: Self.layoutKey).flatMap(Layout.init) ?? .timeline
        layout = savedLayout
        lastDayLayout = savedLayout == .month ? .timeline : savedLayout
        model.syncHiddenCalendarsFromDefaults()
        hidden = model.hiddenCalendars
        showCopies = defaults.bool(forKey: Self.copiesKey)
        showLocations = !defaults.bool(forKey: Self.locationsKey)
        let w = defaults.integer(forKey: Self.wideDaysKey)
        wideDays = [3, 5, 7].contains(w) ? w : 5
    }

    func syncHidden() {
        model.syncHiddenCalendarsFromDefaults()
        if hidden != model.hiddenCalendars { hidden = model.hiddenCalendars }
    }

    var span: CalendarSpan { CalendarSpan.showing(day, days: columns, calendar: calendar) }
    var week: CalendarSpan { CalendarSpan.showing(day, days: 7, calendar: calendar) }
    var secondZone: TimeZone? { model.calendarSettings.second() }

    // MARK: What is shown

    func load() {
        syncHidden()
        let w = week, s = span
        oldSpan = s
        if layout == .month {
            let monthDays = MiniMonth.days(day, calendar)
            let start = monthDays.first ?? w.start
            let last = monthDays.last ?? w.end(calendar)
            let end = calendar.date(byAdding: .day, value: 1, to: last) ?? last.addingTimeInterval(86_400)
            model.showCalendar(DateInterval(start: min(start, w.start), end: max(end, w.end(calendar))))
            return
        }
        var p = pages
        if let first = p.first, let last = p.last, last.end(calendar).timeIntervalSince(first.start) > 45 * 86_400 {
            p = [s.shifted(-1, calendar), s.shifted(1, calendar)]
        }
        let start = min(w.start, p.map(\.start).min() ?? s.start, s.start)
        let end = max(w.end(calendar), p.map { $0.end(calendar) }.max() ?? s.end(calendar), s.end(calendar))
        model.showCalendar(DateInterval(start: start, end: end))
    }

    var items: [GridEvent] {
        let visible = showLocations ? model.calendarItems : model.calendarItems.filter { !$0.workingLocation }
        return CalendarGrid.merge(visible, calendars: model.calendars, hidden: model.hiddenCalendars, showHiddenCopies: showCopies)
    }

    /// Overlapping timed events for `start..<end`, excluding the event currently being edited by ID/UID.
    func conflicts(start: Date, end: Date, excluding editing: CalendarItem?) -> [String] {
        let raw = (try? model.context.mail.read { try $0.occurrences(from: start, to: end) }) ?? []
        let merged = CalendarGrid.merge(raw, calendars: model.calendars, hidden: model.hiddenCalendars, showHiddenCopies: showCopies).map(\.item)
        return merged.filter { candidate in
            guard !candidate.allDay, !candidate.declined, !candidate.cancelled,
                  candidate.start < end, candidate.end > start else { return false }
            if let editing {
                if candidate.id == editing.id { return false }
                if candidate.start == editing.start {
                    if !editing.uid.isEmpty && (candidate.uid == editing.uid || candidate.copyOf == editing.uid) { return false }
                    if let copy = editing.copyOf, candidate.uid == copy || candidate.copyOf == copy { return false }
                }
            }
            return true
        }.map(\.summary)
    }

    func showOnly(_ href: String?) {
        let current = Set(model.calendars.map(\.href))
        let hiding = href.map { current.subtracting([$0]) } ?? []
        hidden = hidden.subtracting(current).union(hiding)
    }

    func items(on d: Date) -> [GridEvent] {
        let end = calendar.date(byAdding: .day, value: 1, to: d)!
        return items.filter { $0.item.start < end && $0.item.end > d && !($0.item.allDay && $0.item.end <= d) }
    }

    func go(_ d: Date) {
        let start = calendar.startOfDay(for: d)
        guard start != day else { return }
        let before = week, shown = span
        let monthChanged = !calendar.isDate(start, equalTo: day, toGranularity: .month)
        heading = start > day ? 1 : -1
        day = start
        if week != before || span != shown || (layout == .month && monthChanged) { load() }
    }

    func stepMonth(_ delta: Int) {
        guard let next = calendar.date(byAdding: .month, value: delta, to: day) else { return }
        go(next)
    }

    func step(_ n: Int) {
        guard columns > 1 else { return go(calendar.date(byAdding: .day, value: n, to: day) ?? day) }
        go(span.shifted(n, calendar).start)
    }

    func setLayout(_ next: Layout) {
        if next != .month { lastDayLayout = next }
        withAnimation(.snappy(duration: 0.25)) {
            layout = next
        }
    }

    // MARK: Sliding between pages

    func markSpot(in week: CalendarSpan) -> CGFloat {
        func index(_ d: Date) -> CGFloat { CGFloat(calendar.dateComponents([.day], from: week.start, to: d).day ?? 0) }
        let p = pages
        guard columns == 1, let first = p.first, let last = p.last,
              calendar.dateComponents([.day], from: first.start, to: last.start).day == p.count - 1 else { return index(day) }
        return min(max(index(first.start) + motion.position, -1), 7)
    }

    func hold() {
        slide += 1
        landStep()
        landJump()
        motion.sliding = true
    }

    func settle(_ n: Int, page: CGFloat) {
        slide += 1
        let mine = slide
        pendingStep = n
        withAnimation(.snappy(duration: 0.3), completionCriteria: .logicallyComplete) {
            motion.drag = -CGFloat(n) * page
        } completion: { [weak self] in
            guard let self, self.slide == mine else { return }
            self.landStep()
        }
    }

    private func landStep() {
        guard let n = pendingStep else { return }
        pendingStep = nil
        withTransaction(Transaction(animation: nil)) {
            if n != 0 { step(n) }
            motion.drag = 0
            motion.at = 1
            motion.sliding = false
        }
    }

    func jump(to d: Date) {
        if layout == .month {
            go(d)
            return
        }
        hold()
        let from = span, target = CalendarSpan.showing(d, days: columns, calendar: calendar)
        guard target.start != from.start else {
            go(d)
            motion.sliding = false
            return
        }
        let run = from.passing(to: target, calendar)
        let forward = target.start > from.start
        withTransaction(Transaction(animation: nil)) {
            trail = run
            motion.at = forward ? 0 : CGFloat(run.count - 1)
            go(d)
            jumps += 1
        }
        let mine = slide, passes = run.count - 1
        DispatchQueue.main.async { [weak self] in
            guard let self, self.slide == mine else { return }
            withAnimation(.smooth(duration: min(0.3 + 0.04 * Double(passes), 0.65)), completionCriteria: .logicallyComplete) {
                self.motion.at = forward ? CGFloat(passes) : 0
            } completion: { [weak self] in
                guard let self, self.slide == mine else { return }
                self.landJump()
            }
        }
    }

    private func landJump() {
        guard trail != nil else { return }
        withTransaction(Transaction(animation: nil)) {
            trail = nil
            motion.at = 1
            motion.sliding = false
        }
        load()
    }

    func tapped(_ item: CalendarItem) {
        guard !motion.sliding, !motion.pinching else { return }
        open = item
    }

    func readOnly(_ item: CalendarItem) -> Bool { model.calendars.first { $0.href == item.calendarHref }?.readOnly ?? true }

    // MARK: Quick add

    func openQuickAdd(_ text: String = "") {
        quietQuickAdd = false
        quickAdd = QuickAddState(text: text)
        if !text.isEmpty { readQuickAdd() }
    }

    func openQuickAdd(from source: EmailSource, title: String, picked: Int = 0) {
        quietQuickAdd = false
        var q = QuickAddState(text: title)
        if source.found.indices.contains(picked) { q.text += " " + source.found[picked].phrase }
        q.source = source
        q.source?.picked = source.found.indices.contains(picked) ? picked : nil
        quickAdd = q
        readQuickAdd()
    }

    func readQuickAdd() {
        guard var q = quickAdd else { return }
        q.read(model.quickAddParser())
        quickAdd = q
    }

    func choose(_ c: QuickAdd.Contact?) {
        guard var q = quickAdd, let g = q.asking, let r = q.result else { return }
        if let c {
            q.chosen[g.typed.lowercased()] = c
            quickAdd = q
            readQuickAdd()
        } else if let t = r.tokens.first(where: { $0.kind == .guest && $0.range == g.range }) {
            let kept = model.quickAddParser().restoring(t, in: r)
            q.text = kept.text
            q.result = kept
            quickAdd = q
        }
    }

    @discardableResult
    func addQuickAdd() -> Bool {
        guard let q = quickAdd, let f = q.event else { return false }
        guard let target = model.quickAddCalendar(for: q) else {
            if !q.hasCalendarRequest { quickAddDetails() }
            return false
        }
        let notify = !quietQuickAdd
        quickAdd = nil
        Task { _ = await model.addEvent(f, calendar: target.href, notify: notify) }
        go(f.start)
        return true
    }

    func quickAddDetails() {
        guard let q = quickAdd else { return }
        let f = q.event ?? EventFields(summary: q.result?.title ?? q.text, start: nextHalfHour(),
                                       end: nextHalfHour().addingTimeInterval(TimeInterval(model.calendarSettings.defaultLength * 60)),
                                       alerts: model.calendarSettings.defaultAlertIntervals)
        let target = model.quickAddCalendar(for: q)?.href
        guard !q.hasCalendarRequest || target != nil else { return }
        quickAdd = nil
        var e = EditorState(item: nil, fields: f, calendar: target, defaultAlertMinutes: model.calendarSettings.defaultAlertMinutes)
        e.notify = !quietQuickAdd
        editor = e
    }

    func startEvent(at time: Date) { openQuickAdd(EmailTimes.phrase(time) + " ") }

    private func nextHalfHour(_ now: Date = Date()) -> Date {
        let t = (now.timeIntervalSinceReferenceDate / 1800).rounded(.up) * 1800
        let d = Date(timeIntervalSinceReferenceDate: t)
        return calendar.isDate(d, inSameDayAs: day) ? d : day.addingTimeInterval(9 * 3600)
    }

    // MARK: Editor

    func edit(_ item: CalendarItem, _ d: EventDetails) {
        guard !d.readOnly else { return }
        detailsCache = d
        var e = EditorState(item: item, fields: d.fields, calendar: item.calendarHref,
                            defaultAlertMinutes: model.calendarSettings.defaultAlertMinutes)
        e.guestOnly = !d.mine
        editor = e
    }

    func readEditorWhen() {
        guard var e = editor, !e.guestOnly else { return }
        e.readWhen(model.whenParser(e))
        editor = e
    }

    func saveEditor() {
        guard var e = editor else { return }
        if !e.guestText.trimmingCharacters(in: .whitespaces).isEmpty { e.addGuests(model) }
        e.readWhenForSave(model.whenParser(e))
        guard e.canSave else { editor = e; return }
        let form = e
        e.fields = e.saved
        editor = nil
        guard let item = e.item, let d = detailsCache else {
            let f = e.fields, cal = e.calendar, notify = e.notify
            Task { if await model.addEvent(f, calendar: cal, notify: notify) == nil { editor = form } }
            go(f.start)
            return
        }
        guard e.dirty else { return }
        savingForm = form
        afterEditor = .save(item, e.fields, details: d, moveTo: e.calendar != e.originalCalendar ? e.calendar : nil)
    }

    private var savingForm: EditorState?

    private func reopenForm() {
        guard let form = savingForm else { return }
        savingForm = nil
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            if editor == nil { editor = form }
        }
    }

    private var afterEditor: PendingChange?

    func editorClosed() {
        guard let c = afterEditor else { return }
        afterEditor = nil
        if case .delete(let item, let d) = c { return delete(item, d) }
        begin(c)
    }

    func deleteFromEditor(_ item: CalendarItem, _ d: EventDetails) {
        editor = nil
        afterEditor = .delete(item, details: d)
    }

    func duplicate(_ item: CalendarItem, _ d: EventDetails) {
        var f = d.fields
        f.guests = f.guests.filter { !d.me.contains($0.email.lowercased()) }
        var e = EditorState(item: nil, fields: f, calendar: readOnly(item) ? model.defaultCalendar : item.calendarHref)
        e.duplicate()
        editor = e
    }

    // MARK: Changes and their questions

    func delete(_ item: CalendarItem, _ d: EventDetails) {
        guard !readOnly(item) else { return }
        begin(.delete(item, details: d))
    }

    func answer(_ item: CalendarItem, _ partstat: String) { begin(.respond(item, partstat)) }

    private func begin(_ c: PendingChange) {
        pending = c
        scope = .all
        switch c {
        case .save(let item, _, let d, _), .delete(let item, let d):
            if d.recurring, !item.recurrenceId.isEmpty, c.asksScope { ask = .scope(d, verb: c.isDelete ? "Delete" : "Change"); return }
            askNotifyOrRun()
        case .respond(let item, _):
            Task {
                if let d = await model.eventDetails(item), d.recurring, !item.recurrenceId.isEmpty { ask = .scope(d, verb: "Answer") } else { run(notify: true) }
            }
        }
    }

    private func askNotifyOrRun() {
        guard let c = pending else { return }
        guard !model.context.isSample else { return run(notify: false) }
        guard let a = CalendarAsk.notify(c) else { return run(notify: true) }
        ask = a
    }

    func answerAsk(_ i: Int) {
        guard let a = ask else { return }
        ask = nil
        switch a.kind {
        case .scope:
            scope = CalendarAsk.scope(at: i)
            if case .respond = pending { return run(notify: true) }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                askNotifyOrRun()
            }
        case .notify: run(notify: i == 0)
        }
    }

    func cancelAsk() {
        ask = nil
        pending = nil
        reopenForm()
    }

    private func run(notify: Bool) {
        guard let c = pending else { return }
        pending = nil
        let scope = scope
        if c.isDelete { open = nil }
        Task {
            if await model.run(c, scope: scope, notify: notify) { savingForm = nil } else { reopenForm() }
        }
    }
}

// MARK: - The screen

struct PhoneCalendarScreen: View {
    @Bindable var cal: PhoneCalendar
    private var model: AccountModel { cal.model }
    var embeddedWide = false
    let close: () -> Void
    let openThread: (String) -> Void
    @State private var pickingCalendars = false
    @Environment(\.hasRail) private var hasRail

    struct Shape: Equatable {
        var columns: Int
        var beside: Bool
        var wide: Bool
        var detailsShare: CGFloat
        var days = 0
    }

    static func shape(_ size: CGSize, wideDays: Int, single: Bool, open: Bool) -> Shape {
        let sideways = size.width > size.height && size.width >= 700
        let tall = size.height >= 500
        let beside = size.width >= 600 && tall
        guard sideways else { return Shape(columns: 1, beside: beside, wide: false, detailsShare: 0.58) }
        if !tall { return Shape(columns: single ? 1 : 3, beside: false, wide: false, detailsShare: 0, days: 3) }
        return Shape(columns: single ? 1 : open ? min(3, wideDays) : wideDays, beside: true, wide: true, detailsShare: 0.4, days: wideDays)
    }

    var body: some View {
        GeometryReader { geo in
            let shape = Self.shape(geo.size, wideDays: cal.wideDays, single: cal.single, open: cal.open != nil)
            HStack(spacing: 0) {
                days(shape)
                if shape.beside, let item = cal.open {
                    let width = geo.size.width * shape.detailsShare
                    HStack(spacing: 0) {
                        Divider()
                        PhoneEventDetails(cal: cal, item: item, openThread: openThread, panel: true)
                    }
                    .frame(width: width)
                    .modifier(EventPanelSwipe(width: width) { cal.open = nil })
                    .transition(.move(edge: .trailing))
                }
            }
            .animation(.snappy(duration: 0.25), value: cal.open?.id)
            .onAppear { cal.columns = shape.columns; beside = shape.beside }
            .onChange(of: shape) { _, s in
                cal.columns = s.columns
                beside = s.beside
            }
        }
        .background(Theme.ground)
        .calendarFileDropTarget()
        .stillUnderKeyboard()
        .toolbar(.hidden, for: .navigationBar)
        .userActivity(CourierActivityType.viewCalendar) { activity in
            CourierHandoff.configureCalendar(activity, accountId: model.id, day: cal.day)
        }
        .onAppear {
            cal.syncHidden()
            if let focus = model.agendaFocus {
                cal.go(focus)
                model.agendaFocus = nil
            }
            cal.load()
        }
        .onChange(of: model.agendaFocus) { _, focus in
            if let focus {
                cal.jump(to: focus)
                model.agendaFocus = nil
            }
        }
        .onChange(of: model.calendarItems) { _, items in
            if !AppState.isSample(model.id), !items.isEmpty {
                SpotlightIndexer.indexEvents(items, accountId: model.id)
            }
        }
        .navigationDestination(item: Binding(get: { beside ? nil : cal.open }, set: { if !beside { cal.open = $0 } })) { item in
            PhoneEventDetails(cal: cal, item: item) { id in openThread(id) }
        }
        .modifier(CalendarAskDialog(cal: cal, onDetails: false))
        .onChange(of: cal.hidden) { closeHiddenEvent() }
        .onChange(of: cal.showCopies) { closeHiddenEvent() }
        .onChange(of: cal.showLocations) { closeHiddenEvent() }
    }

    private func closeHiddenEvent() {
        if let item = cal.open, !cal.items.contains(where: { $0.id == item.id }) { cal.open = nil }
    }

    @State private var beside = false
    @State private var sideways: CGFloat?
    @State private var upDown = false
    @GestureState private var dragging = false

    private var pageDrag: some Gesture {
        DragGesture(minimumDistance: 16)
            .updating($dragging) { _, on, _ in on = true }
            .onChanged { v in
                guard !cal.motion.pinching else { return }
                if sideways == nil, !upDown {
                    if abs(v.translation.width) > abs(v.translation.height) * 1.2 {
                        cal.hold()
                        sideways = v.translation.width
                    } else {
                        upDown = true
                    }
                }
                guard let from = sideways else { return }
                cal.motion.drag = v.translation.width - from
            }
            .onEnded { v in
                upDown = false
                guard let from = sideways else { return }
                sideways = nil
                let page = max(cal.motion.width, 1)
                guard !cal.motion.pinching else { cal.settle(0, page: page); return }
                let moved = v.translation.width - from, flung = v.predictedEndTranslation.width - from
                let end = abs(flung) > abs(moved) ? flung : moved
                cal.settle(end < -page / 3 ? 1 : end > page / 3 ? -1 : 0, page: page)
            }
    }

    private func days(_ shape: Shape) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date
            VStack(spacing: 0) {
                header(now, shape: shape)
                if cal.layout == .month {
                    PhoneMonthView(cal: cal, now: now, wide: shape.wide)
                        .frame(maxHeight: .infinity)
                } else {
                    if shape.columns == 1 { WeekStrip(cal: cal, now: now) }
                    if shape.columns == 1 || shape.wide, cal.span.contains(now), let next = nextMeeting(now) {
                        NextMeetingStrip(item: next, now: now) { cal.open = next }
                            .padding(.horizontal, 16).padding(.bottom, 6)
                    }
                    Group {
                        if shape.columns > 1 || cal.layout == .timeline {
                            DayTimeline(cal: cal, now: now)
                        } else {
                            SchedulePages(cal: cal, now: now)
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .simultaneousGesture(pageDrag)
                    .onChange(of: cal.motion.pinching) { _, pinching in
                        guard pinching else { return }
                        upDown = true
                        if sideways != nil {
                            sideways = nil
                            cal.settle(0, page: max(1, cal.motion.width))
                        }
                    }
                    .onChange(of: dragging) { _, on in
                        guard !on else { return }
                        let held = sideways != nil
                        sideways = nil
                        upDown = false
                        if held { cal.settle(0, page: cal.motion.width) }
                    }
                    .sensoryFeedback(.selection, trigger: cal.span.start)
                }
            }
            .overlay(alignment: .bottom) { UndoToast(model: model) }
        }
    }

    private func nextMeeting(_ now: Date) -> CalendarItem? {
        let a = MeetingAgenda(cal.items(on: Calendar.current.startOfDay(for: now)).map(\.item), now: now,
                              calendars: model.calendars, hidden: model.hiddenCalendars)
        return a.upcomingStrip(at: now)
    }

    private func header(_ now: Date, shape: Shape) -> some View {
        let isMonth = cal.layout == .month
        let many = !isMonth && shape.columns > 1
        let today = isMonth
            ? Calendar.current.isDate(cal.day, equalTo: now, toGranularity: .month) && Calendar.current.isDate(cal.day, inSameDayAs: now)
            : (many ? cal.span.contains(now) : Calendar.current.isDate(cal.day, inSameDayAs: now))
        let narrow = !shape.wide && shape.beside && cal.open != nil
        let title: String = if isMonth {
            cal.day.formatted(.dateTime.month(.wide).year())
        } else if many {
            cal.span.title(now: now)
        } else if narrow {
            cal.day.formatted(.dateTime.weekday(.abbreviated))
        } else if today {
            "Today"
        } else if Calendar.current.isDateInTomorrow(cal.day) {
            "Tomorrow"
        } else {
            cal.day.formatted(.dateTime.weekday(.wide))
        }
        let subtitle = narrow ? cal.day.formatted(.dateTime.month(.abbreviated).day())
            : today || title == "Tomorrow" ? cal.day.formatted(.dateTime.weekday(.wide).month(.wide).day())
            : cal.day.formatted(.dateTime.month(.wide).day())
        return HStack(alignment: .center, spacing: 6) {
            Button {
                Haptics.selection()
                cal.setLayout(isMonth ? cal.lastDayLayout : .month)
            } label: {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        ZStack(alignment: .leading) {
                            Text(title).scaledFont(many || isMonth ? 24 : 28, weight: .bold, design: Theme.titleDesign)
                                .foregroundStyle(Theme.ink)
                                .lineLimit(1).minimumScaleFactor(0.6).allowsTightening(true)
                                .id(isMonth ? cal.day.formatted(.dateTime.year().month()) : "\(many ? cal.span.start.timeIntervalSince1970 : cal.day.timeIntervalSince1970)")
                                .transition(.push(from: cal.heading > 0 ? .trailing : .leading))
                        }
                        .clipped()
                        Image(systemName: "chevron.down")
                            .scaledFont(11, weight: .bold)
                            .foregroundStyle(Theme.secondary)
                            .rotationEffect(.degrees(isMonth ? 180 : 0))
                    }
                    if !many && !isMonth {
                        Text(subtitle)
                            .scaledFont(14).foregroundStyle(Theme.secondary)
                            .lineLimit(1).minimumScaleFactor(0.75).allowsTightening(true).frame(minHeight: 17, alignment: .leading)
                            .contentTransition(.numericText(countsDown: cal.heading < 0))
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .animation(.snappy(duration: 0.3), value: cal.span.start)
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .accessibilityLabel(isMonth ? "Close Month View" : "Open Month View")
            HStack(alignment: .center, spacing: 2) {
                if !today {
                    Button("Today") {
                        Haptics.selection()
                        cal.jump(to: now)
                    }
                    .scaledFont(15, weight: .medium).foregroundStyle(Theme.accent)
                    .lineLimit(1).fixedSize()
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    .padding(.trailing, 2)
                }
                if !isMonth {
                    if cal.single, shape.days > 0 {
                        Button("\(shape.days) days") { withAnimation(.snappy) { cal.single = false } }
                            .scaledFont(15, weight: .medium).foregroundStyle(Theme.ink)
                            .lineLimit(1).fixedSize()
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                            .padding(.trailing, 2)
                    } else if shape.wide {
                        Menu {
                            Picker("Days", selection: $cal.wideDays) {
                                ForEach([3, 5, 7], id: \.self) { Text("\($0) days").tag($0) }
                            }
                        } label: {
                            Text("\(cal.wideDays) days").scaledFont(15, weight: .medium).foregroundStyle(Theme.ink)
                                .lineLimit(1).fixedSize()
                                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                        .padding(.trailing, 2)
                    }
                }
                Menu {
                    Button {
                        Haptics.selection()
                        cal.setLayout(.timeline)
                    } label: {
                        Label("Timeline", systemImage: cal.layout == .timeline ? "checkmark" : "calendar.day.timeline.left")
                    }
                    if !many {
                        Button {
                            Haptics.selection()
                            cal.setLayout(.schedule)
                        } label: {
                            Label("Schedule", systemImage: cal.layout == .schedule ? "checkmark" : "list.bullet")
                        }
                    }
                    Button {
                        Haptics.selection()
                        cal.setLayout(.month)
                    } label: {
                        Label("Month", systemImage: cal.layout == .month ? "checkmark" : "calendar")
                    }
                } label: {
                    Image(systemName: cal.layout == .month ? "calendar" : cal.layout == .schedule ? "list.bullet" : "calendar.day.timeline.left")
                        .font(.system(size: 18)).foregroundStyle(Theme.ink)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Calendar View")
                calendarsMenu
                if !embeddedWide, !hasRail {
                    Button(action: close) {
                        Image(systemName: "envelope").font(.system(size: 16, weight: .medium)).foregroundStyle(Theme.ink)
                            .frame(width: 36, height: 36)
                            .background(Theme.fill, in: Circle())
                            .overlay(Circle().strokeBorder(Theme.edge, lineWidth: 0.75))
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Mail")
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.leading, embeddedWide ? 10 : 16).padding(.trailing, 10).padding(.top, 8).padding(.bottom, 6)
    }

    private var calendarsMenu: some View {
        Button { pickingCalendars = true } label: {
            HStack(spacing: -6) {
                if model.calendars.isEmpty { Image(systemName: "calendar") }
                ForEach(model.calendars.prefix(4)) { c in
                    Circle().fill(CalendarText.color(c.color)).frame(width: 16, height: 16)
                        .overlay(Circle().strokeBorder(Theme.ground, lineWidth: 1.5))
                        .opacity(cal.hidden.contains(c.href) ? 0.3 : 1)
                }
            }
            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Calendars")
        .accessibilityValue("\(model.calendars.filter { !cal.hidden.contains($0.href) }.count) of \(model.calendars.count) visible")
        .popover(isPresented: $pickingCalendars) { PhoneCalendarPicker(cal: cal) }
    }
}

// MARK: - Month view

/// Full monthly calendar grid with colored event dots per day and selected-day agenda preview.
private struct PhoneMonthView: View {
    let cal: PhoneCalendar
    let now: Date
    let wide: Bool

    var body: some View {
        let rows = MiniMonth.rows(cal.day, cal.calendar)
        let weekdays = MiniMonth.weekdays(cal.calendar)
        let monthNumber = cal.calendar.component(.month, from: cal.day)
        let dotsByDay = eventColorsByDay(for: rows.flatMap { $0 })

        Group {
            if wide {
                HStack(alignment: .top, spacing: 0) {
                    monthGrid(rows: rows, weekdays: weekdays, monthNumber: monthNumber, dotsByDay: dotsByDay)
                        .frame(maxWidth: 420)
                    Divider()
                    selectedDayPane
                }
            } else {
                VStack(spacing: 0) {
                    monthGrid(rows: rows, weekdays: weekdays, monthNumber: monthNumber, dotsByDay: dotsByDay)
                    Divider().padding(.top, 8)
                    selectedDayPane
                }
            }
        }
    }

    private func monthGrid(rows: [[Date]], weekdays: [String], monthNumber: Int, dotsByDay: [Date: [Color]]) -> some View {
        VStack(spacing: 8) {
            HStack {
                Button {
                    Haptics.selection()
                    cal.stepMonth(-1)
                } label: {
                    Image(systemName: "chevron.left").scaledFont(15, weight: .semibold).foregroundStyle(Theme.ink)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Previous Month")
                Spacer()
                Text(cal.day.formatted(.dateTime.month(.wide).year()))
                    .scaledFont(16, weight: .semibold).foregroundStyle(Theme.ink)
                Spacer()
                Button {
                    Haptics.selection()
                    cal.stepMonth(1)
                } label: {
                    Image(systemName: "chevron.right").scaledFont(15, weight: .semibold).foregroundStyle(Theme.ink)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next Month")
            }
            .padding(.horizontal, 8)

            HStack(spacing: 0) {
                ForEach(Array(weekdays.enumerated()), id: \.offset) { _, symbol in
                    Text(symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 10)

            VStack(spacing: 4) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, week in
                    HStack(spacing: 0) {
                        ForEach(week, id: \.self) { date in
                            let inMonth = cal.calendar.component(.month, from: date) == monthNumber
                            let isToday = cal.calendar.isDate(date, inSameDayAs: now)
                            let isSelected = cal.calendar.isDate(date, inSameDayAs: cal.day)
                            let dots = dotsByDay[date] ?? []
                            Button {
                                Haptics.selection()
                                if isSelected {
                                    cal.setLayout(cal.lastDayLayout)
                                } else {
                                    cal.go(date)
                                }
                            } label: {
                                VStack(spacing: 3) {
                                    Text(date.formatted(.dateTime.day()))
                                        .font(.system(size: 16, weight: isToday || isSelected ? .semibold : .regular))
                                        .foregroundStyle(
                                            isSelected ? Theme.onPrimary
                                                : isToday ? Theme.accent
                                                : inMonth ? Theme.ink : Theme.tertiary
                                        )
                                        .frame(width: 32, height: 32)
                                        .background(
                                            Circle().fill(isSelected ? Theme.primary : isToday ? Theme.accent.opacity(0.14) : .clear)
                                        )
                                    HStack(spacing: 3) {
                                        ForEach(Array(dots.prefix(3).enumerated()), id: \.offset) { _, color in
                                            Circle().fill(color).frame(width: 4.5, height: 4.5)
                                        }
                                    }
                                    .frame(height: 6)
                                }
                                .frame(maxWidth: .infinity, minHeight: 46)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(date.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                            .accessibilityValue(dots.isEmpty ? "No events" : "\(dots.count) events")
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 30)
                .onEnded { value in
                    guard abs(value.translation.width) > abs(value.translation.height) * 1.5,
                          abs(value.translation.width) > 48 else { return }
                    Haptics.selection()
                    cal.stepMonth(value.translation.width < 0 ? 1 : -1)
                }
        )
    }

    private var selectedDayPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(cal.day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()))
                    .scaledFont(15, weight: .semibold).foregroundStyle(Theme.ink)
                Spacer()
                Button("Open Day") {
                    Haptics.selection()
                    cal.setLayout(cal.lastDayLayout)
                }
                .scaledFont(14, weight: .semibold).foregroundStyle(Theme.accent)
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .padding(.horizontal, 16)
            DaySchedule(cal: cal, now: now, day: cal.day)
        }
    }

    private func eventColorsByDay(for days: [Date]) -> [Date: [Color]] {
        let all = cal.items.filter { !$0.item.workingLocation && !$0.item.cancelled && !$0.item.declined }
        var map: [Date: [Color]] = [:]
        for day in days {
            let next = cal.calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)
            let colors = all.compactMap { event -> Color? in
                let i = event.item
                guard i.start < next, i.end > day, !(i.allDay && i.end <= day) else { return nil }
                return CalendarText.color(i.color)
            }
            if !colors.isEmpty { map[day] = colors }
        }
        return map
    }
}

private struct PhoneCalendarPicker: View {
    let cal: PhoneCalendar
    @Environment(AppState.self) private var app
    @State private var options = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var width
    @ScaledMetric(relativeTo: .body) private var line: CGFloat = 32

    var body: some View {
        let calendars = cal.model.calendars
        let row = max(44, line), rows = min(max(calendars.count, 1), 6)
        let height = CGFloat(rows + (options ? 5 : 3)) * row + 16
        VStack(spacing: 0) {
            HStack {
                Text("Calendars").scaledFont(17, weight: .semibold).foregroundStyle(Theme.ink)
                Spacer()
                Button("Done") { dismiss() }.frame(minWidth: 44, minHeight: 44)
            }
            .frame(minHeight: row)
            Divider()
            ScrollView {
                VStack(spacing: 0) {
                    if calendars.isEmpty {
                        Text("No calendars").foregroundStyle(Theme.secondary).frame(height: row)
                    }
                    ForEach(calendars) { c in
                        let visible = !cal.hidden.contains(c.href)
                        HStack(spacing: 6) {
                            Button {
                                Haptics.selection()
                                if visible { cal.hidden.insert(c.href) } else { cal.hidden.remove(c.href) }
                            } label: {
                                HStack(spacing: 8) {
                                    check(visible)
                                    Circle().fill(CalendarText.color(c.color)).frame(width: 9, height: 9)
                                    Text(c.name).foregroundStyle(Theme.ink).lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, minHeight: row, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .accessibilityLabel(c.name)
                            .accessibilityValue(visible ? "Visible" : "Hidden")
                            .accessibilityAddTraits(visible ? .isSelected : [])
                            Button {
                                Haptics.selection()
                                cal.showOnly(c.href)
                            } label: {
                                Text("Only").scaledFont(14, weight: .medium)
                                    .frame(minWidth: 44, minHeight: row).contentShape(Rectangle())
                            }
                            .accessibilityLabel("Show only \(c.name)")
                        }
                        .overlay(alignment: .bottom) { if c.href != calendars.last?.href { Divider() } }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(idealHeight: CGFloat(rows) * row, maxHeight: CGFloat(rows) * row)
            Divider()
            Button {
                dismiss()
                app.incoming.choosingFile = true
            } label: {
                Label("Import Calendar File…", systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity, minHeight: row, alignment: .leading)
            }
            Divider()
            HStack {
                Button("Show all") { cal.showOnly(nil) }.frame(minHeight: 44)
                    .disabled(!calendars.contains { cal.hidden.contains($0.href) })
                Spacer()
                Button { options.toggle() } label: {
                    HStack(spacing: 4) {
                        Text("Options")
                        Image(systemName: options ? "chevron.up" : "chevron.down").font(.caption)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityValue(options ? "Expanded" : "Collapsed")
            }
            .frame(minHeight: row)
            if options {
                Divider()
                option("Show copies of hidden calendars", isOn: cal.showCopies) { cal.showCopies.toggle() }
                option("Show work locations", isOn: cal.showLocations) { cal.showLocations.toggle() }
            }
        }
        .scaledFont(15).buttonStyle(.plain).foregroundStyle(Theme.accent)
        .padding(.horizontal, 16).padding(.vertical, 6)
        .frame(width: width == .regular ? 310 : nil)
        .presentationCompactAdaptation(.sheet)
        .presentationDetents([.height(height), .large])
        .presentationDragIndicator(.visible)
    }

    private func check(_ on: Bool) -> some View {
        Image(systemName: on ? "checkmark.square.fill" : "square")
            .font(.system(size: 18)).foregroundStyle(on ? Theme.accent : Theme.secondary)
    }

    private func option(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                check(isOn)
                Text(title).scaledFont(14).foregroundStyle(Theme.ink)
            }
            .frame(maxWidth: .infinity, minHeight: max(44, line), alignment: .leading).contentShape(Rectangle())
        }
        .accessibilityLabel(title).accessibilityValue(isOn ? "On" : "Off")
    }
}

// MARK: - Week strip and next meeting

private struct WorkPlaceIcon: View {
    let place: String
    var body: some View {
        Image(systemName: place.lowercased() == "home" ? "house" : "mappin")
            .font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary)
            .accessibilityLabel("Working at \(place)")
    }
}

struct WeekStrip: View {
    let cal: PhoneCalendar
    let now: Date

    var body: some View {
        let week = cal.week
        ZStack {
            row(week).id(week.start).transition(.push(from: cal.heading > 0 ? .trailing : .leading))
        }
        .clipped()
        .animation(.snappy(duration: 0.3), value: week.start)
        .padding(.horizontal, 8).padding(.bottom, 8)
    }

    private func row(_ week: CalendarSpan) -> some View {
        let days = week.dayStarts()
        let items = cal.items
        let daysWithItems = Set(days.filter { d in
            let end = Calendar.current.date(byAdding: .day, value: 1, to: d) ?? d
            return items.contains { !$0.item.workingLocation && $0.item.start < end && $0.item.end > d }
        })
        let working = items.filter { $0.item.workingLocation && $0.item.allDay }
        func location(_ d: Date) -> String? {
            working.first { $0.item.start <= d && $0.item.end > d }?.item.shownTitle
        }
        return VStack(spacing: 4) {
            HStack(spacing: 0) {
                ForEach(days, id: \.self) { d in
                    let today = Calendar.current.isDate(d, inSameDayAs: now)
                    Text(d.formatted(.dateTime.weekday(.abbreviated)).uppercased())
                        .font(.system(size: 11, weight: today ? .bold : .medium)).foregroundStyle(today ? Theme.ink : Theme.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            numbers(days, color: Theme.ink)
                .background { StripMark(cal: cal, week: week) }
                .overlay { numbers(days, color: Theme.ground).mask { StripMark(cal: cal, week: week) } }
            HStack(spacing: 0) {
                ForEach(days, id: \.self) { d in
                    let picked = Calendar.current.isDate(d, inSameDayAs: cal.day)
                    HStack(spacing: 3) {
                        if daysWithItems.contains(d) {
                            Circle().fill(picked ? Theme.ink : Theme.tertiary).frame(width: 4, height: 4)
                        }
                        if let place = location(d) { WorkPlaceIcon(place: place) }
                    }
                    .frame(maxWidth: .infinity).frame(height: working.isEmpty ? 4 : 11)
                }
            }
        }
        .accessibilityHidden(true)
        .overlay {
            HStack(spacing: 0) {
                ForEach(days, id: \.self) { d in
                    Button { cal.jump(to: d) } label: { Color.clear.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .accessibilityLabel([d.formatted(.dateTime.weekday(.wide).month(.wide).day()), location(d)].compactMap { $0 }.joined(separator: ", "))
                        .accessibilityAddTraits(Calendar.current.isDate(d, inSameDayAs: cal.day) ? .isSelected : [])
                }
            }
        }
    }

    private func numbers(_ days: [Date], color: Color) -> some View {
        HStack(spacing: 0) {
            ForEach(days, id: \.self) { d in
                let picked = Calendar.current.isDate(d, inSameDayAs: cal.day)
                Text(d.formatted(.dateTime.day()))
                    .font(.system(size: 17, weight: picked ? .semibold : .regular))
                    .foregroundStyle(color)
                    .frame(width: 32, height: 32)
                    .frame(maxWidth: .infinity)
            }
        }
    }
}

private struct StripMark: View {
    let cal: PhoneCalendar
    let week: CalendarSpan

    var body: some View {
        GeometryReader { geo in
            let cell = geo.size.width / 7
            Circle().fill(Theme.ink).frame(width: 32, height: 32)
                .position(x: (cal.markSpot(in: week) + 0.5) * cell, y: geo.size.height / 2)
        }
    }
}

struct NextMeetingStrip: View {
    let item: CalendarItem
    let now: Date
    let open: () -> Void

    var body: some View {
        let when = (CalendarText.countdown(item, now: now).map { $0 == "now" ? "Now" : "In " + $0.dropFirst(3) } ?? "")
        let detail = [when, item.compactPlace, "\(CalendarText.clock(item.start)) – \(CalendarText.clock(item.end))"]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(detail).scaledFont(12).foregroundStyle(Theme.stripSecondary).lineLimit(1).minimumScaleFactor(0.85)
                Text(item.shownTitle).scaledFont(16, weight: .semibold).foregroundStyle(Theme.onStrip).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let url = item.joinURL {
                Button("Join") {
                    Haptics.light()
                    MeetingLink.open(url)
                }
                .scaledFont(15, weight: .semibold).foregroundStyle(Theme.onStripButton)
                .padding(.horizontal, 20).padding(.vertical, 8).frame(minHeight: 44)
                .background(Theme.onStrip, in: Capsule())
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 10)
        .background(Theme.strip, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.stripEdge, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
    }
}

// MARK: - Timeline

struct DayTimeline: View {
    let cal: PhoneCalendar
    let now: Date
    static let gutter: CGFloat = 50
    static let secondGutter: CGFloat = 38

    private var secondZone: TimeZone? { cal.secondZone }
    private var totalGutter: CGFloat { Self.gutter + (secondZone == nil ? 0 : Self.secondGutter) }

    private struct EventLabel {
        let place: String?
        let spoken: String

        init(_ item: CalendarItem) {
            place = item.compactPlace
            let invitation = item.myPartstat == "NEEDS-ACTION" ? "Invited, RSVP" : nil
            spoken = [item.shownTitle, place, CalendarText.timeLine(item), invitation]
                .compactMap { $0 }.joined(separator: ", ")
        }
    }

    private struct Page: Identifiable {
        let days: [Date]
        let events: [GridEvent]
        let layout: CalendarGrid.Layout
        let slots: [CalendarTimeline.Slot]
        let labels: [String: EventLabel]
        let locations: [Date: String]
        var id: Date { days.first ?? .distantPast }
    }

    private var pages: [Page] {
        let all = cal.items, order = cal.model.calendars.map(\.href)
        return cal.pages.map { span in
            let days = span.dayStarts(), first = span.start, end = span.end()
            var locations: [Date: String] = [:], labels: [String: EventLabel] = [:]
            var events: [GridEvent] = []
            for event in all {
                let item = event.item
                guard item.start < end, item.end > first || item.start >= first else { continue }
                if item.workingLocation && item.allDay {
                    for day in days where day >= item.start && day < item.end { locations[day] = item.shownTitle }
                } else {
                    events.append(event)
                    if !CalendarGrid.isBanner(item) { labels[item.id] = EventLabel(item) }
                }
            }
            let layout = CalendarGrid.layout(events, days: days, order: order, compact: true)
            return Page(days: days, events: events, layout: layout, slots: CalendarTimeline.slots(layout.blocks),
                        labels: labels, locations: locations)
        }
    }

    private var many: Bool { cal.span.days > 1 }

    var body: some View {
        let pages = pages
        let current = pages.first { $0.id == cal.span.start } ?? pages[pages.count / 2]
        let gutterWidth = totalGutter
        GeometryReader { geo in
            let page = max(geo.size.width - gutterWidth - 8, 1)
            VStack(spacing: 0) {
                if many || secondZone != nil {
                    HStack(spacing: 0) {
                        if let zone = secondZone {
                            HStack(spacing: 0) {
                                Text(zone.abbreviation(for: current.days.first ?? now) ?? "")
                                    .font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.tertiary)
                                    .frame(width: Self.secondGutter, alignment: .trailing)
                                Text(TimeZone.current.abbreviation(for: current.days.first ?? now) ?? "")
                                    .font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary)
                                    .frame(width: Self.gutter - 4, alignment: .trailing)
                            }
                            .frame(width: gutterWidth, alignment: .trailing)
                            .padding(.trailing, 8)
                            .accessibilityHidden(true)
                        } else {
                            Color.clear.frame(width: gutterWidth + 8)
                        }
                        if many {
                            PageRow(motion: cal.motion, count: pages.count, width: page) {
                                ForEach(pages) { p in
                                    dayHeaders(p).frame(width: page)
                                        .accessibilityHidden(p.id != cal.span.start)
                                }
                            }
                        } else {
                            Spacer(minLength: 0)
                        }
                    }
                    .frame(height: many ? 32 : 18)
                    .padding(.bottom, 4)
                }
                if many, !current.layout.banners.isEmpty {
                    PageRow(motion: cal.motion, count: pages.count, width: page) {
                        ForEach(pages) { p in
                            bannerLanes(p, page: page)
                                .accessibilityHidden(p.id != cal.span.start)
                        }
                    }
                    .frame(height: bannerHeight(current), alignment: .top).clipped()
                    .padding(.leading, gutterWidth + 8).padding(.bottom, 6)
                } else if !many, current.events.contains(where: { CalendarGrid.isBanner($0.item) }) {
                    PageRow(motion: cal.motion, count: pages.count, width: page) {
                        ForEach(pages) { p in
                            chips(p).frame(width: page, alignment: .leading)
                                .accessibilityHidden(p.id != cal.span.start)
                        }
                    }
                    .frame(height: 26)
                    .padding(.leading, gutterWidth + 8).padding(.bottom, 6)
                }
                Divider().padding(.leading, 8)
                TimelineViewport(cal: cal, openingHour: CalendarGrid.openingHour(current.days, now: now, settings: cal.model.calendarSettings)) { hour in
                    ZStack(alignment: .topLeading) {
                        hours(hour, anchorDay: current.days.first ?? now)
                        PageRow(motion: cal.motion, count: pages.count, width: page) {
                            ForEach(pages) { p in
                                columns(p, page: page, hour: hour)
                                    .accessibilityHidden(p.id != cal.span.start)
                            }
                        }
                        .padding(.leading, gutterWidth + 8)
                        if cal.span.contains(now) { nowPill(hour) }
                    }
                }
            }
            .onAppear { cal.motion.width = page }
            .onChange(of: page) { cal.motion.width = page }
        }
    }

    private func chips(_ p: Page) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(p.events.filter { CalendarGrid.isBanner($0.item) }) { b in
                    Button { cal.tapped(b.item) } label: {
                        HStack(spacing: 6) {
                            Text(b.item.shownTitle).font(.system(size: 13)).foregroundStyle(CalendarText.ink(b.item.color)).lineLimit(1)
                            dots(b)
                        }
                        .padding(.horizontal, 9).frame(height: 26)
                        .background(CalendarText.fill(b.item.color), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.trailing, 16)
        }
    }

    private func bannerHeight(_ p: Page) -> CGFloat {
        (p.layout.banners.isEmpty ? 0 : 28) + (p.layout.more.isEmpty ? 0 : 24)
    }

    private func bannerLanes(_ p: Page, page: CGFloat) -> some View {
        let row: CGFloat = 28
        let day = page / CGFloat(max(p.days.count, 1))
        return ZStack(alignment: .topLeading) {
            ForEach(p.layout.banners.filter { $0.lane == 0 }) { b in
                Button { cal.tapped(b.item.item) } label: {
                    HStack(spacing: 6) {
                        Text(b.item.item.shownTitle).font(.system(size: 13)).foregroundStyle(CalendarText.ink(b.item.item.color)).lineLimit(1)
                        dots(b.item)
                    }
                    .padding(.horizontal, 8)
                    .frame(width: max(day * CGFloat(b.last - b.first + 1) - 4, 0), height: row - 4, alignment: .leading)
                    .background(CalendarText.fill(b.item.item.color), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .offset(x: day * CGFloat(b.first) + 2)
            }
            ForEach(p.layout.more.sorted { $0.key < $1.key }, id: \.key) { d, n in
                Button {
                    guard d < p.days.count else { return }
                    withAnimation(.snappy) {
                        cal.go(p.days[d])
                        cal.single = true
                        cal.setLayout(.schedule)
                    }
                } label: {
                    Text("+\(n)").font(.system(size: 12)).foregroundStyle(Theme.secondary)
                        .frame(minWidth: 44, minHeight: 24, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(n) more")
                .offset(x: day * CGFloat(d) + 8, y: row)
            }
        }
        .frame(width: page, height: bannerHeight(p), alignment: .topLeading)
    }

    private func dayHeaders(_ p: Page) -> some View {
        HStack(spacing: 0) {
            ForEach(p.days, id: \.self) { d in
                let today = Calendar.current.isDate(d, inSameDayAs: now)
                Button {
                    withAnimation(.snappy) {
                        cal.go(d)
                        cal.single = true
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(d.formatted(.dateTime.weekday(.abbreviated))).font(.system(size: 13)).foregroundStyle(Theme.secondary).lineLimit(1)
                        Text(d.formatted(.dateTime.day())).font(.system(size: 15, weight: today ? .bold : .medium)).lineLimit(1)
                            .foregroundStyle(today ? Theme.ground : Theme.ink)
                            .frame(minWidth: 26, minHeight: 26)
                            .background(today ? Theme.ink : .clear, in: Circle())
                        if let place = p.locations[d] { WorkPlaceIcon(place: place) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// Compact second-zone hour label (e.g. "6p", "6:30p", or "18" on 24h clock).
    private static func zoneLabel(_ instant: Date, zone: TimeZone) -> String {
        var c = Calendar.current
        c.timeZone = zone
        let h = c.component(.hour, from: instant)
        let m = c.component(.minute, from: instant)
        if CalendarText.uses24Hour {
            return m == 0 ? String(format: "%02d", h) : String(format: "%02d:%02d", h, m)
        }
        let h12 = h % 12 == 0 ? 12 : h % 12
        let suffix = h < 12 ? "a" : "p"
        return m == 0 ? "\(h12)\(suffix)" : String(format: "%d:%02d%@", h12, m, suffix)
    }

    /// The hour labels and rules, hiding any hour label colliding with today's red current-time pill.
    private func hours(_ hour: CGFloat, anchorDay: Date) -> some View {
        let nowHours: Double? = cal.span.contains(now)
            ? CalendarGrid.clockHours(now, on: Calendar.current.startOfDay(for: now))
            : nil
        let dayStart = Calendar.current.startOfDay(for: anchorDay)
        return VStack(spacing: 0) {
            ForEach(0..<24, id: \.self) { h in
                let hideLocal = PhoneTimelineLayout.hidesHourLabel(h, nowHours: nowHours, hourHeight: hour)
                HStack(alignment: .top, spacing: 8) {
                    HStack(spacing: 4) {
                        if let zone = secondZone {
                            Text(h == 0 ? "" : Self.zoneLabel(dayStart.addingTimeInterval(TimeInterval(h * 3600)), zone: zone))
                                .font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                                .lineLimit(1)
                                .frame(width: Self.secondGutter - 4, alignment: .trailing)
                                .accessibilityHidden(true)
                        }
                        Text(h == 0 ? "" : CalendarText.hour(h)).font(.system(size: 11)).foregroundStyle(Theme.secondary)
                            .lineLimit(1)
                            .opacity(hideLocal ? 0 : 1)
                            .frame(width: Self.gutter - 8, alignment: .trailing)
                    }
                    .offset(y: -7)
                    VStack { Divider() }
                }
                .frame(height: hour, alignment: .top)
            }
        }
    }

    private func columns(_ p: Page, page: CGFloat, hour: CGFloat) -> some View {
        let column = page / CGFloat(max(p.days.count, 1))
        return ZStack(alignment: .topLeading) {
            HStack(spacing: 0) {
                ForEach(Array(p.days.enumerated()), id: \.offset) { i, d in
                    VStack(spacing: 0) {
                        ForEach(0..<24, id: \.self) { h in
                            Color.clear.frame(height: hour)
                                .contentShape(Rectangle())
                                .onLongPressGesture(minimumDuration: 0.4) {
                                    guard !cal.motion.pinching else { return }
                                    Haptics.light()
                                    if let date = Calendar.current.date(bySettingHour: h, minute: 0, second: 0, of: d) { cal.startEvent(at: date) }
                                }
                        }
                    }
                    .overlay(alignment: .leading) { if many && i > 0 { Rectangle().fill(Theme.hairline).frame(width: 1) } }
                }
            }
            ForEach(p.slots) { slot in
                block(slot, column: column, hour: hour, label: p.labels[slot.block.item.id])
            }
            if let i = p.days.firstIndex(where: { Calendar.current.isDate($0, inSameDayAs: now) }) {
                Rectangle().fill(Theme.alarm).frame(width: column, height: 1.5)
                    .offset(x: column * CGFloat(i), y: CGFloat(CalendarGrid.clockHours(now, on: p.days[i])) * hour - 0.75)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: page, height: hour * 24, alignment: .topLeading)
        .overlay(alignment: .leading) { PageSeam(motion: cal.motion) }
    }

    private func nowPill(_ hour: CGFloat) -> some View {
        let y = CGFloat(CalendarGrid.clockHours(now, on: Calendar.current.startOfDay(for: now))) * hour
        return Text(CalendarText.clock(now)).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.onAlarm)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Theme.alarm, in: Capsule())
            .padding(.leading, 4)
            .frame(width: totalGutter, height: 16, alignment: .trailing)
            .offset(y: y - 8)
            .allowsHitTesting(false)
    }

    private func block(_ slot: CalendarTimeline.Slot, column: CGFloat, hour: CGFloat, label: EventLabel?) -> some View {
        let b = slot.block, item = b.item.item
        let width = column / CGFloat(b.columns), w = max(1, width - 3)
        let target = slot.target(hourHeight: hour)
        let hit = max(1, target.upperBound - target.lowerBound)
        let top = b.top * hour - target.lowerBound
        let height = max(1, (b.bottom - b.top) * hour - 2)
        let tiny = height < 17
        let invited = item.myPartstat == "NEEDS-ACTION", past = item.end <= now
        let ink = past ? Theme.ink.opacity(0.76) : CalendarText.ink(item.color)
        let shape = RoundedRectangle(cornerRadius: 5)
        let overlap = b.overlapMinutes > 0 ? "\(b.overlapMinutes) minute overlap" : nil
        let spoken = (label?.spoken ?? item.shownTitle) + (overlap.map { ", \($0)" } ?? "")
        return Button { cal.tapped(item) } label: {
            ZStack(alignment: .topLeading) {
                Group {
                    if tiny {
                        Capsule().fill(CalendarText.color(item.color)).frame(width: min(3, w))
                    } else {
                        shape.fill(invited ? Theme.ground : past ? Theme.fill : CalendarText.fill(item.color))
                    }
                }
                .frame(width: w, height: height, alignment: .leading)
                .overlay {
                    if invited {
                        shape.strokeBorder(CalendarText.color(item.color), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    }
                    if many && cal.open?.id == item.id { shape.strokeBorder(Theme.ink, lineWidth: 2) }
                }
                .offset(y: top + 1)
                if hit >= 16 {
                    let service = (!item.cancelled && !item.declined && !tiny && w >= 54) ? item.joinURL.flatMap(MeetingLink.kind) : nil
                    HStack(alignment: .top, spacing: 3) {
                        eventText(item.shownTitle, place: label?.place, twoLines: height >= 39)
                        if overlap != nil {
                            Image(systemName: "exclamationmark.circle.fill").font(.system(size: 11))
                        }
                        if w >= 82 { dots(b.item) }
                        if let service {
                            Spacer(minLength: 2)
                            MeetingServiceBadge(service: service, size: height >= 26 ? 14 : 11)
                                .padding(.top, height >= 26 ? 1 : 0)
                        }
                    }
                    .font(.system(size: 13)).foregroundStyle(ink)
                    .strikethrough(item.cancelled || item.declined)
                    .padding(.horizontal, w < 48 ? 2 : 6)
                    .frame(width: w, height: tiny ? 16 : height, alignment: height < 26 ? .leading : .topLeading)
                    .offset(y: tiny ? min(hit - 16, max(0, top + (height - 16) / 2 + 1)) : top + (height < 26 ? 1 : 4))
                }
            }
            .frame(width: w, height: hit, alignment: .topLeading)
            .clipped().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(spoken)
        .offset(x: column * CGFloat(b.day) + width * CGFloat(b.column) + 1, y: target.lowerBound)
    }

    @ViewBuilder private func eventText(_ title: String, place: String?, twoLines: Bool) -> some View {
        let name = Text(title).fontWeight(.semibold).lineLimit(1)
        if let place {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    name
                    Text("· \(place)").font(.system(size: 12)).opacity(0.86)
                }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 1) {
                    name
                    if twoLines { Text(place).font(.system(size: 12)).opacity(0.86).lineLimit(1) }
                }
            }
        } else { name }
    }

    @ViewBuilder private func dots(_ event: GridEvent) -> some View {
        if !event.also.isEmpty {
            HStack(spacing: 2) {
                Circle().fill(CalendarText.color(event.item.color)).frame(width: 7, height: 7)
                ForEach(event.also.prefix(2), id: \.self) { href in
                    let color = cal.model.calendars.first { $0.href == href }?.color
                    Circle().fill(CalendarText.color(color)).frame(width: 7, height: 7)
                }
            }.fixedSize().accessibilityHidden(true)
        }
    }
}

// MARK: - Sliding pages

@MainActor @Observable
final class PageMotion {
    var pinching = false
    var drag: CGFloat = 0
    var at: CGFloat = 1
    var width: CGFloat = 0
    var sliding = false

    var position: CGFloat { at - (width > 0 ? drag / width : 0) }
}

struct PageRow<Content: View>: View {
    let motion: PageMotion
    let count: Int
    let width: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 0) { content }
            .frame(width: width * CGFloat(max(count, 1)), alignment: .leading)
            .modifier(PageSlide(motion: motion, width: width))
            .frame(width: width, alignment: .leading)
            .clipped()
            .contentShape(Rectangle())
    }
}

private struct PageSlide: ViewModifier {
    let motion: PageMotion
    let width: CGFloat

    func body(content: Content) -> some View {
        content.offset(x: -motion.position * width)
    }
}

struct PageSeam: View {
    let motion: PageMotion

    var body: some View {
        Rectangle().fill(Theme.edge).frame(width: 1)
            .opacity(motion.sliding ? 1 : 0)
            .animation(.easeOut(duration: 0.2), value: motion.sliding)
            .allowsHitTesting(false)
    }
}

// MARK: - Schedule

struct SchedulePages: View {
    let cal: PhoneCalendar
    let now: Date

    var body: some View {
        GeometryReader { geo in
            let page = geo.size.width
            PageRow(motion: cal.motion, count: cal.pages.count, width: page) {
                ForEach(cal.pages, id: \.start) { span in
                    DaySchedule(cal: cal, now: now, day: span.start)
                        .frame(width: page)
                        .overlay(alignment: .leading) { PageSeam(motion: cal.motion) }
                        .accessibilityHidden(span.start != cal.span.start)
                }
            }
            .onAppear { cal.motion.width = page }
            .onChange(of: page) { cal.motion.width = page }
        }
    }
}

struct DaySchedule: View {
    let cal: PhoneCalendar
    let now: Date
    let day: Date
    @ScaledMetric(relativeTo: .subheadline) private var timeWidth: CGFloat = 52

    var body: some View {
        let events = cal.items(on: day).map(\.item)
        let banners = events.filter(CalendarGrid.isBanner)
        let timed = events.filter { !CalendarGrid.isBanner($0) }.sorted { $0.start < $1.start }
        let today = Calendar.current.isDate(day, inSameDayAs: now)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(banners.enumerated()), id: \.element.id) { i, b in
                    Button { cal.tapped(b) } label: {
                        HStack(alignment: .center, spacing: 10) {
                            Text(i == 0 ? "All day" : "").scaledFont(13).foregroundStyle(Theme.secondary).lineLimit(1).frame(width: timeWidth, alignment: .trailing)
                            Rectangle().fill(CalendarText.color(b.color)).frame(width: 3, height: 22)
                            Text(b.summary).scaledFont(15).foregroundStyle(Theme.ink).lineLimit(2)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 8)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if timed.isEmpty, banners.isEmpty {
                    Text("Nothing on this day").scaledFont(15).foregroundStyle(Theme.secondary).padding(.top, 24).frame(maxWidth: .infinity)
                }
                ForEach(Array(timed.enumerated()), id: \.element.id) { i, item in
                    if today, item.start > now, i == 0 || timed[i - 1].start <= now { nowLine }
                    if i > 0 { gap(after: timed[..<i].map(\.end).max()!, before: item.start) }
                    row(item, overlaps: timed.filter { $0.id != item.id && $0.start < item.end && $0.end > item.start }.map(\.summary), past: item.end <= now)
                }
                if today, let last = timed.last, last.start <= now { nowLine }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 110)
        }
    }

    private func row(_ item: CalendarItem, overlaps: [String], past: Bool) -> some View {
        let c = CalendarText.color(item.color)
        let invited = item.myPartstat == "NEEDS-ACTION"
        let next = !past && item.start > now && CalendarText.countdown(item, now: now) != nil
        return Button { cal.tapped(item) } label: {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(CalendarText.clock(item.start)).scaledFont(14, weight: next ? .semibold : .regular)
                    Text(CalendarText.length(item.end.timeIntervalSince(item.start))).scaledFont(12).foregroundStyle(Theme.secondary)
                }
                .lineLimit(1).foregroundStyle(Theme.ink).frame(width: timeWidth, alignment: .trailing)
                Group {
                    if invited { DashedBar(color: c) } else { Rectangle().fill(past ? Theme.tertiary.opacity(0.5) : c) }
                }
                .frame(width: 3)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.shownTitle).scaledFont(16, weight: .medium)
                            .foregroundStyle(past ? Theme.secondary : Theme.ink).strikethrough(item.cancelled || item.declined)
                        if let service = item.joinURL.flatMap(MeetingLink.kind), !item.cancelled, !item.declined {
                            MeetingServiceBadge(service: service, size: 15)
                        }
                    }
                    if invited {
                        Text("Invited · RSVP").scaledFont(13, weight: .medium).foregroundStyle(Theme.accent)
                    } else if let o = overlaps.first {
                        Text("Overlaps \(o)").scaledFont(13).foregroundStyle(Theme.danger)
                    } else if let s = detail(item) {
                        Text(s).scaledFont(13).foregroundStyle(Theme.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if past {
                    Text("Done").scaledFont(12).foregroundStyle(Theme.secondary)
                } else if let cd = CalendarText.countdown(item, now: now), item.start > now, item.start.timeIntervalSince(now) < 3 * 3600 {
                    Text(cd).scaledFont(13, weight: .semibold).foregroundStyle(Theme.accent)
                }
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func detail(_ i: CalendarItem) -> String? {
        let place = i.compactPlace
        let cal = i.calendarName
        return [place, cal].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private func gap(after: Date, before: Date) -> some View {
        let free = before.timeIntervalSince(after)
        if free >= 15 * 60 {
            HStack(spacing: 8) {
                Text("\(CalendarText.length(free)) free").scaledFont(12).foregroundStyle(Theme.secondary).lineLimit(1).fixedSize().frame(minWidth: 64, alignment: .leading)
                Line().stroke(Theme.rowRule, style: StrokeStyle(lineWidth: 1, dash: [3, 3])).frame(height: 1)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .onLongPressGesture {
                Haptics.light()
                cal.startEvent(at: after)
            }
        }
    }

    private var nowLine: some View {
        HStack(spacing: 6) {
            Text(CalendarText.clock(now)).scaledFont(11, weight: .semibold).lineLimit(1).foregroundStyle(Theme.alarm).frame(width: timeWidth, alignment: .trailing)
            Circle().fill(Theme.alarm).frame(width: 6, height: 6)
            Rectangle().fill(Theme.alarm).frame(height: 1.5)
        }
        .padding(.vertical, 2)
    }
}

struct DashedBar: View {
    let color: Color
    var body: some View {
        GeometryReader { g in
            Path { p in p.move(to: CGPoint(x: g.size.width / 2, y: 0)); p.addLine(to: CGPoint(x: g.size.width / 2, y: g.size.height)) }
                .stroke(color, style: StrokeStyle(lineWidth: g.size.width, dash: [4, 3]))
        }
    }
}

struct Line: Shape {
    func path(in r: CGRect) -> Path { Path { p in p.move(to: CGPoint(x: 0, y: r.midY)); p.addLine(to: CGPoint(x: r.maxX, y: r.midY)) } }
}

struct CalendarAskDialog: ViewModifier {
    @Bindable var cal: PhoneCalendar
    let onDetails: Bool

    func body(content: Content) -> some View {
        let shown = (cal.open != nil) == onDetails
        content.confirmationDialog(cal.ask?.title ?? "", isPresented: Binding(get: { shown && cal.ask != nil }, set: { if !$0, cal.ask != nil { cal.cancelAsk() } }),
                                   titleVisibility: .visible, presenting: cal.ask) { a in
            ForEach(Array(a.options.enumerated()), id: \.offset) { i, o in
                Button(o) { cal.answerAsk(i) }
            }
            Button("Cancel", role: .cancel) { cal.cancelAsk() }
        } message: { a in
            if let d = a.detail { Text(d) }
        }
    }
}
#endif
