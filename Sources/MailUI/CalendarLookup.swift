import Foundation
import MailCore

/// What the command menu reads a typed line as, for the calendar
/// ([spec › Command menu and search](../../docs/mockups/calendar/spec.md#command-menu-and-search-mac-and-iphone)): a date to go
/// to, an event to create, the free time that day, and the events the words find. Read from the local store only.
public struct CalendarLookup: Sendable {
    public struct Gap: Sendable, Hashable {
        public var start: Date
        public var end: Date
        /// "after LP sync, before Design review", "end of working hours".
        public var note: String
    }

    /// The day the line names, its first moment.
    public var day: Date?
    /// Timed and all-day events that day.
    public var dayEvents = 0
    public var free: [Gap] = []
    /// A title and a time: "New event: Lunch with Sam, Fri 1 PM".
    public var create: QuickAdd.Result?
    public var events: [CalendarItem] = []

    /// Working hours until Settings carries them (server-requirements.md › Calendar settings).
    static let workStart = 9.0, workEnd = 17.5

    /// "3 events · free 12 – 2 and after 4".
    /// A line that makes an event as it stands: a title, a day or a time, and nothing quick add would flag. A guest
    /// name that matches more than one person still asks in quick add.
    public static func makesEvent(_ r: QuickAdd.Result) -> Bool {
        r.start != nil && r.problem == nil && !r.title.isEmpty && r.tokens.contains { $0.kind == .time || $0.kind == .day }
    }

    public var daySummary: String {
        var parts = [dayEvents == 0 ? "nothing on" : dayEvents == 1 ? "1 event" : "\(dayEvents) events"]
        if !free.isEmpty, dayEvents > 0 {
            let spans = free.prefix(3).map { g in
                g.note == "end of working hours" ? "after \(Self.hour(g.start))" : "\(Self.hour(g.start)) – \(Self.hour(g.end))"
            }
            parts.append("free " + ListFormatter.localizedString(byJoining: spans))
        }
        return parts.joined(separator: " · ")
    }

    /// "12", "4:30", "noon" is left to the clock: the shortest hour a person would say.
    static func hour(_ d: Date) -> String {
        CalendarText.short(d)
    }
}

@MainActor
extension AccountModel {
    /// The line read for the calendar; nil when it names no day, makes no event and finds nothing.
    public func calendarLookup(_ text: String, now: Date = Date()) -> CalendarLookup? {
        let line = text.trimmingCharacters(in: .whitespaces)
        guard hasCalendar, line.count >= 2 else { return nil }
        var out = CalendarLookup()
        let free = line.lowercased().hasPrefix("free ") ? String(line.dropFirst(5)) : nil
        if let d = TimeText.day(free ?? line, now: now) {
            out.day = d
            let end = Calendar.current.date(byAdding: .day, value: 1, to: d)!
            let hidden = hiddenCalendars
            let raw = (try? context.mail.read { try $0.occurrences(from: d, to: end) }) ?? []
            let items = CalendarGrid.merge(raw, calendars: calendars, hidden: hidden).map(\.item)
                .filter { !$0.cancelled && !$0.declined && $0.start < end && $0.end > d }
            out.dayEvents = Set(items.map { "\($0.uid)\($0.start)" }).count
            out.free = Self.gaps(items.filter { !$0.allDay }, day: d, now: now, settings: calendarSettings)
        } else if free == nil {
            let r = quickAddParser(now: now).parse(line)
            if CalendarLookup.makesEvent(r) { out.create = r }
            let q = EventQuery.parse(line, now: now)
            let hidden = hiddenCalendars
            // Event search: any text that isn't a date. A line that makes an event searches its title words only.
            out.events = (try? context.mail.read { try $0.searchEvents(out.create == nil ? q : EventQuery.parse(r.title, now: now), now: now, hidden: hidden) }) ?? []
        }
        return out.day == nil && out.create == nil && out.events.isEmpty ? nil : out
    }

    /// Free stretches of 30 minutes or more inside working hours, from now on today.
    public static func gaps(_ items: [CalendarItem], day: Date, now: Date,
                            settings: CalendarSettings = .standard, calendar: Calendar = .current) -> [CalendarLookup.Gap] {
        let workStart: Double
        let workEnd: Double
        if settings.workingHours.isEmpty {
            workStart = CalendarLookup.workStart
            workEnd = CalendarLookup.workEnd
        } else {
            let weekday = calendar.component(.weekday, from: day)
            guard let work = settings.workingHours[weekday], work.end > work.start else { return [] }
            workStart = work.start
            workEnd = work.end
        }
        let open = day.addingTimeInterval(workStart * 3600), close = day.addingTimeInterval(workEnd * 3600)
        var cursor = max(open, now), before: CalendarItem?, out: [CalendarLookup.Gap] = []
        for i in items.sorted(by: { $0.start < $1.start }) where i.end > cursor && i.start < close {
            if i.start.timeIntervalSince(cursor) >= 1800 {
                out.append(.init(start: cursor, end: i.start, note: before.map { "after \($0.summary), before \(i.summary)" } ?? "before \(i.summary)"))
            }
            if i.end > cursor { cursor = i.end; before = i }
        }
        if close.timeIntervalSince(cursor) >= 1800 {
            out.append(.init(start: cursor, end: close, note: before == nil ? "all day" : "end of working hours"))
        }
        return out
    }
}
