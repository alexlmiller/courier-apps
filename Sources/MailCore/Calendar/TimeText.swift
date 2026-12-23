import Foundation

/// Times typed in words: snoozes ("2h", "tomorrow", "fri 9am", "dec 3"), event fields and quick add ("tomorrow 3pm",
/// "fri 10-10:30", "next tue 2pm 45m", "3pm ET"). One small grammar evaluated against the `now` and calendar it is given,
/// so every rule is testable. Text outside the grammar falls back to the system's date detector, only against the real clock.
///
/// Rules: a weekday is its next occurrence after today; "next <weekday>" is the one in the following week when that
/// occurrence is still in this week; a time alone is today, or tomorrow once it has passed; a date or "today" that has
/// passed is refused, never moved; an hour without am/pm is afternoon for 1–6 and morning for 7–11.
public enum TimeText {
    public enum Problem: Error, Sendable, Equatable { case unreadable, past, needsTime, badLength }

    /// `explicit`: am/pm, a 24-hour hour or a word such as "noon" was typed.
    typealias Clock = (hour: Int, minute: Int, explicit: Bool)
    /// A typed length; units m, h, d, w, M (months) and y.
    typealias Span = (n: Double, unit: Character)

    enum Day: Sendable, Equatable {
        case today, tonight, tomorrow, yesterday, nextWeek
        case weekday(Int, next: Bool)
        case date(month: Int, day: Int, year: Int?)
        /// A month alone ("mar 2027"): only a day reader takes it, as the month's first day.
        case month(Int, year: Int?)
    }

    /// Default evening hour when "tonight" is typed without an explicit clock time (7:00 PM).
    static let tonightHour = 19

    struct Parsed {
        var day: Day?
        var start: Clock?
        var end: Clock?
        var spans: [Span] = []
        /// "in …"
        var relative = false
        var zone: TimeZone?
    }

    static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    static let months = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
    static let zones = [
        "et": "America/New_York", "est": "America/New_York", "edt": "America/New_York",
        "ct": "America/Chicago", "cst": "America/Chicago", "cdt": "America/Chicago",
        "mt": "America/Denver", "mst": "America/Denver", "mdt": "America/Denver",
        "pt": "America/Los_Angeles", "pst": "America/Los_Angeles", "pdt": "America/Los_Angeles",
        "akst": "America/Anchorage", "akdt": "America/Anchorage",
        "hst": "Pacific/Honolulu",
        "ast": "America/Halifax", "adt": "America/Halifax",
        "nst": "America/St_Johns", "ndt": "America/St_Johns",
        "brt": "America/Sao_Paulo",
        "utc": "UTC", "gmt": "UTC",
        "bst": "Europe/London",
        "cet": "Europe/Paris", "cest": "Europe/Paris",
        "eet": "Europe/Athens", "eest": "Europe/Athens",
        "msk": "Europe/Moscow", "trt": "Europe/Istanbul", "gst": "Asia/Dubai",
        "ist": "Asia/Kolkata", "ict": "Asia/Bangkok",
        "sgt": "Asia/Singapore", "hkt": "Asia/Hong_Kong", "pht": "Asia/Manila",
        "jst": "Asia/Tokyo", "kst": "Asia/Seoul",
        "awst": "Australia/Perth", "acst": "Australia/Adelaide", "acdt": "Australia/Adelaide",
        "aest": "Australia/Sydney", "aedt": "Australia/Sydney",
        "nzst": "Pacific/Auckland", "nzdt": "Pacific/Auckland",
    ]
    static let units: [String: Character] = ["m": "m", "min": "m", "mins": "m", "minute": "m", "minutes": "m", "h": "h", "hr": "h", "hrs": "h", "hour": "h",
                                             "hours": "h", "d": "d", "day": "d", "days": "d", "w": "w", "wk": "w", "wks": "w", "week": "w", "weeks": "w",
                                             "mo": "M", "mos": "M", "month": "M", "months": "M", "y": "y", "yr": "y", "yrs": "y", "year": "y", "years": "y"]
    static let days: [String: Day] = ["today": .today, "tonight": .tonight, "tomorrow": .tomorrow, "tmrw": .tomorrow, "yesterday": .yesterday]
    private static let clockRe = try! NSRegularExpression(pattern: #"^(\d{1,2})(?::(\d{2}))?(am|pm|a|p)?$"#)
    private static let compactClockRe = try! NSRegularExpression(pattern: #"^(\d{3,4})(am|pm|a|p)?$"#)
    private static let offsetZoneRe = try! NSRegularExpression(pattern: #"^(?:utc|gmt)([+-])(?:(\d{1,2}):(\d{2})|(\d{2})(\d{2})|(\d{1,2}))$"#)
    private static let spanRe = try! NSRegularExpression(
        pattern: #"(\d+(?:\.\d+)?)(months|month|mos|mo|minutes|minute|mins|min|m|hours|hour|hrs|hr|h|days|day|d|weeks|week|wks|wk|w|years|year|yrs|yr|y)"#)
    private static let slashRe = try! NSRegularExpression(pattern: #"^(\d{1,2})/(\d{1,2})(?:/(\d{4}))?$"#)

    /// A timezone abbreviation or numeric UTC/GMT offset (`"ist"`, `"utc+5:30"`, `"gmt-4"`).
    static func timeZone(_ raw: String) -> TimeZone? {
        let tok = raw.lowercased()
        if let id = zones[tok] { return TimeZone(identifier: id) }
        guard let g = groups(offsetZoneRe, tok), let sign = g[1] else { return nil }
        let hours: Int, minutes: Int
        if let hStr = g[2], let mStr = g[3], let h = Int(hStr), let m = Int(mStr) {
            (hours, minutes) = (h, m)
        } else if let hStr = g[4], let mStr = g[5], let h = Int(hStr), let m = Int(mStr) {
            (hours, minutes) = (h, m)
        } else if let hStr = g[6], let h = Int(hStr) {
            (hours, minutes) = (h, 0)
        } else {
            return nil
        }
        guard minutes < 60 else { return nil }
        let total = (hours * 3600 + minutes * 60) * (sign == "-" ? -1 : 1)
        guard (-43_200...50_400).contains(total) else { return nil }
        return TimeZone(secondsFromGMT: total)
    }

    /// Biases an unambiguous evening bare hour (`"tonight 8"` -> 20:00) to PM when paired with `.tonight`.
    static func eveningBias(_ c: Clock) -> Clock {
        guard !c.explicit, (1...11).contains(c.hour) else { return c }
        return (c.hour + 12, c.minute, true)
    }

    static func isCalendarUnit(_ u: Character) -> Bool { u == "d" || u == "w" || u == "M" || u == "y" }

    private static func groups(_ re: NSRegularExpression, _ s: String) -> [String?]? {
        guard let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.range.length == s.utf16.count else { return nil }
        return (0..<m.numberOfRanges).map { Range(m.range(at: $0), in: s).map { String(s[$0]) } }
    }

    /// Index of a weekday or month name, or a prefix of one of at least three letters.
    static func name(_ tok: String, in list: [String]) -> Int? {
        if tok == "weds" { return list.firstIndex(of: "wednesday") }
        guard tok.count >= 3, tok.allSatisfy(\.isLetter) else { return nil }
        return list.firstIndex { $0.hasPrefix(tok) }
    }

    static func clock(_ tok: String) -> Clock? {
        switch tok { case "noon": return (12, 0, true); case "midnight": return (0, 0, true); case "eod": return (17, 0, true); default: break }
        if let g = groups(clockRe, tok), let h = Int(g[1] ?? "") {
            let m = g[2].flatMap { Int($0) } ?? 0
            guard m < 60 else { return nil }
            if let half = g[3] {
                guard (1...12).contains(h) else { return nil }
                return (h % 12 + (half.hasPrefix("p") ? 12 : 0), m, true)
            }
            guard h < 24 else { return nil }
            return (h, m, h == 0 || h > 12)
        }
        guard let g = groups(compactClockRe, tok), let digits = g[1] else { return nil }
        let half = g[2]
        let h: Int, m: Int
        if digits.count == 3 {
            guard !digits.hasPrefix("0"), let hh = Int(digits.prefix(1)), let mm = Int(digits.suffix(2)) else { return nil }
            (h, m) = (hh, mm)
        } else {
            // Bare 2000–2100 tokens are years ("12/31 2026", "from 2025 to 2026"), not 8:xx PM.
            if half == nil, let full = Int(digits), (2000...2100).contains(full) { return nil }
            guard let hh = Int(digits.prefix(2)), let mm = Int(digits.suffix(2)) else { return nil }
            (h, m) = (hh, mm)
        }
        guard m < 60 else { return nil }
        if let half {
            guard (1...12).contains(h) else { return nil }
            return (h % 12 + (half.hasPrefix("p") ? 12 : 0), m, true)
        }
        guard h < 24 else { return nil }
        let leadingZero = digits.count == 4 && digits.hasPrefix("0")
        return (h, m, leadingZero || h == 0 || h > 12)
    }

    static func dayNumber(_ tok: String) -> Int? {
        var t = tok
        for suffix in ["st", "nd", "rd", "th"] where t.hasSuffix(suffix) && t.count > 2 { t.removeLast(2); break }
        return Int(t).flatMap { (1...31).contains($0) ? $0 : nil }
    }

    static func year(_ tok: String?) -> Int? { tok.flatMap { Int($0) }.flatMap { (2000...2100).contains($0) ? $0 : nil } }

    /// "12/3" or "12/3/2027".
    static func slashDate(_ tok: String) -> Day? {
        guard let g = groups(slashRe, tok), let m = Int(g[1] ?? ""), let d = Int(g[2] ?? ""), (1...12).contains(m), (1...31).contains(d) else { return nil }
        return .date(month: m, day: d, year: g[3].flatMap { Int($0) })
    }

    /// Durations in one token: "45m", "1.5h", "1h30m", "3d". nil when the token is anything else.
    static func spans(_ tok: String) -> [Span]? {
        let ms = spanRe.matches(in: tok, range: NSRange(tok.startIndex..., in: tok))
        guard !ms.isEmpty, ms.reduce(0, { $0 + $1.range.length }) == tok.utf16.count else { return nil }
        return ms.compactMap { m in
            guard let n = Range(m.range(at: 1), in: tok).flatMap({ Double(tok[$0]) }), let u = Range(m.range(at: 2), in: tok).flatMap({ units[String(tok[$0])] }) else { return nil }
            return (n, u)
        }
    }

    static func parse(_ raw: String) -> Parsed? {
        var text = raw.lowercased()
        for (a, b) in [("–", "-"), ("—", "-"), (",", " "), (" - ", "-"), ("a.m.", "am"), ("p.m.", "pm")] { text = text.replacingOccurrences(of: a, with: b) }
        let toks = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !toks.isEmpty, toks.count <= 12 else { return nil }
        var p = Parsed(), i = 0
        func dateAllowed() -> Bool {
            if case .weekday = p.day { return true }   // "Tuesday, December 1": the date decides
            return p.day == nil
        }
        while i < toks.count {
            let t = toks[i], next = i + 1 < toks.count ? toks[i + 1] : nil
            if ["at", "on", "the", "for", "from", "@", "this"].contains(t) { i += 1; continue }
            if t == "in" { p.relative = true; i += 1; continue }
            if let day = days[t] {
                guard p.day == nil else { return nil }
                p.day = day; i += 1; continue
            }
            if t == "next" {
                guard p.day == nil, let next else { return nil }
                if next == "week" { p.day = .nextWeek } else if let w = name(next, in: weekdays) { p.day = .weekday(w + 1, next: true) } else { return nil }
                i += 2; continue
            }
            if let w = name(t, in: weekdays) {
                if p.day == nil { p.day = .weekday(w + 1, next: false) } else if case .date = p.day! {} else { return nil }
                i += 1; continue
            }
            if let m = name(t, in: months), let d = next.flatMap(dayNumber) {
                guard dateAllowed() else { return nil }
                let y = year(i + 2 < toks.count ? toks[i + 2] : nil)
                p.day = .date(month: m + 1, day: d, year: y); i += y == nil ? 2 : 3; continue
            }
            if let d = dayNumber(t), let m = next.flatMap({ name($0, in: months) }) {
                guard dateAllowed() else { return nil }
                let y = year(i + 2 < toks.count ? toks[i + 2] : nil)
                p.day = .date(month: m + 1, day: d, year: y); i += y == nil ? 2 : 3; continue
            }
            if let d = slashDate(t) {
                guard dateAllowed() else { return nil }
                p.day = d; i += 1; continue
            }
            if let m = name(t, in: months) {
                guard p.day == nil else { return nil }
                let y = year(next)
                p.day = .month(m + 1, year: y); i += y == nil ? 1 : 2; continue
            }
            if let z = timeZone(t) { p.zone = z; i += 1; continue }
            if let s = spans(t) { p.spans += s; i += 1; continue }
            if let n = (t == "a" || t == "an") ? 1 : Double(t), let u = next.flatMap({ units[$0] }) { p.spans.append((n, u)); i += 2; continue }
            let parts = t.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2, let a = clock(parts[0]), var b = clock(parts[1]) {
                guard p.start == nil else { return nil }
                var used = 1
                if !b.explicit, let half = next, ["am", "pm"].contains(half), let c = clock(parts[1] + half) { b = c; used = 2 }
                p.start = a; p.end = b; i += used; continue
            }
            if var c = clock(t) {
                guard p.start == nil else { return nil }
                var used = 1
                if !c.explicit, let half = next, ["am", "pm", "a", "p"].contains(half), let both = clock(t + half) { c = both; used = 2 }
                p.start = c; i += used
                if i + 1 < toks.count, ["to", "until", "til", "-"].contains(toks[i]), var e = clock(toks[i + 1]) {
                    var more = 2
                    if !e.explicit, i + 2 < toks.count, ["am", "pm"].contains(toks[i + 2]), let both = clock(toks[i + 1] + toks[i + 2]) { e = both; more = 3 }
                    p.end = e; i += more
                }
                continue
            }
            return nil
        }
        return p.day == nil && p.start == nil && p.spans.isEmpty ? nil : p
    }

    /// An hour typed without am/pm: 1–6 is the afternoon, 7–11 the morning, 12 noon.
    static func settle(_ c: Clock) -> (Int, Int) { (c.explicit || c.hour >= 7 ? c.hour : c.hour + 12, c.minute) }

    /// Start and end of "2-3pm", "10-10:30", "11-1": a side without am/pm takes the reading that keeps the end after the start.
    static func settle(_ start: Clock, _ end: Clock) -> (start: (Int, Int), end: (Int, Int)) {
        var s = start
        if !s.explicit, end.explicit {
            let same = s.hour % 12 + (end.hour >= 12 ? 12 : 0)
            s = ((same, s.minute) < (end.hour, end.minute) ? same : (same + 12) % 24, s.minute, true)
        }
        let a = settle(s)
        if end.explicit { return (a, (end.hour, end.minute)) }
        let morning = end.hour % 12
        return (a, ((morning, end.minute) > a ? morning : morning + 12, end.minute))
    }

    /// `from` moved by whole days, weeks, months and years ("in 3 weeks"). nil for any other unit or a fraction.
    static func calendarOffset(_ spans: [Span], from: Date, _ cal: Calendar) -> Date? {
        guard !spans.isEmpty, spans.allSatisfy({ isCalendarUnit($0.unit) && $0.n >= 0 && $0.n <= 10_000 && $0.n == $0.n.rounded() }) else { return nil }
        var c = DateComponents()
        for s in spans {
            let n = Int(s.n)
            switch s.unit {
            case "d": c.day = (c.day ?? 0) + n
            case "w": c.day = (c.day ?? 0) + 7 * n
            case "M": c.month = (c.month ?? 0) + n
            default: c.year = (c.year ?? 0) + n
            }
        }
        return cal.date(byAdding: c, to: from)
    }

    /// Seconds in a length of minutes, hours, days and weeks; nil with months or years.
    static func seconds(_ spans: [Span]) -> TimeInterval? {
        guard spans.allSatisfy({ $0.n >= 0 && $0.n <= 10_000 }) else { return nil }
        let per: [Character: Double] = ["m": 60, "h": 3600, "d": 86400, "w": 604_800]
        var total = 0.0
        for s in spans {
            guard let p = per[s.unit] else { return nil }
            total += s.n * p
        }
        return total
    }

    /// The sum of typed durations from `now`: exact for minutes and hours; whole days, weeks, months and years land on `hour`:00.
    private static func offset(_ spans: [Span], from now: Date, hour: Int?, _ cal: Calendar) -> Date? {
        guard !spans.isEmpty, spans.allSatisfy({ $0.n >= 0 && $0.n <= 10_000 }) else { return nil }
        let date: Date?
        if spans.allSatisfy({ isCalendarUnit($0.unit) }) {
            guard let hour, let day = calendarOffset(spans, from: now, cal) else { return nil }
            date = cal.date(bySettingHour: hour, minute: 0, second: 0, of: day)
        } else {
            date = seconds(spans).map { now.addingTimeInterval($0) }
        }
        return date.flatMap { $0 > now ? $0 : nil }
    }

    /// The first moment of a typed day, as typed: a date that has passed stays in the past. nil: no such date.
    static func resolve(_ d: Day, today: Date, _ cal: Calendar) -> Date? {
        func plus(_ n: Int) -> Date? { cal.date(byAdding: .day, value: n, to: today) }
        let weekday = cal.component(.weekday, from: today)
        switch d {
        case .today, .tonight: return today
        case .tomorrow: return plus(1)
        case .yesterday: return plus(-1)
        case let .weekday(w, next):
            let ahead = (w - weekday + 6) % 7 + 1            // 1…7: never today
            let mondayBased = (weekday + 5) % 7              // days since Monday
            return plus(next && mondayBased + ahead <= 6 ? ahead + 7 : ahead)   // "next fri" said on Tuesday: not this week's
        case .nextWeek: return plus(7 - (weekday + 5) % 7)
        case let .date(month, day, year):
            let y = year ?? cal.component(.year, from: today)
            guard let date = cal.date(from: DateComponents(year: y, month: month, day: day)), cal.component(.day, from: date) == day else { return nil }
            return date
        case let .month(month, year):
            return cal.date(from: DateComponents(year: year ?? cal.component(.year, from: today), month: month, day: 1))
        }
    }

    private static func start(_ p: Parsed, clock: (Int, Int)?, now: Date, _ calendar: Calendar) -> Result<Date, Problem> {
        var cal = calendar
        if let z = p.zone { cal.timeZone = z }
        let today = cal.startOfDay(for: now)
        var day = today
        if let d = p.day {
            if case .month = d { return .failure(.unreadable) }
            guard let date = resolve(d, today: today, cal) else { return .failure(.unreadable) }
            guard date >= today else { return .failure(.past) }
            day = date
        }
        guard let clock else { return .failure(.needsTime) }
        guard let date = cal.date(bySettingHour: clock.0, minute: clock.1, second: 0, of: day) else { return .failure(.unreadable) }
        if date > now { return .success(date) }
        guard p.day == nil, let tomorrow = cal.date(byAdding: .day, value: 1, to: date) else { return .failure(.past) }   // a time alone that has passed: tomorrow
        return .success(tomorrow)
    }

    // MARK: Reminders

    /// When a reminder is due, or nil. A day without a time is 8 AM. Never a time that is not after `now`.
    public static func reminder(_ raw: String, now: Date = Date(), calendar: Calendar = .current) -> Date? {
        guard let p = parse(raw) else { return detected(raw, now: now).flatMap { m -> Date? in
            guard var date = m.date else { return nil }
            if !hasClock(raw) { date = calendar.date(bySettingHour: 8, minute: 0, second: 0, of: date) ?? date }
            return date > now ? date : nil
        } }
        guard p.end == nil else { return nil }
        if p.day == nil, p.start == nil { return offset(p.spans, from: now, hour: 8, calendar) }
        guard p.spans.isEmpty else { return nil }
        let clock: (Int, Int)
        if let s = p.start {
            clock = settle(p.day == .tonight ? eveningBias(s) : s)
        } else {
            clock = p.day == .tonight ? (tonightHour, 0) : (8, 0)
        }
        return try? start(p, clock: clock, now: now, calendar).get()
    }

    // MARK: Events

    /// Start and end of an event. Default length 30 minutes; between 5 minutes and 12 hours; a start time is required.
    public static func slot(_ raw: String, now: Date = Date(), calendar: Calendar = .current) -> Result<(Date, Date), Problem> {
        guard let p = parse(raw) else {
            guard let m = detected(raw, now: now), let date = m.date else { return .failure(.unreadable) }
            guard hasClock(raw) else { return .failure(.needsTime) }
            guard date > now else { return .failure(.past) }
            return checked(date, date.addingTimeInterval(m.duration > 0 ? m.duration : 1800))
        }
        if p.day == nil, p.start == nil {   // "in 2 hours"; a length alone ("45m") has no start
            guard p.relative, !p.spans.contains(where: { isCalendarUnit($0.unit) }), let begin = offset(p.spans, from: now, hour: nil, calendar) else { return .failure(.needsTime) }
            return checked(begin, begin.addingTimeInterval(1800))
        }
        var first: (Int, Int)?, last: (Int, Int)?
        if let s = p.start {
            let biasedStart = p.day == .tonight ? eveningBias(s) : s
            if let e = p.end {
                let biasedEnd = p.day == .tonight ? eveningBias(e) : e
                let both = settle(biasedStart, biasedEnd); first = both.start; last = both.end
            } else {
                first = settle(biasedStart)
            }
        } else if p.day == .tonight {
            first = (tonightHour, 0)
        }
        switch start(p, clock: first, now: now, calendar) {
        case let .failure(problem): return .failure(problem)
        case let .success(begin):
            if let e = last {
                var cal = calendar
                if let z = p.zone { cal.timeZone = z }
                guard var end = cal.date(bySettingHour: e.0, minute: e.1, second: 0, of: begin) else { return .failure(.unreadable) }
                if end <= begin { end = cal.date(byAdding: .day, value: 1, to: end) ?? end }
                return checked(begin, end)
            }
            guard !p.spans.contains(where: { isCalendarUnit($0.unit) || $0.n > 10_000 }) else { return .failure(.badLength) }
            let length = p.spans.isEmpty ? 1800 : p.spans.reduce(0.0) { $0 + $1.n * ($1.unit == "h" ? 3600 : 60) }
            return checked(begin, begin.addingTimeInterval(length))
        }
    }

    // MARK: Days and times alone

    /// A day typed in the event editor's date field or the command menu: "today", "tomorrow", "yesterday", a weekday
    /// (its next occurrence after today), "next fri", "dec 3", "3 dec", "12/3", "12/3/2027", "Mon, Nov 30, 2026",
    /// "in 3 weeks", "mar 2027" (the month's first day). A day that has passed is taken as typed, since the event
    /// being changed or the day being shown may be in the past. Without a year, a day more than half a year back is the
    /// coming one ("jan 5" typed in November). Its first moment.
    public static func day(_ raw: String, now: Date = Date(), calendar cal: Calendar = .current) -> Date? {
        guard let p = parse(raw), p.start == nil, p.end == nil else { return nil }
        let today = cal.startOfDay(for: now)
        guard let d = p.day else {
            guard p.relative else { return nil }
            return calendarOffset(p.spans, from: today, cal)
        }
        guard p.spans.isEmpty, let date = resolve(d, today: today, cal) else { return nil }
        let yearless: Bool
        switch d {
        case let .date(_, _, year): yearless = year == nil
        case let .month(_, year): yearless = year == nil
        default: yearless = false
        }
        if yearless, today.timeIntervalSince(date) > 183 * 86400 { return cal.date(byAdding: .year, value: 1, to: date) }
        return date
    }

    /// A time of day typed in the event editor's time field: "3pm", "15:30", "9", "noon", "10:00 AM" (what it shows). An hour
    /// without am/pm reads as everywhere: 1–6 the afternoon, 7–11 the morning.
    public static func time(_ raw: String) -> (hour: Int, minute: Int)? {
        guard let p = parse(raw), p.day == nil, p.end == nil, p.spans.isEmpty, p.zone == nil, let s = p.start else { return nil }
        let t = settle(s)
        return (t.0, t.1)
    }

    static func checked(_ begin: Date, _ end: Date) -> Result<(Date, Date), Problem> {
        (300...43_200).contains(end.timeIntervalSince(begin)) ? .success((begin, end)) : .failure(.badLength)
    }

    /// Why a typed time is not usable, for the line under the field (nil: simply not understood, or fine).
    public static func slotProblem(_ raw: String, now: Date = Date(), calendar: Calendar = .current) -> String? {
        guard case let .failure(problem) = slot(raw, now: now, calendar: calendar) else { return nil }
        switch problem {
        case .past: return "That time has passed"
        case .needsTime: return "Add a time, like 3pm"
        case .badLength: return "An event here lasts between 5 minutes and 12 hours"
        case .unreadable: return nil
        }
    }

    // MARK: Free text (a date copied from an email)

    /// The system detector reads free text against the real clock, so it is only asked when `now` is the real now.
    private static func detected(_ raw: String, now: Date) -> NSTextCheckingResult? {
        guard abs(now.timeIntervalSinceNow) < 5, raw.utf16.count <= 200, let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }
        return detector.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw))
    }

    private static func hasClock(_ raw: String) -> Bool {
        raw.range(of: #"\d\s*(am|pm|a\.m|p\.m)|\d:\d\d|noon|midnight"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
