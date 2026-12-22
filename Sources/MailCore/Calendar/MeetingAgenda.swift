import Foundation

/// The menu bar item's meetings ([spec › Menu bar](../../../docs/mockups/calendar/spec.md#mac)): today's and tomorrow's
/// timed events, the one under way and the next. Ported from the work app's `MeetingAgenda` (`Sources/MeetingBar.swift`),
/// read from `CalendarItem` instead of Google's JSON.
public struct MeetingAgenda: Sendable, Equatable {
    public let today: [CalendarItem]
    public let tomorrow: [CalendarItem]
    public let current: CalendarItem?
    public let next: CalendarItem?

    /// `items` may hold the same event on several calendars once each (`CalendarGrid.merge` first).
    /// Passing `calendars` and/or `hidden` filters hidden calendars and deduplicates `copyOf` sync-rule mirrors automatically.
    public init(_ items: [CalendarItem], now: Date, calendar: Calendar = .current,
                calendars: [CalendarInfo]? = nil, hidden: Set<String> = []) {
        let filtered: [CalendarItem]
        if let calendars {
            filtered = CalendarGrid.merge(items, calendars: calendars, hidden: hidden).map(\.item)
        } else {
            let visible = CalendarGrid.visibleItems(items, hidden: hidden, showHiddenCopies: false)
            // Deduplicate explicit `copyOf` sync-rule mirrors even when calendar metadata isn't supplied.
            var bestByKey: [String: CalendarItem] = [:]
            var order: [String] = []
            for item in visible {
                let canonicalUID = item.copyOf ?? item.uid
                let key = canonicalUID.isEmpty ? item.id : "\(item.start.timeIntervalSince1970)#\(canonicalUID)"
                if let existing = bestByKey[key] {
                    let existingIsCopy = existing.copyOf != nil
                    let itemIsCopy = item.copyOf != nil
                    if (existingIsCopy && !itemIsCopy) || (existingIsCopy == itemIsCopy && item.detail > existing.detail) {
                        bestByKey[key] = item
                    }
                } else {
                    bestByKey[key] = item
                    order.append(key)
                }
            }
            filtered = order.compactMap { bestByKey[$0] }
        }
        let day = calendar.startOfDay(for: now)
        let nextDay = calendar.date(byAdding: .day, value: 1, to: day) ?? day
        let sorted = filtered.filter { !CalendarGrid.isBanner($0) && $0.end > $0.start && !$0.cancelled && !$0.declined }
            .sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        // Today keeps what ended within the hour, so a meeting that ran over is still there to rejoin.
        today = sorted.filter { $0.start < nextDay && $0.end > max(day, now.addingTimeInterval(-3600)) }
        tomorrow = sorted.filter { calendar.isDate($0.start, inSameDayAs: nextDay) }
        current = today.last { $0.start <= now && now < $0.end }
        next = today.first { $0.start > now }
    }

    public static func short(_ title: String) -> String { title.count > 28 ? String(title.prefix(27)) + "…" : title }

    /// The bar's text: the next meeting with a countdown once it is 15 minutes away or nothing is under way, else the
    /// current one with the time left. Empty with neither.
    public func title(at now: Date) -> String {
        if let next, current == nil || next.start.timeIntervalSince(now) <= 15 * 60 {
            return "\(Self.short(next.summary)) in \(Self.minutes(next.start.timeIntervalSince(now)))"
        }
        if let current { return "\(Self.short(current.summary)) · \(Self.minutes(current.end.timeIntervalSince(now))) left" }
        return ""
    }

    /// The meeting Join and `⌘J` open: the current one with a link, else the next.
    public var joinTarget: CalendarItem? { [current, next].compactMap { $0 }.first { $0.joinURL != nil } }

    /// The meeting the in-app banner names (spec "Join from anywhere"): one with a link, from a minute before its start
    /// until two minutes after it. The earliest when two start together.
    public func soon(at now: Date) -> CalendarItem? {
        (today + tomorrow).first { $0.joinURL != nil && now >= $0.start.addingTimeInterval(-60) && now < $0.start.addingTimeInterval(120) }
    }

    /// Lead time before start for the mobile calendar's top Join strip (5 minutes).
    public static let stripLead: TimeInterval = 5 * 60

    /// The meeting the mobile calendar's top strip shows: one starting within `lead` seconds (5 minutes by default),
    /// or one currently under way (a meeting with a join link stays while under way; an event without a link stays
    /// for `lead` after start so multi-hour blocks don't pin the strip all day). When back-to-back, an upcoming
    /// meeting within `lead` takes over.
    public func upcomingStrip(at now: Date, lead: TimeInterval = Self.stripLead) -> CalendarItem? {
        if let next, next.start.timeIntervalSince(now) <= lead { return next }
        if let current, current.joinURL != nil || now.timeIntervalSince(current.start) <= lead { return current }
        return nil
    }

    public static func minutes(_ seconds: TimeInterval) -> String {
        let m = Int((seconds / 60).rounded(.up))
        return m < 60 ? "\(m)m" : "\(m / 60)h \(m % 60)m"
    }
}
