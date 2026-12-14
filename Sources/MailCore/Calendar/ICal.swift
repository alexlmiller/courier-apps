import Foundation

/// The parts of iCalendar ([RFC 5545](https://www.rfc-editor.org/rfc/rfc5545)) the calendar views use. The raw
/// resource is kept beside them, so a write starts from what the server sent. Recurrence is never interpreted
/// here: the server expands it (design.md "Sync" under Calendar).
public struct ICalEvent: Sendable, Hashable {
    public var uid: String
    public var recurrenceId: String?
    public var summary: String
    public var location: String?
    public var description: String?
    public var start: Date
    public var end: Date
    public var allDay: Bool
    /// TENTATIVE, CONFIRMED or CANCELLED.
    public var status: String?
    public var organizer: String?
    public var attendees: [Attendee]
    public var url: String?
    public var sequence: Int
    /// For a cf-mail-server sync rule's copy, the UID of the event it copies (cf-mail-server
    /// `docs/extensions/calendar.md`, "Copies of one meeting").
    public var copyOf: String? = nil
    public var workingLocation = false

    public struct Attendee: Sendable, Hashable {
        public var email: String
        public var name: String?
        /// NEEDS-ACTION, ACCEPTED, DECLINED, TENTATIVE or DELEGATED.
        public var partstat: String

        public init(email: String, name: String?, partstat: String) {
            self.email = email
            self.name = name
            self.partstat = partstat
        }
    }

    /// Guests, then notes, place and link: what an event shows beyond its time and title. Of two copies of one meeting
    /// the one with more is shown.
    public var detail: Int {
        func has(_ s: String?) -> Bool { !(s ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return (attendees.isEmpty ? 0 : 8) + (has(description) ? 4 : 0) + (has(location) ? 2 : 0) + (has(url) ? 1 : 0)
    }

    /// A meeting link from the URL, location or description: the first https link to a known video host.
    /// The organizer's and attendees' addresses, lowercased and space-separated, as `occurrence.people` stores them.
    var people: String? {
        let all = Set(([organizer].compactMap { $0 } + attendees.map(\.email)).map { $0.lowercased() }.filter { !$0.isEmpty && !$0.contains(" ") })
        return all.isEmpty ? nil : all.sorted().joined(separator: " ")
    }

    public var joinURL: URL? {
        for text in [url, location, description].compactMap({ $0 }) {
            if let u = Self.firstMeetingLink(text) { return u }
        }
        return nil
    }

    /// Built once: compiling a detector costs more than running it. `NSDataDetector` is Sendable.
    static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func firstMeetingLink(_ text: String) -> URL? {
        guard let detector = linkDetector else { return nil }
        for m in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let u = m.url, MeetingLink.service(u) != nil { return u }
        }
        return nil
    }
}

public enum ICal {
    /// A content line: name, parameters (names upper-cased) and the raw value.
    struct Line {
        var name: String
        var params: [String: String]
        var value: String
    }

    /// Every VEVENT in a resource. A VEVENT without UID or DTSTART is skipped. All-day dates and floating times are
    /// read in `local`, the device's time zone.
    public static func events(_ ics: String, local: TimeZone = .current) -> [ICalEvent] {
        var out: [ICalEvent] = []
        var current: [Line]?
        var depth = 0
        let all = lines(ics)
        let zones = customZones(all)
        for line in all {
            let upper = line.name
            if upper == "BEGIN" {
                if line.value.uppercased() == "VEVENT", current == nil { current = []; depth = 0; continue }
                if current != nil { depth += 1 }
            } else if upper == "END" {
                if line.value.uppercased() == "VEVENT", current != nil, depth == 0 {
                    if let e = event(current!, zones: zones, local: local) { out.append(e) }
                    current = nil
                    continue
                }
                // A stray END inside a VEVENT must not lift a nested component's lines into it.
                if current != nil { depth = max(0, depth - 1) }
            } else if depth == 0 {
                current?.append(line)
            }
        }
        return out
    }

    static func event(_ props: [Line], zones: [String: CustomZone] = [:], local: TimeZone = .current) -> ICalEvent? {
        func first(_ n: String) -> Line? { props.first { $0.name == n } }
        guard let uid = first("UID")?.value, let dtstart = first("DTSTART"), let (start, allDay) = date(dtstart, zones: zones, local: local) else { return nil }
        var end: Date
        if let dtend = first("DTEND"), let (e, _) = date(dtend, zones: zones, local: local) {
            end = e
        } else if let raw = first("DURATION") {
            // A DURATION that doesn't parse, or is longer than `maxDurationDays`, makes the event malformed.
            guard let d = durationParts(raw.value) else { return nil }
            end = adding(days: d.days, to: start, from: dtstart, zones: zones, local: local).addingTimeInterval(d.seconds)
        } else {
            end = allDay ? adding(days: 1, to: start, from: dtstart, zones: zones, local: local) : start
        }
        if end < start { end = start }
        let attendees = props.filter { $0.name == "ATTENDEE" }.map {
            ICalEvent.Attendee(email: mailto($0.value), name: $0.params["CN"], partstat: ($0.params["PARTSTAT"] ?? "NEEDS-ACTION").uppercased())
        }
        return ICalEvent(
            uid: uid, recurrenceId: first("RECURRENCE-ID")?.value, summary: text(first("SUMMARY")?.value ?? ""),
            location: first("LOCATION").map { text($0.value) }, description: first("DESCRIPTION").map { text($0.value) },
            start: start, end: end, allDay: allDay, status: first("STATUS")?.value.uppercased(),
            organizer: first("ORGANIZER").map { mailto($0.value) }, attendees: attendees, url: first("URL")?.value,
            sequence: Int(first("SEQUENCE")?.value ?? "") ?? 0, copyOf: copySource(uid: uid, first),
            workingLocation: first("X-GOOGLE-EVENT-TYPE")?.value.lowercased() == "workinglocation")
    }

    /// The source UID a sync rule's copy names: `X-COURIER-SYNC-OCC` holds the source occurrence as
    /// `UID|RECURRENCE-ID`, as text. Nil for an event that isn't a copy.
    static func copySource(uid: String, _ first: (String) -> Line?) -> String? {
        guard first("X-COURIER-SYNC-RULE") != nil || uid.wholeMatch(of: #/cs[0-9a-f]{40}/#) != nil,
              let key = first("X-COURIER-SYNC-OCC").map({ text($0.value) }) else { return nil }
        let source = (key.lastIndex(of: "|").map { String(key[..<$0]) } ?? key).trimmingCharacters(in: .whitespaces)
        return source.isEmpty ? nil : source
    }

    /// Unfolds and splits content lines (RFC 5545 section 3.1). Tolerates LF-only line ends.
    static func lines(_ ics: String) -> [Line] {
        var unfolded: [String] = []
        for raw in ics.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            if let c = raw.first, c == " " || c == "\t", !unfolded.isEmpty {
                unfolded[unfolded.count - 1] += raw.dropFirst()
            } else if !raw.isEmpty {
                unfolded.append(String(raw))
            }
        }
        return unfolded.compactMap(parse)
    }

    /// `NAME;PARAM=a;PARAM2="b:c":value`, with colons and semicolons inside quotes kept.
    static func parse(_ s: String) -> Line? {
        var name = "", params: [String: String] = [:]
        var i = s.startIndex
        var token = "", inQuotes = false
        var key: String?
        var nameDone = false
        func finishToken() {
            if !nameDone { name = token.uppercased(); nameDone = true } else if let k = key { params[k] = token } else if !token.isEmpty { params[token.uppercased()] = "" }
            token = ""; key = nil
        }
        while i < s.endIndex {
            let c = s[i]
            if c == "\"" { inQuotes.toggle() } else if !inQuotes && c == ":" {
                finishToken()
                return name.isEmpty ? nil : Line(name: name, params: params, value: String(s[s.index(after: i)...]))
            } else if !inQuotes && c == ";" {
                finishToken()
            } else if !inQuotes && c == "=" && nameDone && key == nil {
                key = token.uppercased(); token = ""
            } else {
                token.append(c)
            }
            i = s.index(after: i)
        }
        return nil
    }

    /// How a date line's wall time maps to an instant.
    enum Clock {
        /// A DATE: all-day, at local midnight.
        case date
        case utc
        case zone(TimeZone)
        /// A TZID only the resource's own VTIMEZONE defines.
        case custom(CustomZone)
        /// No zone: local time.
        case floating
    }

    static func clock(_ line: Line, zones: [String: CustomZone]) -> Clock {
        let v = line.value.trimmingCharacters(in: .whitespaces)
        if line.params["VALUE"]?.uppercased() == "DATE" || (v.count == 8 && !v.contains("T")) { return .date }
        if v.hasSuffix("Z") { return .utc }
        if let id = line.params["TZID"] {
            if let tz = timeZone(id, zones: zones) { return .zone(tz) }
            if let z = zones[clean(id)] { return .custom(z) }
        }
        return .floating
    }

    /// The year to second a DATE or DATE-TIME names; a DATE has no hour. Nil when a field is out of range.
    static func components(_ v: String) -> DateComponents? {
        let digits = v.unicodeScalars.filter { ("0"..."9").contains($0) }.map { Int($0.value) - 48 }
        func n(_ a: Int, _ b: Int) -> Int? { digits.count >= b ? digits[a..<b].reduce(0) { $0 * 10 + $1 } : nil }
        guard let y = n(0, 4), let mo = n(4, 6), let d = n(6, 8), (1...12).contains(mo), (1...31).contains(d) else { return nil }
        var c = DateComponents(year: y, month: mo, day: d)
        if let h = n(8, 10), let mi = n(10, 12) {
            let sec = n(12, 14) ?? 0
            guard h <= 23, mi <= 59, sec <= 60 else { return nil }
            c.hour = h; c.minute = mi; c.second = sec
        }
        return c
    }

    /// A wall time read as UTC: how a custom zone's onsets and times are compared.
    static func wall(_ v: String) -> Date? { components(v).flatMap { CustomZone.utc.date(from: $0) } }

    static func gregorian(_ zone: TimeZone) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        return cal
    }

    /// A DATE (all-day, at midnight in `local`) or DATE-TIME in UTC, with a TZID, or floating (in `local`). A TZID that
    /// names no known zone is resolved from the resource's own VTIMEZONE.
    static func date(_ line: Line, zones: [String: CustomZone] = [:], local: TimeZone = .current) -> (Date, Bool)? {
        guard let c = components(line.value) else { return nil }
        let clock = clock(line, zones: zones)
        if case .date = clock {
            return gregorian(local).date(from: DateComponents(year: c.year, month: c.month, day: c.day)).map { ($0, true) }
        }
        guard c.hour != nil else { return nil }
        let at: Date?
        switch clock {
        case .date, .floating: at = gregorian(local).date(from: c)
        case .utc: at = CustomZone.utc.date(from: c)
        case .zone(let tz): at = gregorian(tz).date(from: c)
        case .custom(let z):
            // The wall time read as UTC, less the zone's offset at that wall time.
            at = CustomZone.utc.date(from: c).map { $0.addingTimeInterval(-TimeInterval(z.offset(atWallTime: $0))) }
        }
        return at.map { ($0, false) }
    }

    /// `start` moved by calendar days in the clock of the date line it was read from, so a day across a DST change
    /// is still one day (RFC 5545 section 3.3.6). In a custom zone the days move its wall clock.
    static func adding(days: Int, to start: Date, from line: Line, zones: [String: CustomZone], local: TimeZone = .current) -> Date {
        guard days != 0 else { return start }
        let cal: Calendar
        switch clock(line, zones: zones) {
        case .date, .floating: cal = gregorian(local)
        case .utc: cal = CustomZone.utc
        case .zone(let tz): cal = gregorian(tz)
        case .custom(let z):
            guard let wall = wall(line.value), let moved = CustomZone.utc.date(byAdding: .day, value: days, to: wall) else { return start }
            return moved.addingTimeInterval(-TimeInterval(z.offset(atWallTime: moved)))
        }
        return cal.date(byAdding: .day, value: days, to: start) ?? start
    }

    static func clean(_ id: String) -> String { id.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }

    /// An Olson id, one of the Windows names Exchange writes, or a VTIMEZONE in the resource that names an Olson
    /// zone (`X-LIC-LOCATION`, or a TZID ending in one, as `/mozilla.org/20050126_1/America/Denver`).
    static func timeZone(_ id: String, zones: [String: CustomZone] = [:]) -> TimeZone? {
        let clean = clean(id).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let tz = TimeZone(identifier: clean) { return tz }
        if let loc = zones[Self.clean(id)]?.location, let tz = TimeZone(identifier: loc) { return tz }
        let parts = clean.split(separator: "/")
        if parts.count >= 2, let tz = TimeZone(identifier: parts.suffix(2).joined(separator: "/")) { return tz }
        if parts.count >= 3, let tz = TimeZone(identifier: parts.suffix(3).joined(separator: "/")) { return tz }
        let windows = ["Pacific Standard Time": "America/Los_Angeles", "Mountain Standard Time": "America/Denver",
                       "Central Standard Time": "America/Chicago", "Eastern Standard Time": "America/New_York",
                       "GMT Standard Time": "Europe/London", "W. Europe Standard Time": "Europe/Berlin",
                       "Romance Standard Time": "Europe/Paris", "UTC": "UTC"]
        return windows[clean].flatMap(TimeZone.init(identifier:))
    }

    /// Longer than this many days is not an event: about a century.
    static let maxDurationDays = 36_600

    /// `P1DT2H30M`, `PT45M` or `P2W` (RFC 5545 section 3.3.6) as nominal days (a week is 7) and exact seconds.
    /// Nil when malformed or longer than `maxDurationDays`, so a hostile value can't overflow.
    static func durationParts(_ v: String) -> (days: Int, seconds: TimeInterval)? {
        var s = Substring(v.trimmingCharacters(in: .whitespaces).uppercased())
        let negative = s.first == "-"
        if s.first == "-" || s.first == "+" { s = s.dropFirst() }
        guard s.first == "P" else { return nil }
        var days = 0, seconds = 0, num = "", inTime = false, parts = 0
        for c in s.dropFirst() {
            if c.isASCII, c.isNumber {
                guard num.count < 9 else { return nil }
                num.append(c)
                continue
            }
            if c == "T", !inTime, num.isEmpty { inTime = true; continue }
            guard let n = Int(num) else { return nil }
            num = ""
            parts += 1
            switch (c, inTime) {
            case ("W", false): days += n * 7
            case ("D", false): days += n
            case ("H", _): seconds += n * 3_600
            case ("M", true): seconds += n * 60
            case ("S", _): seconds += n
            default: return nil
            }
            guard days <= maxDurationDays, seconds <= maxDurationDays * 86_400 else { return nil }
        }
        guard num.isEmpty, parts > 0 else { return nil }
        return negative ? (-days, -TimeInterval(seconds)) : (days, TimeInterval(seconds))
    }

    /// A DURATION in seconds, days counted as 24 hours.
    static func duration(_ v: String) -> TimeInterval? {
        durationParts(v).map { TimeInterval($0.days) * 86_400 + $0.seconds }
    }

    static func mailto(_ v: String) -> String {
        v.lowercased().hasPrefix("mailto:") ? String(v.dropFirst(7)) : v
    }

    /// TEXT unescaping (RFC 5545 section 3.3.11).
    static func text(_ v: String) -> String {
        var out = "", escaped = false
        for c in v {
            if escaped {
                switch c {
                case "n", "N": out.append("\n")
                default: out.append(c)
                }
                escaped = false
            } else if c == "\\" { escaped = true } else { out.append(c) }
        }
        return out
    }
}

/// A VTIMEZONE that names no zone the system knows: its observances, with the common yearly rule
/// (`FREQ=YEARLY;BYMONTH=m;BYDAY=nSU`, to its UNTIL or COUNT) and RDATEs worked out. An observance with a
/// stranger rule counts only from its DTSTART.
struct CustomZone: Sendable {
    struct Rule: Sendable {
        var month: Int
        /// 1 to 5 from the start of the month, or -1 for the last.
        var ordinal: Int
        var weekday: Int
        /// The last onset allowed, as a wall time like `Observance.start`.
        var until: Date?
        var count: Int?
    }

    struct Observance: Sendable {
        /// The onset as wall time in the offset before it, read as UTC.
        var start: Date
        var offsetTo: Int
        /// TZOFFSETFROM: the offset before the first onset.
        var offsetFrom: Int? = nil
        var rule: Rule?
        /// More onsets, as wall times like `start`.
        var rdates: [Date] = []

        /// DTSTART, the RDATEs, and the rule's last two onsets by the end of `year`.
        func onsets(through year: Int) -> [Date] {
            var out = [start] + rdates
            guard let r = rule else { return out }
            let first = CustomZone.utc.component(.year, from: start)
            var last = year
            if let n = r.count { last = min(last, first + n - 1) }
            if let u = r.until { last = min(last, CustomZone.utc.component(.year, from: u)) }
            for y in [last - 1, last] where y >= first {
                guard let d = CustomZone.nth(r.ordinal, r.weekday, month: r.month, year: y, timeOf: start), d >= start else { continue }
                if let u = r.until, d > u { continue }
                out.append(d)
            }
            return out
        }
    }

    var location: String?
    var observances: [Observance]

    static let utc = ICal.gregorian(TimeZone(identifier: "UTC")!)
    /// RDATEs kept per observance: a real zone has a few dozen.
    static let maxRDates = 500

    /// The UTC offset in seconds in force at a wall time (read as UTC).
    func offset(atWallTime t: Date) -> Int {
        let year = Self.utc.component(.year, from: t)
        var best: (onset: Date, offset: Int)?
        for o in observances {
            for d in o.onsets(through: year) where d <= t && d > (best?.onset ?? .distantPast) { best = (d, o.offsetTo) }
        }
        // Before every onset: the offset the earliest one changes from.
        let earliest = observances.min { $0.start < $1.start }
        return best?.offset ?? earliest.map { $0.offsetFrom ?? $0.offsetTo } ?? 0
    }

    /// The `n`th `weekday` (1 is Sunday) of a month, or the last for -1, at `start`'s time of day. Nil for a value
    /// out of range, or a fifth weekday the month lacks.
    static func nth(_ n: Int, _ weekday: Int, month: Int, year: Int, timeOf start: Date) -> Date? {
        guard (1...12).contains(month), (1...7).contains(weekday), n == -1 || (1...5).contains(n), (1...9999).contains(year),
              let firstOfMonth = utc.date(from: DateComponents(year: year, month: month, day: 1)),
              let days = utc.range(of: .day, in: .month, for: firstOfMonth)?.count else { return nil }
        let t = utc.dateComponents([.hour, .minute, .second], from: start)
        let time = TimeInterval((t.hour ?? 0) * 3_600 + (t.minute ?? 0) * 60 + (t.second ?? 0))
        let firstMatch = 1 + (weekday - utc.component(.weekday, from: firstOfMonth) + 7) % 7
        let day = n == -1 ? firstMatch + (days - firstMatch) / 7 * 7 : firstMatch + (n - 1) * 7
        guard day <= days else { return nil }
        return firstOfMonth.addingTimeInterval(TimeInterval(day - 1) * 86_400 + time)
    }
}

extension ICal {
    /// Every VTIMEZONE in a resource, by TZID.
    static func customZones(_ all: [Line]) -> [String: CustomZone] {
        var out: [String: CustomZone] = [:]
        var tzid: String?, location: String?, observances: [CustomZone.Observance] = []
        var sub: [Line]?
        var inZone = false
        for line in all {
            switch (line.name, line.value.uppercased()) {
            case ("BEGIN", "VTIMEZONE"): inZone = true; tzid = nil; location = nil; observances = []
            case ("BEGIN", "STANDARD"), ("BEGIN", "DAYLIGHT"): if inZone { sub = [] }
            case ("END", "STANDARD"), ("END", "DAYLIGHT"):
                if let props = sub, let o = observance(props) { observances.append(o) }
                sub = nil
            case ("END", "VTIMEZONE"):
                if let tzid { out[clean(tzid)] = CustomZone(location: location, observances: observances) }
                inZone = false
            default:
                if sub != nil { sub?.append(line) }
                else if inZone && line.name == "TZID" { tzid = line.value }
                else if inZone && line.name == "X-LIC-LOCATION" { location = line.value }
            }
        }
        return out
    }

    /// One STANDARD or DAYLIGHT. Its onsets are wall times in TZOFFSETFROM, read as UTC; a UTC UNTIL is moved there.
    static func observance(_ props: [Line]) -> CustomZone.Observance? {
        func first(_ n: String) -> Line? { props.first { $0.name == n } }
        guard let start = first("DTSTART").flatMap({ wall($0.value) }),
              let to = first("TZOFFSETTO").flatMap({ offset($0.value) }) else { return nil }
        let from = first("TZOFFSETFROM").flatMap { offset($0.value) } ?? to
        var o = CustomZone.Observance(start: start, offsetTo: to, offsetFrom: from)
        // RDATE values are comma-separated; a PERIOD counts from its start.
        o.rdates = Array(props.lazy.filter { $0.name == "RDATE" }.flatMap { $0.value.split(separator: ",") }
            .compactMap { wall(String($0.split(separator: "/").first ?? "")) }.prefix(CustomZone.maxRDates))
        if let rule = first("RRULE")?.value.uppercased() { o.rule = yearlyRule(rule, offsetFrom: from) }
        return o
    }

    static let weekdays = ["SU": 1, "MO": 2, "TU": 3, "WE": 4, "TH": 5, "FR": 6, "SA": 7]

    /// `FREQ=YEARLY;BYMONTH=m;BYDAY=nDD` with an optional UNTIL or COUNT; nil for anything else, such as another
    /// INTERVAL, another part, or an UNTIL that doesn't read, so the observance keeps only its DTSTART.
    static func yearlyRule(_ rule: String, offsetFrom: Int) -> CustomZone.Rule? {
        let parts = Dictionary(rule.split(separator: ";").compactMap { p -> (String, String)? in
            let kv = p.split(separator: "=", maxSplits: 1)
            return kv.count == 2 ? (String(kv[0]), String(kv[1])) : nil
        }, uniquingKeysWith: { a, _ in a })
        guard parts["FREQ"] == "YEARLY", let m = parts["BYMONTH"].flatMap({ Int($0) }), (1...12).contains(m),
              let byday = parts["BYDAY"], byday.count <= 4, let wd = weekdays[String(byday.suffix(2))],
              let n = Int(byday.dropLast(2)), n == -1 || (1...5).contains(n),
              Set(parts.keys).isSubset(of: ["FREQ", "BYMONTH", "BYDAY", "UNTIL", "COUNT", "INTERVAL", "WKST"]),
              parts["INTERVAL"].map({ Int($0) == 1 }) ?? true else { return nil }
        var r = CustomZone.Rule(month: m, ordinal: n, weekday: wd)
        if let u = parts["UNTIL"] {
            guard let w = wall(u) else { return nil }
            r.until = u.hasSuffix("Z") ? w.addingTimeInterval(TimeInterval(offsetFrom)) : w
        }
        if let c = parts["COUNT"] {
            guard let count = Int(c), count > 0 else { return nil }
            r.count = min(count, 10_000)
        }
        return r
    }

    /// `-0700`, `+0530` or `+053045` in seconds (RFC 5545 section 3.3.14).
    static func offset(_ v: String) -> Int? {
        let t = Array(v.trimmingCharacters(in: .whitespaces).unicodeScalars)
        guard t.count == 5 || t.count == 7, t[0] == "+" || t[0] == "-", t.dropFirst().allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
        let d = t.dropFirst().map { Int($0.value) - 48 }
        let h = d[0] * 10 + d[1], m = d[2] * 10 + d[3], s = d.count == 6 ? d[4] * 10 + d[5] : 0
        guard h <= 23, m <= 59, s <= 59 else { return nil }
        return (t[0] == "-" ? -1 : 1) * (h * 3_600 + m * 60 + s)
    }
}
