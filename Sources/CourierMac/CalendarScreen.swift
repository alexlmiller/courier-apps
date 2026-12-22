import AppKit
import MailCore
import MailUI
import SwiftUI

/// The full calendar's state on the Mac (`G C`, spec "Mac" › Week and "Getting around on the Mac"): the days shown, the
/// view, the event selected, the hour height, the sidebar and the calendars hidden. Days shown, zoom, the sidebar and
/// the hidden calendars are remembered on this Mac.
@MainActor @Observable
final class CalendarScreen {
    /// The second time zone shown beside the hours, from the calendar settings.
    var secondZone: TimeZone? { model.calendarSettings.second() }
    enum Mode: String, CaseIterable { case day = "Day", week = "Week", month = "Month", schedule = "Schedule" }

    static let daysKey = "calendar.days", zoomKey = "calendar.hourHeight", sidebarKey = "calendar.sidebarShown", hiddenKey = "calendar.hidden"
    static let zoomRange: ClosedRange<CGFloat> = 16...240

    let model: AccountModel
    @ObservationIgnored let defaults: UserDefaults
    var calendar: Calendar { .current }

    private(set) var span: CalendarSpan
    private(set) var mode: Mode
    /// The month the sidebar shows (`⌥↑` `⌥↓` turn it).
    var month: Date
    /// The selected event's id (`CalendarItem.id`).
    var selected: String? { didSet { if selected != oldValue, detailsFor != nil, detailsFor != selected { detailsFor = nil; details = nil } } }
    var hourHeight: CGFloat { didSet { defaults.set(Double(hourHeight), forKey: Self.zoomKey) } }
    var sidebar: Bool { didSet { defaults.set(sidebar, forKey: Self.sidebarKey) } }
    /// Calendar hrefs not drawn. Synced with `model.hiddenCalendars` so menu bar, day panel, lookup, and invites match.
    var hidden: Set<String> {
        didSet {
            defaults.set(Array(hidden).sorted(), forKey: Self.hiddenKey)
            if defaults === UserDefaults.standard, model.hiddenCalendars != hidden {
                model.hiddenCalendars = hidden
            }
        }
    }
    /// The all-day row shows every lane.
    var allDayOpen = false
    // Changing events (CalendarEditing.swift).
    var quickAdd: QuickAddState?
    var editor: EditorState?
    var ask: CalendarAsk?
    var drag: GridDrag?
    /// The event whose details show, and what was read for it.
    var detailsFor: String?
    var details: EventDetails?
    /// Set by the window: what Open Email does with a thread, so the mail shows it.
    @ObservationIgnored var showThread: ((String) -> Void)?
    @ObservationIgnored var detailsCache: EventDetails?
    @ObservationIgnored var pending: PendingChange?
    @ObservationIgnored var scope: EventScope = .all

    /// Bumped to scroll the grid to where it opens (now on today, else the start of work).
    private(set) var scrollRequest = 0
    /// The ranges shown before each jump, for `⌘[`.
    @ObservationIgnored private var history: [(CalendarSpan, Mode)] = []
    /// The days a week view shows (7, or 2 to 14 set with the number keys): Week comes back to it from Day.
    @ObservationIgnored private var gridDays: Int

    init(model: AccountModel, defaults: UserDefaults = .standard, now: Date = Date()) {
        self.model = model
        self.defaults = defaults
        let days = defaults.object(forKey: Self.daysKey) as? Int ?? 7
        gridDays = days > 1 ? days : 7
        span = CalendarSpan.showing(now, days: days)
        mode = days == 1 ? .day : .week
        month = now
        let zoom = defaults.object(forKey: Self.zoomKey) as? Double ?? 54
        hourHeight = min(max(CGFloat(zoom), Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        sidebar = defaults.object(forKey: Self.sidebarKey) as? Bool ?? true
        let initialHidden = Set(defaults.stringArray(forKey: Self.hiddenKey) ?? [])
        hidden = initialHidden
        if defaults === UserDefaults.standard, model.hiddenCalendars != initialHidden {
            model.hiddenCalendars = initialHidden
        }
    }

    // MARK: What is shown

    /// The range read from the store for the view.
    var range: DateInterval {
        switch mode {
        case .day, .week: return DateInterval(start: span.start, end: span.end(calendar))
        case .month:
            let days = MiniMonth.days(month, calendar)
            return DateInterval(start: days.first!, end: calendar.date(byAdding: .day, value: 1, to: days.last!)!)
        case .schedule:
            return DateInterval(start: span.start, end: span.end(calendar))
        }
    }

    /// The events of the shown calendars, one per event (spec "One event on several calendars"), hiding sync-rule mirrors too.
    var items: [GridEvent] {
        CalendarGrid.merge(model.calendarItems, calendars: model.calendars, hidden: hidden)
    }

    func load() { model.showCalendar(range) }

    func title(now: Date = Date()) -> String {
        switch mode {
        case .month:
            return month.formatted(.dateTime.month(.wide).year())
        case .day, .week, .schedule: return span.title(now: now, calendar)
        }
    }

    // MARK: Moving

    private func set(_ s: CalendarSpan, mode m: Mode? = nil, remember: Bool = false, scroll: Bool = true) {
        if remember { history.append((span, mode)); if history.count > 50 { history.removeFirst() } }
        let wasDays = span.days
        span = s
        if let m { mode = m }
        if mode != .month { month = span.contains(Date(), calendar) ? Date() : span.start }
        if s.days != wasDays || m != nil { defaults.set(mode == .day ? 1 : s.days, forKey: Self.daysKey) }
        if s.days > 1 { gridDays = s.days }
        selected = nil
        allDayOpen = false
        load()
        if scroll { scrollRequest += 1 }
    }

    /// A day on or back, keeping the scroll (a sideways swipe).
    func moveDays(_ n: Int) { set(span.moved(days: n, calendar), scroll: false) }

    /// `T`: today, in the view shown.
    func today(now: Date = Date()) {
        if mode == .month { month = now; load(); return }
        set(CalendarSpan.showing(now, days: span.days), remember: !span.contains(now, calendar))
    }

    /// `J` `K` and the arrows: the next or previous period.
    func step(_ n: Int) {
        if mode == .month {
            month = calendar.date(byAdding: .month, value: n, to: month) ?? month
            load()
            return
        }
        set(span.shifted(n, calendar))
    }

    /// `1` to `7`, `+` and `−`: the days shown, built around today while it is on screen.
    func setDays(_ n: Int, now: Date = Date()) {
        let n = min(max(n, 1), CalendarSpan.maxDays)
        set(span.resized(n, today: now, calendar), mode: n == 1 ? .day : .week)
    }

    func show(_ m: Mode, now: Date = Date()) {
        switch m {
        case .day: setDays(1, now: now)
        case .week: setDays(gridDays, now: now)
        case .month:
            history.append((span, mode))
            mode = .month
            month = span.contains(now, calendar) ? now : span.start
            selected = nil
            load()
        case .schedule: set(CalendarSpan(start: span.contains(now, calendar) ? now : span.start, days: span.days, calendar: calendar), mode: .schedule)
        }
    }

    /// One day alone (a day header double-clicked, a day picked in the month).
    func showDay(_ day: Date) { set(CalendarSpan(start: day, days: 1, calendar: calendar), mode: .day, remember: true) }
    /// The week of `day` (a click in the mini month, the week number).
    func showWeek(_ day: Date) { set(CalendarSpan.showing(day, days: 7, calendar: calendar), mode: .week, remember: true) }
    /// Exactly these days (a drag across the mini month).
    func showSpan(_ s: CalendarSpan) { set(s, mode: s.days == 1 ? .day : .week, remember: true) }

    /// A date from the command menu: brought into the days shown (a month view shows its week), remembered for `⌘[`.
    func goTo(_ day: Date) {
        if mode == .month || mode == .schedule {
            set(CalendarSpan.showing(day, days: mode == .month ? 7 : span.days, calendar: calendar), mode: mode == .month ? .week : nil, remember: true)
        } else if !span.contains(day, calendar) {
            set(span.bringing(day, calendar), remember: true)
        }
    }

    /// `⌘[`: the range shown before the last jump.
    func goBack() {
        guard let (s, m) = history.popLast() else { return }
        span = s
        mode = m
        month = s.start
        selected = nil
        load()
        scrollRequest += 1
    }

    /// `⌥↑` `⌥↓`: turn the sidebar's month.
    func turnMonth(_ n: Int) { month = calendar.date(byAdding: .month, value: n, to: month) ?? month }

    // MARK: Zoom

    func zoom(by factor: CGFloat) { hourHeight = min(max(hourHeight * factor, Self.zoomRange.lowerBound), Self.zoomRange.upperBound) }

    // MARK: Events

    /// `Tab` and the arrows: the next or previous event in time order, bringing its day on screen.
    func walk(_ step: Int, now: Date = Date()) {
        guard let g = CalendarGrid.neighbor(of: selected, in: items, by: step, now: now) else { return }
        selected = g.id
    }

    /// `N`: the next upcoming event, wherever it is.
    func nextUpcoming(now: Date = Date()) {
        let end = calendar.date(byAdding: .day, value: 14, to: now)!
        let upcoming = CalendarGrid.merge(model.agenda, calendars: model.calendars, hidden: hidden)
        guard let g = CalendarGrid.next(in: upcoming, now: now), g.item.start < end else { return }
        if mode == .month || !span.contains(g.item.start, calendar) {
            set(span.bringing(g.item.start, calendar), mode: mode == .month ? .week : nil, remember: true)
        }
        selected = g.id
    }

    /// `Esc`: the selection, then the expanded all-day row; false when nothing was left to close.
    func escape() -> Bool {
        if detailsFor != nil { closeDetails(); return true }
        if selected != nil { selected = nil; return true }
        if allDayOpen { allDayOpen = false; return true }
        return false
    }

    func toggle(_ calendarHref: String) {
        if hidden.contains(calendarHref) { hidden.remove(calendarHref) } else { hidden.insert(calendarHref) }
    }
}
