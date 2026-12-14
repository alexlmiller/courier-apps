import Foundation
import GRDB

/// Event search from the command menu ([spec › Command menu and search](../../../docs/mockups/calendar/spec.md#command-menu-and-search-mac-and-iphone)):
/// words match titles, places, guests and notes across every stored calendar, subscribed ones included. Filters mirror
/// mail search: `with:priya`, `at:sightglass`, `cal:work`, `before:` and `after:` with date words ("before:jan 5").
public struct EventQuery: Sendable, Equatable {
    public var words: [String] = []
    public var with: [String] = []
    public var at: [String] = []
    public var cal: [String] = []
    /// Starts before this day begins.
    public var before: Date?
    /// Starts on or after this day.
    public var after: Date?

    public var isEmpty: Bool { words.isEmpty && with.isEmpty && at.isEmpty && cal.isEmpty && before == nil && after == nil }

    /// A date filter's value runs to the next filter, so "before:jan 5" reads whole; `with:`, `at:` and `cal:` take one word.
    public static func parse(_ text: String, now: Date = Date(), calendar: Calendar = .current) -> EventQuery {
        var q = EventQuery()
        var key: String?, value: [String] = []
        func flush() {
            let v = value.joined(separator: " ")
            defer { key = nil; value = [] }
            guard let k = key else { q.words += value; return }
            guard !v.isEmpty else { return }
            switch k {
            case "with": q.with.append(v)
            case "at": q.at.append(v)
            case "cal": q.cal.append(v)
            case "before": q.before = TimeText.day(v, now: now, calendar: calendar)
            case "after": q.after = TimeText.day(v, now: now, calendar: calendar)
            default: break
            }
        }
        for word in text.split(whereSeparator: \.isWhitespace).map(String.init) {
            if let colon = word.firstIndex(of: ":"), ["with", "at", "cal", "before", "after"].contains(word[..<colon].lowercased()) {
                flush()
                key = word[..<colon].lowercased()
                let rest = String(word[word.index(after: colon)...])
                if !rest.isEmpty { value = [rest] }
            } else if key != nil, ["with", "at", "cal"].contains(key!) && !value.isEmpty {
                // A person, place or calendar is one word unless quoted by the next filter: "with:priya lunch" finds lunches.
                flush()
                value = [word]
            } else {
                value.append(word)
            }
        }
        flush()
        return q
    }
}

extension Database {
    /// One result per event (a series shows its next occurrence, else its last): upcoming first by start, then past,
    /// newest first.
    public func searchEvents(_ q: EventQuery, now: Date = Date(), limit: Int = 8) throws -> [CalendarItem] {
        guard !q.isEmpty else { return [] }
        func like(_ s: String) -> String {
            "%" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
        }
        var clauses: [String] = [], args: [DatabaseValueConvertible] = []
        for w in q.words {
            clauses.append("(o.summary LIKE ? ESCAPE '\\' OR o.location LIKE ? ESCAPE '\\' OR e.ics LIKE ? ESCAPE '\\')")
            args += [like(w), like(w), like(w)]
        }
        for p in q.with {
            // Guests and the organizer: their lines in the stored iCalendar.
            clauses.append("(e.ics LIKE ? ESCAPE '\\' OR o.summary LIKE ? ESCAPE '\\')")
            args += [like(p), like(p)]
        }
        for p in q.at { clauses.append("o.location LIKE ? ESCAPE '\\'"); args.append(like(p)) }
        for c in q.cal { clauses.append("c.name LIKE ? ESCAPE '\\'"); args.append(like(c)) }
        if let b = q.before { clauses.append("o.start < ?"); args.append(b.timeIntervalSince1970) }
        if let a = q.after { clauses.append("o.start >= ?"); args.append(a.timeIntervalSince1970) }
        let t = now.timeIntervalSince1970
        args += [t, t]
        let rows = try Row.fetchAll(self, sql: """
            SELECT o.*, c.name AS calendar_name, c.color, e.ics FROM occurrence o
            JOIN calendar c ON c.href = o.calendar_href
            JOIN event e ON e.href = o.event_href
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY o.end < ?, CASE WHEN o.end >= ? THEN o.start END, o.start DESC, c.read_only, c.position
            LIMIT 500
            """, arguments: StatementArguments(args))
        var seen = Set<String>(), out: [CalendarItem] = []
        for r in rows {
            let uid: String = r["uid"]
            guard !seen.contains(uid) else { continue }
            // The iCalendar text also holds property names and zones: a word found only there must be in the guests
            // or the notes.
            let summary: String = r["summary"], location: String = (r["location"] as String?) ?? ""
            let needs = q.words.filter { !summary.localizedCaseInsensitiveContains($0) && !location.localizedCaseInsensitiveContains($0) }
                + q.with.filter { !summary.localizedCaseInsensitiveContains($0) }
            if !needs.isEmpty {
                let e = ICal.events(r["ics"]).first { $0.uid == uid }
                let people = (e?.attendees.flatMap { [$0.name ?? "", $0.email] } ?? []) + [e?.organizer ?? ""]
                let words = q.words.filter { needs.contains($0) }, guests = q.with.filter { needs.contains($0) }
                let ok = words.allSatisfy { w in (e?.description ?? "").localizedCaseInsensitiveContains(w) || people.contains { $0.localizedCaseInsensitiveContains(w) } }
                    && guests.allSatisfy { g in people.contains { $0.localizedCaseInsensitiveContains(g) } }
                guard ok else { continue }
            }
            seen.insert(uid)
            out.append(CalendarItem(eventHref: r["event_href"], recurrenceId: r["recurrence_id"], calendarHref: r["calendar_href"],
                                    calendarName: r["calendar_name"], color: r["color"], uid: uid,
                                    start: Date(timeIntervalSince1970: r["start"]), end: Date(timeIntervalSince1970: r["end"]),
                                    allDay: r["all_day"], summary: r["summary"], location: r["location"], status: r["status"],
                                    joinURL: (r["join_url"] as String?).flatMap(URL.init(string:)), myPartstat: r["my_partstat"]))
            if out.count == limit { break }
        }
        return out
    }
}
