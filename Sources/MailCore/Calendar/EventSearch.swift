import Foundation
import GRDB

/// Event search from the command menu ([spec › Command menu and search](../../../docs/mockups/calendar/spec.md#command-menu-and-search-mac-and-iphone)):
/// words match titles, places, guests and notes across visible stored calendars. Filters mirror mail search:
/// `with:priya`, `at:"Sightglass Coffee"`, `cal:work`, `before:` and `after:` with date words ("before:jan 5"),
/// negation with `-` (`-standup`, `-at:zoom`), and Gmail-only mail operators (`from:`, `is:`, `has:`, etc.) ignored.
public struct EventQuery: Sendable, Equatable {
    public var words: [String] = []
    public var with: [String] = []
    public var at: [String] = []
    public var cal: [String] = []
    public var excludedWords: [String] = []
    public var excludedWith: [String] = []
    public var excludedAt: [String] = []
    public var excludedCal: [String] = []
    /// Starts before this day begins.
    public var before: Date?
    /// Starts on or after this day.
    public var after: Date?

    public var isEmpty: Bool {
        words.isEmpty && with.isEmpty && at.isEmpty && cal.isEmpty
            && excludedWords.isEmpty && excludedWith.isEmpty && excludedAt.isEmpty && excludedCal.isEmpty
            && before == nil && after == nil
    }

    private static let eventKeys: Set<String> = ["with", "at", "cal", "before", "after"]
    private static let mailOnlyKeys: Set<String> = [
        "from", "to", "cc", "bcc", "subject", "is", "has", "in", "label", "filename",
        "larger", "smaller", "older", "newer", "older_than", "newer_than", "list",
    ]

    private struct RawToken {
        var negated: Bool
        var key: String?
        var value: String
        var quoted: Bool
    }

    private static func tokenize(_ text: String) -> [RawToken] {
        var out: [RawToken] = []
        let chars = Array(text)
        var i = 0

        func readQuoted() -> String {
            var v = ""
            while i < chars.count, chars[i] != "\"" {
                v.append(chars[i])
                i += 1
            }
            if i < chars.count { i += 1 }
            return v.trimmingCharacters(in: .whitespaces)
        }

        while i < chars.count {
            while i < chars.count, chars[i].isWhitespace { i += 1 }
            guard i < chars.count else { break }

            var negated = false
            if chars[i] == "-", i + 1 < chars.count, !chars[i + 1].isWhitespace {
                negated = true
                i += 1
            }

            if chars[i] == "\"" {
                i += 1
                let phrase = readQuoted()
                if !phrase.isEmpty { out.append(RawToken(negated: negated, key: nil, value: phrase, quoted: true)) }
                continue
            }

            var word = ""
            while i < chars.count, !chars[i].isWhitespace, chars[i] != "\"" {
                word.append(chars[i])
                i += 1
            }
            guard !word.isEmpty else { continue }

            if let colon = word.firstIndex(of: ":") {
                let k = word[..<colon].lowercased()
                if eventKeys.contains(k) || mailOnlyKeys.contains(k) {
                    var val = String(word[word.index(after: colon)...])
                    var quoted = false
                    if val.isEmpty, i < chars.count, chars[i] == "\"" {
                        i += 1
                        val = readQuoted()
                        quoted = true
                    }
                    out.append(RawToken(negated: negated, key: k, value: val, quoted: quoted))
                    continue
                }
            }
            out.append(RawToken(negated: negated, key: nil, value: word, quoted: false))
        }
        return out
    }

    /// A date filter's unquoted value runs to the next filter, so "before:jan 5" reads whole; `with:`, `at:` and
    /// `cal:` take one word or a quoted phrase (`at:"Sightglass Coffee"`). Gmail-only mail operators are ignored.
    public static func parse(_ text: String, now: Date = Date(), calendar: Calendar = .current) -> EventQuery {
        var q = EventQuery()
        let tokens = tokenize(text)
        var i = 0
        while i < tokens.count {
            let t = tokens[i]
            i += 1
            if let k = t.key {
                if mailOnlyKeys.contains(k) { continue }
                switch k {
                case "with":
                    guard !t.value.isEmpty else { continue }
                    if t.negated { q.excludedWith.append(t.value) } else { q.with.append(t.value) }
                case "at":
                    guard !t.value.isEmpty else { continue }
                    if t.negated { q.excludedAt.append(t.value) } else { q.at.append(t.value) }
                case "cal":
                    guard !t.value.isEmpty else { continue }
                    if t.negated { q.excludedCal.append(t.value) } else { q.cal.append(t.value) }
                case "before", "after":
                    guard !t.negated else { continue }
                    var parts = t.value.isEmpty ? [] : [t.value]
                    if !t.quoted {
                        while i < tokens.count, tokens[i].key == nil, !tokens[i].negated, !tokens[i].quoted {
                            parts.append(tokens[i].value)
                            i += 1
                        }
                    }
                    let joined = parts.joined(separator: " ")
                    guard !joined.isEmpty, let date = TimeText.day(joined, now: now, calendar: calendar) else { continue }
                    if k == "before" { q.before = date } else { q.after = date }
                default: break
                }
            } else {
                guard !t.value.isEmpty else { continue }
                if t.negated { q.excludedWords.append(t.value) } else { q.words.append(t.value) }
            }
        }
        return q
    }
}

extension Database {
    /// One result per event (a series shows its next occurrence, else its last): upcoming first by start, then past,
    /// newest first. Respects `hidden` calendars and deduplicates `copyOf` sync-rule mirrors.
    public func searchEvents(_ q: EventQuery, now: Date = Date(), limit: Int = 8, hidden: Set<String> = []) throws -> [CalendarItem] {
        guard !q.isEmpty else { return [] }
        let cals = try calendars()
        let calRank = Dictionary(cals.enumerated().map { ($0.element.href, $0.offset) }, uniquingKeysWith: { a, _ in a })
        let readOnlyCals = Set(cals.filter(\.readOnly).map(\.href))

        func like(_ s: String) -> String {
            "%" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
        }
        var clauses: [String] = ["1 = 1"], args: [DatabaseValueConvertible] = []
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
        for p in q.excludedAt { clauses.append("(o.location IS NULL OR o.location NOT LIKE ? ESCAPE '\\')"); args.append(like(p)) }
        for c in q.excludedCal { clauses.append("c.name NOT LIKE ? ESCAPE '\\'"); args.append(like(c)) }
        if let b = q.before { clauses.append("o.start < ?"); args.append(b.timeIntervalSince1970) }
        if let a = q.after { clauses.append("o.start >= ?"); args.append(a.timeIntervalSince1970) }
        let t = now.timeIntervalSince1970
        args += [t, t]
        let rows = try Row.fetchAll(self, sql: """
            SELECT o.*, c.name AS calendar_name, c.color, e.ics, e.working_location FROM occurrence o
            JOIN calendar c ON c.href = o.calendar_href
            JOIN event e ON e.href = o.event_href
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY o.end < ?, CASE WHEN o.end >= ? THEN o.start END, o.start DESC,
                     CASE WHEN o.copy_of IS NULL THEN 0 ELSE 1 END, c.read_only, o.detail DESC, c.position
            LIMIT 500
            """, arguments: StatementArguments(args))

        // Identify hidden source occurrences so sync-rule mirrors of hidden calendars are also suppressed.
        var suppressedSources = Set<String>()
        if !hidden.isEmpty {
            let hiddenList = Array(hidden)
            let marks = databaseQuestionMarks(count: hiddenList.count)
            let hiddenUids = try String.fetchAll(self, sql: """
                SELECT DISTINCT uid FROM occurrence WHERE copy_of IS NULL AND calendar_href IN (\(marks))
                """, arguments: StatementArguments(hiddenList))
            suppressedSources = Set(hiddenUids)
            let visibleUids = try String.fetchAll(self, sql: """
                SELECT DISTINCT uid FROM occurrence WHERE copy_of IS NULL AND calendar_href NOT IN (\(marks))
                """, arguments: StatementArguments(hiddenList))
            suppressedSources.subtract(visibleUids)
        }

        struct Candidate {
            var item: CalendarItem
            var orderIndex: Int
        }
        var bestByCanonical: [String: Candidate] = [:]
        var canonicalOrder: [String] = []

        func prefers(_ a: CalendarItem, over b: CalendarItem) -> Bool {
            let aCopy = a.copyOf != nil, bCopy = b.copyOf != nil
            if aCopy != bCopy { return !aCopy }
            let aRO = readOnlyCals.contains(a.calendarHref), bRO = readOnlyCals.contains(b.calendarHref)
            if aRO != bRO { return !aRO }
            if a.detail != b.detail { return a.detail > b.detail }
            return (calRank[a.calendarHref] ?? cals.count) < (calRank[b.calendarHref] ?? cals.count)
        }

        for (idx, r) in rows.enumerated() {
            let calHref: String = r["calendar_href"]
            if hidden.contains(calHref) { continue }
            let uid: String = r["uid"]
            let copyOf: String? = r["copy_of"]
            if let copyOf, suppressedSources.contains(copyOf) { continue }
            let canonical = copyOf ?? uid

            let summary: String = r["summary"], location: String = (r["location"] as String?) ?? ""
            let needsPositive = q.words.filter { !summary.localizedCaseInsensitiveContains($0) && !location.localizedCaseInsensitiveContains($0) }
                + q.with.filter { !summary.localizedCaseInsensitiveContains($0) }
            let hasExclusions = !q.excludedWords.isEmpty || !q.excludedWith.isEmpty
            if !needsPositive.isEmpty || hasExclusions {
                let e = ICal.events(r["ics"]).first { $0.uid == uid }
                let description = e?.description ?? ""
                let people = (e?.attendees.flatMap { [$0.name ?? "", $0.email] } ?? []) + [e?.organizer ?? ""]
                if !needsPositive.isEmpty {
                    let words = q.words.filter { needsPositive.contains($0) }, guests = q.with.filter { needsPositive.contains($0) }
                    let ok = words.allSatisfy { w in description.localizedCaseInsensitiveContains(w) || people.contains { $0.localizedCaseInsensitiveContains(w) } }
                        && guests.allSatisfy { g in people.contains { $0.localizedCaseInsensitiveContains(g) } }
                    guard ok else { continue }
                }
                if !q.excludedWords.isEmpty {
                    let hit = q.excludedWords.contains { w in
                        summary.localizedCaseInsensitiveContains(w) || location.localizedCaseInsensitiveContains(w)
                            || description.localizedCaseInsensitiveContains(w) || people.contains { $0.localizedCaseInsensitiveContains(w) }
                    }
                    if hit { continue }
                }
                if !q.excludedWith.isEmpty {
                    let hit = q.excludedWith.contains { g in
                        summary.localizedCaseInsensitiveContains(g) || people.contains { $0.localizedCaseInsensitiveContains(g) }
                    }
                    if hit { continue }
                }
            }

            let item = CalendarItem(eventHref: r["event_href"], recurrenceId: r["recurrence_id"], calendarHref: calHref,
                                    calendarName: r["calendar_name"], color: r["color"], uid: uid,
                                    start: Date(timeIntervalSince1970: r["start"]), end: Date(timeIntervalSince1970: r["end"]),
                                    allDay: r["all_day"], summary: summary, location: r["location"], status: r["status"],
                                    joinURL: (r["join_url"] as String?).flatMap(URL.init(string:)), myPartstat: r["my_partstat"],
                                    people: Self.people(r["people"]), copyOf: copyOf, detail: r["detail"] ?? 0,
                                    workingLocation: r["working_location"])
            if let existing = bestByCanonical[canonical] {
                // Keep the earliest-sorted occurrence for this canonical series, replacing only if this row is a better copy of the same occurrence.
                if item.start == existing.item.start, prefers(item, over: existing.item) {
                    bestByCanonical[canonical] = Candidate(item: item, orderIndex: existing.orderIndex)
                }
            } else {
                bestByCanonical[canonical] = Candidate(item: item, orderIndex: idx)
                canonicalOrder.append(canonical)
            }
        }
        return canonicalOrder.prefix(limit).compactMap { bestByCanonical[$0]?.item }
    }
}
