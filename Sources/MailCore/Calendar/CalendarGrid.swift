import Foundation

// The full calendar's arithmetic: which days a view shows, and where each event sits on the grid. Ported from the work
// app (`Sources/CalendarModel.swift`: `CalendarSpan`, `CalendarGrid`; `Sources/Calendar.swift`:
// `clockHours`; `Sources/CalendarFull.swift`: `MiniMonth`) and adapted to `CalendarItem`. No UI here: the Mac and
// iPhone views draw what these return.

/// The days a view shows: 1 to 14 from `start`.
public struct CalendarSpan: Equatable, Sendable {
    public static let maxDays = 14
    public let start: Date
    public let days: Int

    public init(start: Date, days: Int, calendar cal: Calendar = .current) {
        self.days = min(max(days, 1), CalendarSpan.maxDays)
        self.start = cal.startOfDay(for: start)
    }

    /// The span of `days` that shows `anchor` (spec "Weeks"): 7 days from the week's Sunday, 5 from its Monday (Monday
    /// to Friday), any other count from `anchor`'s day.
    public static func showing(_ anchor: Date, days: Int, calendar cal: Calendar = .current) -> CalendarSpan {
        let n = min(max(days, 1), maxDays), day = cal.startOfDay(for: anchor)
        guard n == 7 || n == 5 else { return CalendarSpan(start: day, days: n, calendar: cal) }
        let sunday = cal.date(byAdding: .day, value: -(cal.component(.weekday, from: day) - 1), to: day) ?? day
        // A Sunday or Saturday anchor shows the coming work week (a Saturday's is the next one's).
        if n == 5 {
            let weekday = cal.component(.weekday, from: day)
            let monday = cal.date(byAdding: .day, value: weekday == 7 ? 8 : 1, to: sunday) ?? day
            return CalendarSpan(start: monday, days: 5, calendar: cal)
        }
        return CalendarSpan(start: sunday, days: 7, calendar: cal)
    }

    /// The first moment of each column (calendar days: a day the clocks change is still one column).
    public func dayStarts(_ cal: Calendar = .current) -> [Date] { (0..<days).compactMap { cal.date(byAdding: .day, value: $0, to: start) } }
    public func end(_ cal: Calendar = .current) -> Date { cal.date(byAdding: .day, value: days, to: start) ?? start.addingTimeInterval(Double(days) * 86_400) }
    public func contains(_ date: Date, _ cal: Calendar = .current) -> Bool { date >= start && date < end(cal) }

    /// The next (`n` > 0) or previous span. A week or work week moves by a week, so 5 days stay Monday to Friday.
    public func shifted(_ n: Int, _ cal: Calendar = .current) -> CalendarSpan { moved(days: n * (days == 5 ? 7 : days), cal) }
    /// By whole days.
    public func moved(days n: Int, _ cal: Calendar = .current) -> CalendarSpan {
        CalendarSpan(start: cal.date(byAdding: .day, value: n, to: start) ?? start, days: days, calendar: cal)
    }

    /// The spans a slide from this span to `target` passes, both ends included, in date order (design.md "Calendar on
    /// the iPhone"). A span that overlaps `target` is left out. Past `limit` spans between, only the two ends.
    public func passing(to target: CalendarSpan, limit: Int = 10, _ cal: Calendar = .current) -> [CalendarSpan] {
        guard target.start != start else { return [self] }
        let forward = target.start > start
        var run = [self], s = shifted(forward ? 1 : -1, cal)
        while forward ? s.end(cal) <= target.start : s.start >= target.end(cal) {
            guard run.count <= limit else { run = [self]; break }
            run.append(s)
            s = s.shifted(forward ? 1 : -1, cal)
        }
        run.append(target)
        return forward ? run : run.reversed()
    }

    /// Another number of days, built around today while today is on screen, else around the first day shown.
    public func resized(_ n: Int, today: Date = Date(), _ cal: Calendar = .current) -> CalendarSpan {
        CalendarSpan.showing(contains(today, cal) ? today : start, days: n, calendar: cal)
    }

    /// The same span when `day` is on screen, else the span of as many days that shows it.
    public func bringing(_ day: Date, _ cal: Calendar = .current) -> CalendarSpan {
        contains(day, cal) ? self : CalendarSpan.showing(day, days: days, calendar: cal)
    }

    /// "December 6 – 12", "Nov 29 – Dec 5", "Dec 27, 2026 – Jan 2, 2027"; one day: "Tuesday, December 8".
    public func title(now: Date = Date(), _ cal: Calendar = .current) -> String {
        let last = cal.date(byAdding: .day, value: days - 1, to: start) ?? start
        let thisYear = cal.component(.year, from: start) == cal.component(.year, from: now) && cal.component(.year, from: last) == cal.component(.year, from: now)
        if days == 1 {
            let f = DateFormatter()
            f.calendar = cal; f.timeZone = cal.timeZone; f.locale = cal.locale ?? .current
            f.setLocalizedDateFormatFromTemplate(thisYear ? "EEEEMMMMd" : "EEEEMMMMdyyyy")
            return f.string(from: start)
        }
        let f = DateIntervalFormatter()
        f.calendar = cal; f.timeZone = cal.timeZone; f.locale = cal.locale ?? .current
        f.dateTemplate = thisYear ? "MMMMd" : "MMMdyyyy"
        return f.string(from: start, to: last)
    }

    /// The ISO week number of the span's first day ("Week 50").
    public func week(_ cal: Calendar = .current) -> Int {
        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = cal.timeZone
        // A week from Sunday is numbered by its Monday, as the mockups do.
        let day = cal.component(.weekday, from: start) == 1 ? (cal.date(byAdding: .day, value: 1, to: start) ?? start) : start
        return iso.component(.weekOfYear, from: day)
    }
}

/// One event to draw, and the other calendars it is also on (spec "One event on several calendars").
public struct GridEvent: Equatable, Sendable, Identifiable {
    public var item: CalendarItem
    /// The other copies' calendar hrefs, in sidebar order.
    public var also: [String] = []
    public var id: String { item.id }
    public init(item: CalendarItem, also: [String] = []) { self.item = item; self.also = also }
}

public enum CalendarGrid {
    /// One meeting on several calendars draws once. Copies are the server's "Copies of one meeting" (cf-mail-server
    /// `docs/extensions/calendar.md`): occurrences that start together and share a UID, or are a sync rule's copy and
    /// its source, or on different calendars end together too, neither cancelled, with equal titles, or one title
    /// inside the other and a person in common (`sameMeeting`). The one drawn, which edits and replies act on, is the
    /// original over a sync rule's copy, then one on a calendar not in `readOnly`, then the one with more detail, then
    /// the calendar first in `order` (sidebar order).
    public static func merge(_ items: [CalendarItem], calendars: [CalendarInfo], hidden: Set<String> = [],
                             showHiddenCopies: Bool = false) -> [GridEvent] {
        let visible = visibleItems(items, hidden: hidden, showHiddenCopies: showHiddenCopies)
        return merge(visible, order: calendars.map(\.href), readOnly: Set(calendars.filter(\.readOnly).map(\.href)))
    }

    private struct Occurrence: Hashable {
        let start: Date
        let uid: String
    }

    /// Filter before choosing the representative. Only suppress a mirror if its actual source occurrence
    /// is known to be hidden. An independent invite, or a mirror whose source isn't synced, stays visible.
    static func visibleItems(_ items: [CalendarItem], hidden: Set<String>, showHiddenCopies: Bool) -> [CalendarItem] {
        guard !hidden.isEmpty else { return items }
        let visible = items.filter { !hidden.contains($0.calendarHref) }
        guard !showHiddenCopies else { return visible }
        var suppressed = Set(items.lazy.filter { hidden.contains($0.calendarHref) && $0.copyOf == nil }
            .map { Occurrence(start: $0.start, uid: $0.uid) })
        for i in visible where i.copyOf == nil { suppressed.remove(Occurrence(start: i.start, uid: i.uid)) }
        return visible.filter { i in
            guard let uid = i.copyOf else { return true }
            return !suppressed.contains(Occurrence(start: i.start, uid: uid))
        }
    }

    public static func merge(_ items: [CalendarItem], order: [String], readOnly: Set<String> = []) -> [GridEvent] {
        let rank = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
        func rankOf(_ i: CalendarItem) -> Int { rank[i.calendarHref] ?? order.count }
        // Resolve explicit identities first. Two rules can put different UIDs for the same source on
        // one destination. Their position relative to the source in SQL's result must not matter.
        var identities: [Occurrence: Int] = [:]
        var families: [[CalendarItem]] = []
        for i in items {
            let key = Occurrence(start: i.start, uid: i.copyOf ?? i.uid)
            if let index = identities[key] {
                families[index].append(i)
            } else {
                if !key.uid.isEmpty { identities[key] = families.count }
                families.append([i])
            }
        }
        // Title matching is only evidence across calendars. In particular two unrelated "Busy" mirrors
        // of different source UIDs must not tie two real meetings together.
        var groups: [[CalendarItem]] = []
        var byStart: [Date: [Int]] = [:]
        for family in families {
            let start = family[0].start
            let originals = family.filter { $0.copyOf == nil }
            if let g = byStart[start]?.first(where: { index in
                let other = groups[index].filter { $0.copyOf == nil }
                guard !originals.contains(where: { a in other.contains { $0.calendarHref == a.calendarHref } }) else { return false }
                return originals.contains { a in other.contains { sameMeeting(a, $0) } }
            }) {
                groups[g].append(contentsOf: family)
            } else {
                if !originals.isEmpty { byStart[start, default: []].append(groups.count) }
                groups.append(family)
            }
        }
        return groups.map { group in
            func key(_ i: CalendarItem) -> (Int, Int, Int, Int, String, String) {
                (i.copyOf == nil ? 0 : 1, readOnly.contains(i.calendarHref) ? 1 : 0, -i.detail, rankOf(i), i.calendarHref, i.id)
            }
            let g = group.sorted { key($0) < key($1) }
            var seen: Set<String> = [g[0].calendarHref]
            let also = g.dropFirst().map(\.calendarHref).filter { seen.insert($0).inserted }
            return GridEvent(item: g[0], also: also)
        }
    }

    /// Two occurrences that start together are one meeting (cf-mail-server `src/dav/dedup.ts` `sameMeeting`).
    public static func sameMeeting(_ a: CalendarItem, _ b: CalendarItem) -> Bool {
        guard a.start == b.start else { return false }
        if !a.uid.isEmpty, a.uid == b.uid { return true }
        // A sync rule's copy is its source's meeting, whatever its title says.
        if let s = a.copyOf, s == b.uid || s == b.copyOf { return true }
        if let s = b.copyOf, s == a.uid { return true }
        guard !a.cancelled, !b.cancelled, a.end == b.end else { return false }
        let x = normalTitle(a.summary), y = normalTitle(b.summary)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        guard x.contains(y) || y.contains(x) else { return false }
        return !a.people.isDisjoint(with: b.people)
    }

    /// A title as compared: case, spacing and the prefixes mail and invitations add don't count.
    static func normalTitle(_ s: String) -> String {
        var t = s.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while let r = t.range(of: #"^(re|fwd?|invitation|updated invitation)\s*:\s*"#, options: .regularExpression) {
            t.removeSubrange(r)
        }
        return t
    }

    /// The event after (or, `step` < 0, before) the one selected, in time order, stopping at the ends; with none
    /// selected, the first that has not ended yet (or the last that has begun), else the first (or the last).
    public static func neighbor(of id: String?, in items: [GridEvent], by step: Int, now: Date = Date()) -> GridEvent? {
        let ordered = items.sorted { ($0.item.start, $0.item.calendarHref, $0.id) < ($1.item.start, $1.item.calendarHref, $1.id) }
        guard !ordered.isEmpty else { return nil }
        if let id, let i = ordered.firstIndex(where: { $0.id == id }) {
            let j = i + (step > 0 ? 1 : -1)
            return ordered.indices.contains(j) ? ordered[j] : ordered[i]
        }
        if step > 0 { return ordered.first { $0.item.end > now } ?? ordered.first }
        return ordered.last { $0.item.start < now } ?? ordered.last
    }

    /// The next meeting: the first timed event not yet begun, not cancelled or declined (spec "Shared rules").
    public static func next(in items: [GridEvent], now: Date = Date()) -> GridEvent? {
        items.filter { !isBanner($0.item) && $0.item.start > now && !$0.item.cancelled && !$0.item.declined }
            .min { ($0.item.start, $0.id) < ($1.item.start, $1.id) }
    }

    public struct Block: Equatable, Sendable, Identifiable {
        public let item: GridEvent
        public let day: Int
        /// Hours from the day's start by the clock, 0 to 24.
        public let top: Double, bottom: Double
        /// Side by side within the overlapping events of its day.
        public let column: Int, columns: Int
        /// It began the day before, or goes on into the next day.
        public let fromBefore: Bool, untilAfter: Bool
        /// An edge overlap drawn as a seam on the phone. The event times are unchanged.
        public internal(set) var overlapMinutes = 0
        public var id: String { item.id + "\u{1}\(day)" }
    }
    public struct Banner: Equatable, Sendable, Identifiable {
        public let item: GridEvent
        /// The columns it covers, both included.
        public let first: Int, last: Int
        public let lane: Int
        public let fromBefore: Bool, untilAfter: Bool
        public var id: String { item.id }
    }
    public struct Layout: Equatable, Sendable {
        public var blocks: [Block] = []
        public var banners: [Banner] = []
        public var lanes = 0
        /// Per column, banners after the first lane on the phone or the first three on the Mac.
        public var more: [Int: Int] = [:]
        public init() {}
    }
    public static let shownLanes = 3
    /// The least a block is drawn (a quarter of an hour): a short meeting keeps a readable line.
    public static let minHours = 0.25

    /// In the all-day row: all-day events, and timed ones of 24 hours or more.
    public static func isBanner(_ e: CalendarItem) -> Bool { e.allDay || e.end.timeIntervalSince(e.start) >= 86_400 }

    /// Hours of `d` from the start of `day` by the wall clock, 0 to 24.
    public static func clockHours(_ d: Date, on day: Date, calendar cal: Calendar = .current) -> Double {
        let start = cal.startOfDay(for: day)
        if d <= start { return 0 }
        if d >= cal.date(byAdding: .day, value: 1, to: start)! { return 24 }
        let c = cal.dateComponents([.hour, .minute], from: d)
        return Double(c.hour ?? 0) + Double(c.minute ?? 0) / 60
    }

    /// `days`: the start of each column, in order. `order`: calendar hrefs, the first one's events leftmost when
    /// overlapping events start together.
    public static func layout(_ items: [GridEvent], days: [Date], calendar cal: Calendar = .current, order: [String] = [],
                              compact: Bool = false) -> Layout {
        var out = Layout()
        guard let first = days.first, let last = days.last, let viewEnd = cal.date(byAdding: .day, value: 1, to: last) else { return out }
        let rank = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
        func rankOf(_ g: GridEvent) -> Int { rank[g.item.calendarHref] ?? order.count }

        // Timed events, cut at midnight into each day they touch.
        struct Segment {
            let item: GridEvent
            var top: Double, bottom: Double
            let fromBefore: Bool, untilAfter: Bool
            let rank: Int
            var overlapMinutes = 0
        }
        var perDay = Array(repeating: [Segment](), count: days.count)
        let nexts = days.map { cal.date(byAdding: .day, value: 1, to: $0) ?? $0.addingTimeInterval(86_400) }
        for item in items where !isBanner(item.item) {
            let e = item.item, end = max(e.end, e.start)   // an end before the start: drawn at the start
            guard e.start < viewEnd, end > first || (e.start == end && e.start >= first) else { continue }
            for (i, day) in days.enumerated() {
                let next = nexts[i]
                let touches = e.start < next && (end > day || (e.start == end && e.start >= day))
                guard touches else { continue }
                let from = max(e.start, day), to = min(end, next)
                var top = clockHours(from, on: day, calendar: cal)
                var bottom = clockHours(to, on: day, calendar: cal)
                // The night the clocks go back an hour's clock times come twice: elapsed time gives the height then.
                if bottom <= top { bottom = top + to.timeIntervalSince(from) / 3600 }
                bottom = max(bottom, top + (compact ? 1.0 / 60 : minHours))
                if bottom > 24 { top = max(0, 24 - (bottom - top)); bottom = 24 }
                perDay[i].append(Segment(item: item, top: top, bottom: bottom, fromBefore: e.start < day, untilAfter: end > next, rank: rankOf(item)))
            }
        }
        for (i, segments) in perDay.enumerated() {
            var sorted = segments.sorted { ($0.top, -$0.bottom, $0.rank, $0.item.id) < ($1.top, -$1.bottom, $1.rank, $1.item.id) }
            if compact {
                // On a small screen a one- or two-minute collision shouldn't halve both titles' width.
                for j in sorted.indices.dropFirst() {
                    let a = sorted[j - 1], b = sorted[j]
                    let overlap = (a.bottom - b.top) * 60
                    guard overlap > 0.001, overlap <= 2.001, a.bottom - a.top >= minHours, b.bottom - b.top >= minHours else { continue }
                    let seam = (a.bottom + b.top) / 2
                    sorted[j - 1].bottom = seam
                    sorted[j].top = seam
                    sorted[j].overlapMinutes = Int(overlap.rounded())
                }
            }
            var cluster: [Segment] = [], clusterEnd = -1.0
            func flush() {
                var ends: [Double] = [], placed: [(Segment, Int)] = []
                for s in cluster {
                    if let c = ends.firstIndex(where: { $0 <= s.top + 1e-9 }) { ends[c] = s.bottom; placed.append((s, c)) }
                    else { ends.append(s.bottom); placed.append((s, ends.count - 1)) }
                }
                for (s, c) in placed {
                    out.blocks.append(Block(item: s.item, day: i, top: s.top, bottom: s.bottom, column: c, columns: max(ends.count, 1),
                                            fromBefore: s.fromBefore, untilAfter: s.untilAfter, overlapMinutes: s.overlapMinutes))
                }
                cluster = []
            }
            for s in sorted {
                if s.top >= clusterEnd - 1e-9 { flush(); clusterEnd = -1 }
                cluster.append(s)
                clusterEnd = max(clusterEnd, s.bottom)
            }
            flush()
        }

        // All-day and long events: the days they cover (an all-day event's end is the day after its last), in lanes.
        struct Span { let item: GridEvent; let first: Int; let last: Int; let fromBefore: Bool; let untilAfter: Bool; let rank: Int }
        var spans: [Span] = []
        for item in items where isBanner(item.item) {
            let e = item.item
            let startDay = cal.startOfDay(for: e.start)
            let lastDay = max(e.allDay ? (cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: e.end)) ?? startDay) : cal.startOfDay(for: e.end.addingTimeInterval(-1)), startDay)
            guard startDay < viewEnd, lastDay >= first, let a = days.firstIndex(where: { $0 >= startDay }), let b = days.lastIndex(where: { $0 <= lastDay }), a <= b else { continue }
            spans.append(Span(item: item, first: a, last: b, fromBefore: startDay < days[a], untilAfter: lastDay > days[b], rank: rankOf(item)))
        }
        spans.sort { ($0.first, $0.first - $0.last, $0.rank, $0.item.id) < ($1.first, $1.first - $1.last, $1.rank, $1.item.id) }
        var laneEnds: [Int] = []
        for s in spans {
            let lane: Int
            if let l = laneEnds.firstIndex(where: { $0 < s.first }) { laneEnds[l] = s.last; lane = l } else { laneEnds.append(s.last); lane = laneEnds.count - 1 }
            out.banners.append(Banner(item: s.item, first: s.first, last: s.last, lane: lane, fromBefore: s.fromBefore, untilAfter: s.untilAfter))
            if lane >= (compact ? 1 : shownLanes) { for d in s.first...s.last { out.more[d, default: 0] += 1 } }
        }
        out.lanes = laneEnds.count
        return out
    }

    /// The hours of each column shaded as outside work (`CalendarSettings.workingHours`); a day off is shaded whole.
    public static func offHours(_ days: [Date], calendar cal: Calendar = .current, settings: CalendarSettings = .standard) -> [[Range<Double>]] {
        days.map { d in
            guard let w = settings.hours(on: d, calendar: cal), !w.isEmpty else { return [0..<24] }
            return [0..<w.lowerBound, w.upperBound..<24].filter { !$0.isEmpty }
        }
    }

    /// Where the grid opens (spec "Opens where it matters"): an hour before now on today, else the start of work.
    public static func openingHour(_ days: [Date], now: Date, calendar cal: Calendar = .current, settings: CalendarSettings = .standard) -> Double {
        if days.contains(where: { cal.isDate($0, inSameDayAs: now) }) { return max(0, clockHours(now, on: now, calendar: cal) - 1) }
        let starts = days.compactMap { settings.hours(on: $0, calendar: cal)?.lowerBound }
        return max(0, starts.min() ?? 9)
    }
}

/// The sidebar's month (spec "Weeks": rows start on Sunday).
public enum MiniMonth {
    /// Six rows of seven days: from the Sunday on or before the 1st of `month`'s month.
    public static func days(_ month: Date, _ cal: Calendar = .current) -> [Date] {
        let first = cal.date(from: cal.dateComponents([.year, .month], from: month)) ?? cal.startOfDay(for: month)
        let back = cal.component(.weekday, from: first) - 1
        let start = cal.date(byAdding: .day, value: -back, to: first) ?? first
        return (0..<42).compactMap { cal.date(byAdding: .day, value: $0, to: start) }
    }

    /// Rows that hold a day of the month: five or six.
    public static func rows(_ month: Date, _ cal: Calendar = .current) -> [[Date]] {
        let all = days(month, cal), m = cal.component(.month, from: month)
        return stride(from: 0, to: all.count, by: 7).map { Array(all[$0..<$0 + 7]) }.filter { $0.contains { cal.component(.month, from: $0) == m } }
    }

    /// One letter per weekday from Sunday ("S", "M", "T", ...).
    public static func weekdays(_ cal: Calendar = .current) -> [String] { cal.veryShortStandaloneWeekdaySymbols }

    /// The span a drag across the month shows: the days between the two, both included, up to 14.
    public static func span(from a: Date, to b: Date, _ cal: Calendar = .current) -> CalendarSpan {
        let a = cal.startOfDay(for: a), b = cal.startOfDay(for: b)
        let n = min((cal.dateComponents([.day], from: min(a, b), to: max(a, b)).day ?? 0) + 1, CalendarSpan.maxDays)
        // Dragged back from `a`: the band ends at `a` and reaches back as far as it can.
        let start = a <= b ? a : (cal.date(byAdding: .day, value: -(n - 1), to: a) ?? b)
        return CalendarSpan(start: start, days: n, calendar: cal)
    }
}
