import Foundation

/// Reads a quick add line ("Coffee with Priya thu 3pm 45m at Sightglass") into an event: the `TimeText` grammar plus
/// place, guests, repeat, video, calendar and alert words ([spec › Quick add](../../../docs/mockups/calendar/spec.md)).
/// Pure: `now`, the calendar, settings and the contact lookup are given, so the Mac, the iPhone and tests read a line alike.
public struct QuickAdd {
    public struct Settings: Sendable {
        /// Length of a timed event with no length typed and no word length.
        public var defaultLength: TimeInterval
        /// Lengths by title word, lowercased: "lunch": 3600.
        public var wordLengths: [String: TimeInterval]
        /// Words that add the video link saved for them in settings. Not taken as the line's first word ("call with Dana").
        public var videoWords: Set<String>
        /// The link those words add.
        public var videoLink: String?
        /// Default alert in seconds before start for timed events with no explicit alert typed.
        public var defaultAlert: TimeInterval?

        public init(defaultLength: TimeInterval = 1800, wordLengths: [String: TimeInterval] = [:], videoWords: Set<String> = ["zoom", "meet", "call"],
                    videoLink: String? = nil, defaultAlert: TimeInterval? = nil) {
            self.videoLink = videoLink
            self.defaultLength = defaultLength
            self.wordLengths = wordLengths
            self.videoWords = videoWords
            self.defaultAlert = defaultAlert
        }
    }

    public enum Kind: String, Sendable, CaseIterable { case day, time, length, zone, place, guest, `repeat`, video, calendar, alert }

    /// A recognized part of the line, for tinting. Its range indexes `Result.text`.
    public struct Token: Sendable, Hashable {
        public var kind: Kind
        public var range: Range<String.Index>
    }

    public struct Contact: Sendable, Hashable {
        public var name: String?
        public var email: String
        public init(name: String?, email: String) { self.name = name; self.email = email }
    }

    public struct Guest: Sendable, Hashable {
        /// The name or address as typed.
        public var typed: String
        public var range: Range<String.Index>
        /// Matching contacts, most written-to first.
        public var candidates: [Contact]
        /// Who is invited: the only candidate, or the one picked for an ambiguous name.
        public var chosen: Contact?
        /// More than one contact matches: the UI asks "Which Priya?".
        public var isAmbiguous: Bool { chosen == nil && candidates.count > 1 }
    }

    public enum Problem: Error, Sendable, Equatable {
        /// The day or time has passed. `nextYear` is the same date a year on, when no year was typed, to offer instead.
        case past(nextYear: Date?)
        /// End before start, or a timed event outside 5 minutes to 12 hours.
        case badLength
        /// An all-day range with reversed dates or a conflicting time or length.
        case badDateRange
        /// A date that does not exist ("feb 30").
        case unreadable
    }

    public struct Result: Sendable {
        public var text: String
        /// The leftover words, with joining words kept where they read naturally ("Coffee with Priya").
        public var title: String
        public var tokens: [Token]
        /// Ranges the user turned back into title text.
        public var keptAsTitle: [Range<String.Index>]
        /// Populated even for `.past` so editors can accept earlier dates; nil when unreadable.
        public var start: Date?
        /// Exclusive. For an all-day event, the first moment of the day after the last one.
        public var end: Date?
        /// No time typed.
        public var isAllDay: Bool
        /// The zone typed ("3pm ET", "9am london"); the event is stored in it. nil: the calendar's zone.
        public var timeZone: TimeZone?
        public var place: String?
        public var guests: [Guest]
        /// An RRULE value, without the "RRULE:" name.
        public var recurrence: String?
        /// A repeat phrase the grammar could not express: open the editor's Repeat field.
        public var repeatNeedsEditor: Bool
        /// The video word typed, to look up its link in settings.
        public var video: String?
        /// The link saved for it, when a video word was typed.
        public var videoLink: String?
        /// "/work" → "work". nil: the default calendar.
        public var calendar: String?
        /// Seconds before the start. nil: the calendar's default.
        public var alert: TimeInterval?
        /// Default alert from settings, used for timed events when `alert` is nil.
        public var defaultAlert: TimeInterval? = nil
        public var problem: Problem?
    }

    public var now: Date
    public var calendar: Calendar
    public var settings: Settings
    private let calendarNames: [String]
    /// Contacts whose name or address matches the text, most written-to first.
    public var contacts: (String) -> [Contact]

    public init(now: Date = Date(), calendar: Calendar = .current, settings: Settings = Settings(), calendarNames: [String] = [],
                contacts: @escaping (String) -> [Contact] = { _ in [] }) {
        self.now = now
        self.calendar = calendar
        self.settings = settings
        self.calendarNames = calendarNames
        self.contacts = contacts
    }

    /// A slash name matches the start of a calendar name, ignoring punctuation between words.
    private static func calendarKey(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    public static func matchingCalendars(_ calendars: [CalendarInfo], named name: String) -> [CalendarInfo] {
        let prefix = calendarKey(name)
        guard !prefix.isEmpty else { return [] }
        return calendars.filter { !$0.readOnly && calendarKey($0.name).hasPrefix(prefix) }
    }

    /// The line read again with `token`'s words as title text: clicking a tinted word, or "keep it in the title, invite no one".
    public func restoring(_ token: Token, in result: Result) -> Result {
        parse(result.text, keepingAsTitle: result.keptAsTitle + [token.range])
    }

    /// The command menu's "Go to any date": "dec 25", "next fri", "in 3 weeks", "mar 2027". The day's first moment.
    public func day(_ text: String) -> Date? { TimeText.day(text, now: now, calendar: calendar) }

    // MARK: Reading

    private struct Word {
        var range: Range<String.Index>
        var raw: String
        /// Lowercased, without trailing punctuation.
        var key: String
        var comma: Bool
        var kept: Bool
    }

    private struct Repeat {
        var freq: String?
        var interval = 1
        /// "MO", or "3TH" / "-1FR" for a monthly weekday.
        var byDay: [String] = []
        var byMonthDay: Int?
        var byMonth: Int?
        var count: Int?
        var until: TimeText.Day?
        var unreadable = false
    }

    private enum Effect {
        case day(TimeText.Day, through: TimeText.Day? = nil)
        case daysAhead([TimeText.Span])
        case startsIn(TimeInterval)
        case clock(TimeText.Clock, TimeText.Clock?)
        case allDay
        case length([TimeText.Span])
        case zone(TimeZone)
        case place(String)
        case meetingLink(String)
        case guests([Guest], title: [Int])
        case email(Guest)
        case `repeat`(Repeat)
        case until(TimeText.Day)
        case count(Int)
        case video(String)
        case calendar(String)
        case alert(TimeInterval)
    }

    private struct Match {
        var kind: Kind
        var count: Int
        var effect: Effect
    }

    private static let weekdayCodes = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]
    private static let ordinals = ["first": 1, "1st": 1, "second": 2, "2nd": 2, "third": 3, "3rd": 3, "fourth": 4, "4th": 4, "fifth": 5, "5th": 5, "last": -1]
    private static let numberWords = ["two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12]
    private static let ordinalIntervals = ["2nd": 2, "second": 2, "3rd": 3, "third": 3, "4th": 4, "fourth": 4, "5th": 5, "fifth": 5, "6th": 6, "sixth": 6]
    /// Unambiguous plural weekday forms ("Thursdays", "Mondays", "Fris"). Excludes "tues", "weds", "thurs", which are singular abbreviations.
    private static let pluralWeekdays = [
        "sundays": "SU", "mondays": "MO", "tuesdays": "TU", "wednesdays": "WE", "thursdays": "TH", "fridays": "FR", "saturdays": "SA",
        "suns": "SU", "mons": "MO", "fris": "FR", "sats": "SA",
    ]
    private static let weekdayBundles: [String: [String]] = [
        "mwf": ["MO", "WE", "FR"], "tth": ["TU", "TH"], "tuth": ["TU", "TH"],
        "mtwtf": ["MO", "TU", "WE", "TH", "FR"], "m-f": ["MO", "TU", "WE", "TH", "FR"],
    ]
    private static let slashWeekdayTokens: [String: String] = [
        "su": "SU", "sun": "SU", "sunday": "SU", "sundays": "SU",
        "m": "MO", "mo": "MO", "mon": "MO", "monday": "MO", "mondays": "MO",
        "t": "TU", "tu": "TU", "tue": "TU", "tues": "TU", "tuesday": "TU", "tuesdays": "TU",
        "w": "WE", "we": "WE", "wed": "WE", "weds": "WE", "wednesday": "WE", "wednesdays": "WE",
        "r": "TH", "th": "TH", "thu": "TH", "thur": "TH", "thurs": "TH", "thursday": "TH", "thursdays": "TH",
        "f": "FR", "fr": "FR", "fri": "FR", "friday": "FR", "fridays": "FR",
        "sa": "SA", "sat": "SA", "saturday": "SA", "saturdays": "SA",
    ]
    private static let meetingPrepositions: Set<String> = ["at", "@", "in", "on", "via"]
    private static let meetingServiceWords: Set<String> = ["zoom", "meet", "teams", "webex", "facetime", "whereby", "jitsi"]
    private static let cities = ["london": "Europe/London", "paris": "Europe/Paris", "berlin": "Europe/Berlin", "amsterdam": "Europe/Amsterdam",
                                 "lisbon": "Europe/Lisbon", "dublin": "Europe/Dublin", "madrid": "Europe/Madrid", "rome": "Europe/Rome",
                                 "zurich": "Europe/Zurich", "stockholm": "Europe/Stockholm", "warsaw": "Europe/Warsaw",
                                 "athens": "Europe/Athens", "helsinki": "Europe/Helsinki", "dubai": "Asia/Dubai",
                                 "tokyo": "Asia/Tokyo", "seoul": "Asia/Seoul", "taipei": "Asia/Taipei",
                                 "shanghai": "Asia/Shanghai", "beijing": "Asia/Shanghai", "singapore": "Asia/Singapore",
                                 "sydney": "Australia/Sydney", "melbourne": "Australia/Sydney",
                                 "auckland": "Pacific/Auckland", "wellington": "Pacific/Auckland",
                                 "honolulu": "Pacific/Honolulu", "anchorage": "America/Anchorage",
                                 "nyc": "America/New_York", "new york": "America/New_York", "boston": "America/New_York",
                                 "chicago": "America/Chicago", "austin": "America/Chicago", "denver": "America/Denver",
                                 "sf": "America/Los_Angeles", "san francisco": "America/Los_Angeles",
                                 "la": "America/Los_Angeles", "los angeles": "America/Los_Angeles", "seattle": "America/Los_Angeles",
                                 "vancouver": "America/Vancouver", "toronto": "America/Toronto", "montreal": "America/Toronto",
                                 "mexico city": "America/Mexico_City", "sao paulo": "America/Sao_Paulo",
                                 "hong kong": "Asia/Hong_Kong", "bangalore": "Asia/Kolkata", "bengaluru": "Asia/Kolkata",
                                 "mumbai": "Asia/Kolkata", "delhi": "Asia/Kolkata", "india": "Asia/Kolkata"]
    private static let joining: Set<String> = ["with", "w/", "at", "@", "in", "on", "and", "&", "for", "from", "-", "by"]
    private static let streetWords: Set<String> = ["st", "street", "ave", "avenue", "blvd", "boulevard", "rd", "road", "dr", "drive",
                                                   "ln", "lane", "way", "pl", "place", "ct", "court", "pkwy", "parkway", "hwy", "highway",
                                                   "ter", "terrace", "cir", "circle", "sq", "square", "broadway"]
    private static let emailRe = try! NSRegularExpression(pattern: #"^[^@\s]+@[^@\s]+\.[a-z]{2,}$"#)

    private static func words(_ text: String, kept: [Range<String.Index>]) -> [Word] {
        var out: [Word] = []
        var i = text.startIndex
        while i < text.endIndex {
            guard !text[i].isWhitespace else { i = text.index(after: i); continue }
            var j = i
            while j < text.endIndex, !text[j].isWhitespace { j = text.index(after: j) }
            let raw = String(text[i..<j])
            var key = raw.lowercased()
            for (a, b) in [("–", "-"), ("—", "-"), ("a.m.", "am"), ("p.m.", "pm")] { key = key.replacingOccurrences(of: a, with: b) }
            let comma = key.hasSuffix(",")
            while let last = key.last, ",;.!?".contains(last), key.count > 1 { key.removeLast() }
            let r = i..<j
            out.append(Word(range: r, raw: raw, key: key, comma: comma, kept: kept.contains { $0.overlaps(r) }))
            i = j
        }
        return out
    }

    public func parse(_ text: String, keepingAsTitle kept: [Range<String.Index>] = [], drawnRange: Range<Date>? = nil) -> Result {
        let w = Self.words(text, kept: kept)
        // A grid selection is an exact interval. Its editable shorthand omits the year and can be in the past.
        // As soon as the time words change, read them like any other line.
        let prefix = drawnRange.flatMap { range -> Range<String.Index>? in
            let phrase = Self.phrase(start: range.lowerBound, end: range.upperBound, calendar: calendar)
            guard let r = text.range(of: phrase, options: .anchored),
                  r.upperBound == text.endIndex || text[r.upperBound].isWhitespace else { return nil }
            return r
        }
        let firstFree = w.firstIndex { !$0.kept && $0.range.lowerBound >= (prefix?.upperBound ?? text.startIndex) }
        var day: TimeText.Day?, lastDay: TimeText.Day?, daysAhead: [TimeText.Span]?, startsIn: TimeInterval?
        var start: TimeText.Clock?, end: TimeText.Clock?, spans: [TimeText.Span] = [], zone: TimeZone?
        var explicitAllDay = false
        var place: String?, meetingLink: String?, guests: [Guest] = [], rep: Repeat?, until: TimeText.Day?, count: Int?
        var video: String?, calendarName: String?, alert: TimeInterval?
        var tokens: [Token] = [], titleWords: [Int] = []

        func key(_ j: Int) -> String? { j < w.count && !w[j].kept ? w[j].key : nil }
        let hasDay = { day != nil || daysAhead != nil }

        // A run of lengths from j: "45m", "1h30m", "2 hours", "1 hour 15 min", "an hour" (after "for" only).
        func spanRun(_ j: Int, articles: Bool) -> ([TimeText.Span], Int)? {
            var out: [TimeText.Span] = [], k = j
            while let t = key(k) {
                if let s = TimeText.spans(t) { out += s; k += 1; continue }
                let n = (articles && (t == "a" || t == "an")) ? 1 : Double(t)
                if let n, let u = key(k + 1).flatMap({ TimeText.units[$0] }) { out.append((n, u)); k += 2; continue }
                break
            }
            return out.isEmpty ? nil : (out, k - j)
        }

        func weekdayCode(_ t: String) -> String? {
            if let plural = Self.pluralWeekdays[t] { return plural }
            let name = t.count > 3 && t.hasSuffix("s") && t != "tues" && t != "weds" && t != "thurs" ? String(t.dropLast()) : t
            return TimeText.name(name, in: TimeText.weekdays).map { Self.weekdayCodes[$0] }
        }

        func expandWeekdayRange(from startCode: String, to endCode: String) -> [String]? {
            guard startCode != endCode,
                  let a = Self.weekdayCodes.firstIndex(of: startCode),
                  let b = Self.weekdayCodes.firstIndex(of: endCode) else { return nil }
            var out: [String] = []
            var idx = a
            while true {
                out.append(Self.weekdayCodes[idx])
                if idx == b { break }
                idx = (idx + 1) % 7
            }
            return out
        }

        /// Compact or slash-delimited multi-weekday bundles: "mwf", "tth", "m/w/f", "mon/wed/fri", "tue/thu".
        func weekdayBundle(_ t: String) -> [String]? {
            if let preset = Self.weekdayBundles[t] { return preset }
            guard t.contains("/") else { return nil }
            let parts = t.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2 else { return nil }
            var out: [String] = []
            for p in parts {
                guard let code = Self.slashWeekdayTokens[p] else { return nil }
                if !out.contains(code) { out.append(code) }
            }
            return out.count >= 2 ? out : nil
        }

        /// Hyphenated weekday range: "mon-fri", "tue-thu", "saturday-sunday".
        func weekdayHyphenRange(_ t: String) -> [String]? {
            guard t.contains("-") else { return nil }
            let parts = t.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, let a = weekdayCode(parts[0]), let b = weekdayCode(parts[1]) else { return nil }
            return expandWeekdayRange(from: a, to: b)
        }

        /// Reads one or more weekdays (lists, slash bundles, or optional ranges) starting at `startIdx`.
        func readWeekdayList(_ startIdx: Int, allowRange: Bool) -> (days: [String], count: Int, hasPluralOrBundle: Bool)? {
            guard let first = key(startIdx) else { return nil }
            var out: [String] = []
            var j = startIdx
            var strong = false
            if let b = weekdayBundle(first) {
                out = b; j += 1; strong = true
            } else if allowRange, let r = weekdayHyphenRange(first) {
                out = r; j += 1; strong = true
            } else if let code = weekdayCode(first) {
                out = [code]; j += 1; strong = Self.pluralWeekdays[first] != nil
            } else {
                return nil
            }
            if allowRange, out.count == 1, let sep = key(j), ["to", "through", "thru", "-"].contains(sep),
               let endTok = key(j + 1), let endCode = weekdayCode(endTok),
               let expanded = expandWeekdayRange(from: out[0], to: endCode) {
                return (expanded, j + 2 - startIdx, true)
            }
            while true {
                if w[j - 1].comma, let nextTok = key(j) {
                    if (nextTok == "and" || nextTok == "&"), let after = key(j + 1), let c = weekdayCode(after) {
                        if !out.contains(c) { out.append(c) }
                        if Self.pluralWeekdays[after] != nil { strong = true }
                        j += 2; continue
                    }
                    if let c = weekdayCode(nextTok) {
                        if !out.contains(c) { out.append(c) }
                        if Self.pluralWeekdays[nextTok] != nil { strong = true }
                        j += 1; continue
                    }
                }
                if let sep = key(j), sep == "and" || sep == "&", let after = key(j + 1), let c = weekdayCode(after) {
                    if !out.contains(c) { out.append(c) }
                    if Self.pluralWeekdays[after] != nil { strong = true }
                    j += 2; continue
                }
                break
            }
            return (out, j - startIdx, strong || out.count >= 2)
        }

        func repeatNumber(_ t: String?) -> Int? {
            guard let t else { return nil }
            if let n = Int(t), (2...99).contains(n) { return n }
            return Self.numberWords[t]
        }

        func ordinalDayNumber(_ t: String) -> Int? {
            guard ["st", "nd", "rd", "th"].contains(where: { t.hasSuffix($0) && t.count > 2 }) else { return nil }
            return TimeText.dayNumber(t)
        }

        func skipOfMonth(_ idx: Int) -> Int {
            guard key(idx) == "of" else { return idx }
            if let next = key(idx + 1), ["the", "every", "each"].contains(next), key(idx + 2) == "month" { return idx + 3 }
            if key(idx + 1) == "month" { return idx + 2 }
            return idx
        }

        // Keep invalid numeric days in the match so resolve rejects the whole date instead of losing it.
        func dateNumber(_ t: String) -> Int? {
            if t.count <= 2, t.allSatisfy(\.isNumber) { return Int(t) }
            return TimeText.dayNumber(t)
        }

        // Both ends of a range use the single-date grammar. Only the second may omit its month.
        func date(_ i: Int, defaultMonth: Int? = nil) -> (TimeText.Day, Int)? {
            guard let t = key(i) else { return nil }
            if let d = TimeText.slashDate(t) {
                if case let .date(m, day, nil) = d, let year = TimeText.year(key(i + 1)) {
                    return (.date(month: m, day: day, year: year), 2)
                }
                return (d, 1)
            }
            let month: Int, number: Int, n: Int
            if let m = TimeText.name(t, in: TimeText.months), let d = key(i + 1).flatMap(dateNumber) {
                (month, number, n) = (m + 1, d, 2)
            } else if let d = dateNumber(t), let m = key(i + 1).flatMap({ TimeText.name($0, in: TimeText.months) }) {
                (month, number, n) = (m + 1, d, 2)
            } else if let defaultMonth, let d = dateNumber(t) {
                // "Dec 8 – 9 am" is a date and a time.
                if let half = key(i + 1), ["am", "pm", "a", "p"].contains(half) { return nil }
                (month, number, n) = (defaultMonth, d, 1)
            } else { return nil }
            let year = TimeText.year(key(i + n))
            return (.date(month: month, day: number, year: year), n + (year == nil ? 0 : 1))
        }

        // Match the whole range before committing to a year for the first day.
        func matchDay(_ i: Int) -> Match? {
            guard let word = key(i) else { return nil }
            let j = ["from", "on", "this", "starting", "beginning"].contains(word) ? i + 1 : i
            guard let t = key(j) else { return nil }
            // An explicit date can qualify a weekday ("Friday, Dec 11").
            let dateOK = if case .weekday = day { daysAhead == nil } else { !hasDay() }
            if dateOK, let m = TimeText.name(t, in: TimeText.months), let days = key(j + 1), days.contains("-") {
                let parts = days.split(separator: "-", omittingEmptySubsequences: false)
                if parts.count == 2, let a = dateNumber(String(parts[0])), let b = dateNumber(String(parts[1])) {
                    let y = TimeText.year(key(j + 2))
                    return Match(kind: .day, count: j - i + (y == nil ? 2 : 3),
                                 effect: .day(.date(month: m + 1, day: a, year: y), through: .date(month: m + 1, day: b, year: y)))
                }
            }
            if dateOK, let (first, n) = date(j), case let .date(m, d, y) = first {
                if let sep = key(j + n), ["to", "through", "thru", "-"].contains(sep),
                   let (last, k) = date(j + n + 1, defaultMonth: m), case let .date(m2, d2, y2) = last {
                    // "Dec 30 to Jan 2 2027" starts in 2026. Never change a year the user typed.
                    let rollover = m2 < m ? 1 : 0
                    let firstYear = y ?? y2.map { $0 - rollover }
                    let lastYear = y2 ?? ((y ?? calendar.component(.year, from: now)) + rollover)
                    return Match(kind: .day, count: j - i + n + 1 + k,
                                 effect: .day(.date(month: m, day: d, year: firstYear), through: .date(month: m2, day: d2, year: lastYear)))
                }
                if word != "from" { return Match(kind: .day, count: j - i + n, effect: .day(first)) }
            }
            guard word != "from", !hasDay() else { return nil }
            var found: (TimeText.Day, Int)?
            if let d = TimeText.days[t] { found = (d, 1) }
            else if t == "next", let n = key(j + 1) {
                if n == "week" { found = (.nextWeek, 2) } else if let wd = TimeText.name(n, in: TimeText.weekdays) { found = (.weekday(wd + 1, next: true), 2) }
            } else if let wd = TimeText.name(t, in: TimeText.weekdays) { found = (.weekday(wd + 1, next: false), 1) }
            guard let (d, n) = found else { return nil }
            return Match(kind: .day, count: j - i + n, effect: .day(d))
        }

        // A time: "3pm", "15:00", "240", "noon", "10-10:30", "240 to 330", "3 to 4", "at 2". A bare number needs context.
        func matchTime(_ i: Int, after: Kind?) -> Match? {
            guard start == nil, startsIn == nil else { return nil }
            var j = i, fillerWord: String?
            if let t = key(j), ["at", "@", "from", "by"].contains(t) { fillerWord = t; j += 1 }
            guard let t = key(j) else { return nil }
            let context = fillerWord != nil || after == .day || after == .repeat
            func bare(_ s: String) -> Bool { s.allSatisfy(\.isNumber) }
            // Leave durations ("tomorrow 120 min", "fri 2 hours") to `matchLength`.
            if bare(t), let next = key(j + 1), TimeText.units[next] != nil { return nil }
            let parts = t.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2, let a = TimeText.clock(parts[0]), var b = TimeText.clock(parts[1]) {
                var used = 1
                if !b.explicit, let half = key(j + 1), ["am", "pm"].contains(half), let c = TimeText.clock(parts[1] + half) { b = c; used = 2 }
                let bareRange = bare(parts[0]) && bare(parts[1]) && used == 1
                guard context || !bareRange || matchDay(j + used) != nil || matchRepeat(j + used) != nil else { return nil }
                return Match(kind: .time, count: j - i + used, effect: .clock(a, b))
            }
            guard var c = TimeText.clock(t) else { return nil }
            var used = 1
            if !c.explicit, let half = key(j + 1), ["am", "pm", "a", "p"].contains(half), let both = TimeText.clock(t + half) { c = both; used = 2 }
            let startHasQualifier = !bare(t) || used > 1
            var e: TimeText.Clock?
            var endHasQualifier = false
            if let sep = key(j + used), ["to", "until", "til", "-"].contains(sep), let endRaw = key(j + used + 1), var c2 = TimeText.clock(endRaw) {
                var more = 2
                if !c2.explicit, let half = key(j + used + 2), ["am", "pm"].contains(half), let both = TimeText.clock(endRaw + half) { c2 = both; more = 3 }
                e = c2
                endHasQualifier = !bare(endRaw) || more > 2
                used += more
            }
            // Leave street addresses ("at 330 Main St", "@ 1230 Market Ave") to `matchPlace`.
            if let fillerWord, (fillerWord == "at" || fillerWord == "@"), bare(t), t.count >= 3, used == 1, e == nil {
                if key(j + 1) == "broadway"
                    || key(j + 2).map({ Self.streetWords.contains($0) }) == true
                    || key(j + 3).map({ Self.streetWords.contains($0) }) == true {
                    return nil
                }
            }
            guard context || startHasQualifier || (e != nil && (endHasQualifier || matchDay(j + used) != nil || matchRepeat(j + used) != nil)) else { return nil }
            return Match(kind: .time, count: j - i + used, effect: .clock(c, e))
        }

        // A zone right after a time ("3pm ET", "9am london", "10am new york", "3pm UTC+5:30"), or an abbreviation/offset anywhere after one.
        func matchZone(_ i: Int, after: Kind?) -> Match? {
            guard zone == nil, start != nil || startsIn != nil, let t = key(i) else { return nil }
            if let z = TimeText.timeZone(t) { return Match(kind: .zone, count: 1, effect: .zone(z)) }
            guard after == .time else { return nil }
            if let n = key(i + 1), let z = Self.cities[t + " " + n].flatMap(TimeZone.init(identifier:)) { return Match(kind: .zone, count: 2, effect: .zone(z)) }
            if let z = Self.cities[t].flatMap(TimeZone.init(identifier:)) { return Match(kind: .zone, count: 1, effect: .zone(z)) }
            return nil
        }

        // "all day" or "all-day": forces an all-day event and keeps those words out of the title.
        func matchAllDay(_ i: Int) -> Match? {
            guard !explicitAllDay, let t = key(i) else { return nil }
            if t == "all-day" || t == "allday" { return Match(kind: .time, count: 1, effect: .allDay) }
            if t == "all", key(i + 1) == "day" { return Match(kind: .time, count: 2, effect: .allDay) }
            return nil
        }

        func matchLength(_ i: Int) -> Match? {
            guard end == nil else { return nil }
            let filler = key(i) == "for"
            guard let (s, n) = spanRun(filler ? i + 1 : i, articles: filler) else { return nil }
            return Match(kind: .length, count: n + (filler ? 1 : 0), effect: .length(s))
        }

        // "in 2 hours" starts then; "in 3 days" is a day.
        func matchRelative(_ i: Int) -> Match? {
            guard key(i) == "in", start == nil, startsIn == nil, !hasDay(), let (s, n) = spanRun(i + 1, articles: true) else { return nil }
            if s.allSatisfy({ TimeText.isCalendarUnit($0.unit) }) { return Match(kind: .day, count: n + 1, effect: .daysAhead(s)) }
            if s.allSatisfy({ !TimeText.isCalendarUnit($0.unit) }), let secs = TimeText.seconds(s), secs > 0 { return Match(kind: .time, count: n + 1, effect: .startsIn(secs)) }
            return nil
        }

        func matchEmail(_ i: Int) -> Match? {
            guard let t = key(i), t.contains("@"), t.count > 3,
                  Self.emailRe.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil else { return nil }
            let found = contacts(t)
            let contact = found.first { $0.email.lowercased() == t } ?? Contact(name: nil, email: t)
            return Match(kind: .guest, count: 1, effect: .email(Guest(typed: t, range: w[i].range, candidates: [contact], chosen: contact)))
        }

        func matchCalendar(_ i: Int) -> Match? {
            guard calendarName == nil, let t = key(i), t.hasPrefix("/"), t.count > 1,
                  t.dropFirst().allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
            // Extend only while the next word narrows a real name. Leave dates and other title words alone.
            var name = String(w[i].raw.dropFirst()).trimmingCharacters(in: .punctuationCharacters)
            var count = 1, j = i + 1
            var prefix = Self.calendarKey(name)
            guard !prefix.isEmpty else { return nil }
            var candidates = calendarNames.map(Self.calendarKey).filter { $0.hasPrefix(prefix) }
            while !candidates.isEmpty, let next = key(j), !next.hasPrefix("/") {
                if next == "-" { j += 1; continue }
                let part = Self.calendarKey(next)
                guard !part.isEmpty else { break }
                prefix += " " + part
                candidates.removeAll { !$0.hasPrefix(prefix) }
                guard !candidates.isEmpty else { break }
                name = String(text[w[i].range.lowerBound..<w[j].range.upperBound].dropFirst()).trimmingCharacters(in: .punctuationCharacters)
                count = j - i + 1
                j += 1
            }
            return Match(kind: .calendar, count: count, effect: .calendar(name))
        }

        // "alert 30m", "remind 1d", "remind me 1 hour before".
        func matchAlert(_ i: Int) -> Match? {
            guard alert == nil, let t = key(i), ["alert", "remind", "reminder"].contains(t) else { return nil }
            var j = i + 1
            if key(j) == "me" { j += 1 }
            guard let (s, n) = spanRun(j, articles: true), let secs = TimeText.seconds(s) else { return nil }
            j += n
            if key(j) == "before" { j += 1 }
            return Match(kind: .alert, count: j - i, effect: .alert(secs))
        }

        // "every weekday", "on Thursdays", "Thursdays", "biweekly on Mon and Wed", "every 3rd thu", "on the 1st of every month",
        // "monthly on the last day", "quarterly", "once a week on Fri", "repeats every 2 weeks", "M/W/F", "every Mon-Fri".
        func matchRepeat(_ i: Int) -> Match? {
            guard rep == nil, let firstWord = key(i) else { return nil }
            var j = i
            let hasIntro = ["repeat", "repeats", "repeating", "recurring"].contains(firstWord)
            if hasIntro { j += 1 }
            guard let t = key(j) else { return nil }
            var r = Repeat()

            func parseEvery(from startAt: Int, strictFallback: Bool) -> Int? {
                var k = startAt
                if key(k) == "single" { k += 1 }
                else if key(k) == "other" { r.interval = 2; k += 1 }
                else if let n = repeatNumber(key(k)) { r.interval = n; k += 1 }
                else if let ord = key(k).flatMap({ Self.ordinalIntervals[$0] }),
                        let nextU = key(k + 1),
                        ["day", "days", "week", "weeks", "wk", "wks", "month", "months", "mo", "mos", "year", "years", "yr", "yrs", "quarter", "quarters"].contains(nextU) {
                    r.interval = ord; k += 1
                }
                guard let u = key(k) else {
                    if strictFallback { r.unreadable = true; return k }
                    return nil
                }
                switch u {
                case "day", "days": r.freq = "DAILY"; return k + 1
                case "weekday", "weekdays", "workday", "workdays": r.freq = "WEEKLY"; r.byDay = ["MO", "TU", "WE", "TH", "FR"]; return k + 1
                case "business":
                    if let next = key(k + 1), next == "day" || next == "days" {
                        r.freq = "WEEKLY"; r.byDay = ["MO", "TU", "WE", "TH", "FR"]; return k + 2
                    }
                    if strictFallback { r.unreadable = true; return k + 1 }
                    return nil
                case "weekend", "weekends": r.freq = "WEEKLY"; r.byDay = ["SA", "SU"]; return k + 1
                case "week", "weeks", "wk", "wks": r.freq = "WEEKLY"; return k + 1
                case "month", "months", "mo", "mos": r.freq = "MONTHLY"; return k + 1
                case "quarter", "quarters": r.freq = "MONTHLY"; r.interval *= 3; return k + 1
                case "year", "years", "yr", "yrs": r.freq = "YEARLY"; return k + 1
                default:
                    if u == "last", key(k + 1) == "day", r.interval == 1 {
                        r.freq = "MONTHLY"; r.byMonthDay = -1
                        return skipOfMonth(k + 2)
                    }
                    if let ord = Self.ordinals[u], r.interval == 1, let code = key(k + 1).flatMap(weekdayCode) {
                        let next = k + 2
                        if key(next) == "of", let mTok = key(next + 1), let m = TimeText.name(mTok, in: TimeText.months) {
                            r.freq = "YEARLY"; r.byMonth = m + 1; r.byDay = ["\(ord)\(code)"]; return next + 2
                        }
                        r.freq = "MONTHLY"; r.byDay = ["\(ord)\(code)"]
                        return skipOfMonth(next)
                    }
                    if r.interval == 1, let d = ordinalDayNumber(u) {
                        if key(k + 1) == "of", let mTok = key(k + 2), let m = TimeText.name(mTok, in: TimeText.months) {
                            r.freq = "YEARLY"; r.byMonth = m + 1; r.byMonthDay = d; return k + 3
                        }
                        r.freq = "MONTHLY"; r.byMonthDay = d
                        return skipOfMonth(k + 1)
                    }
                    if r.interval == 1, let m = TimeText.name(u, in: TimeText.months), let d = key(k + 1).flatMap(TimeText.dayNumber) {
                        r.freq = "YEARLY"; r.byMonth = m + 1; r.byMonthDay = d; return k + 2
                    }
                    if let list = readWeekdayList(k, allowRange: true) {
                        r.freq = "WEEKLY"; r.byDay = list.days; return k + list.count
                    }
                    if strictFallback {
                        r.unreadable = true
                        if u.allSatisfy(\.isLetter), !Self.joining.contains(u) { return k + 1 }
                        return k
                    }
                    return nil
                }
            }

            func parseOfEveryMonth(from startAt: Int) -> Int? {
                var k = startAt
                if key(k) == "the" { k += 1 }
                guard let tok = key(k) else { return nil }
                func everyMonthSuffix(_ pos: Int) -> Int? {
                    guard key(pos) == "of", let q = key(pos + 1), (q == "every" || q == "each"), key(pos + 2) == "month" else { return nil }
                    return pos + 3
                }
                if tok == "last", key(k + 1) == "day", let endPos = everyMonthSuffix(k + 2) {
                    r.freq = "MONTHLY"; r.byMonthDay = -1; return endPos
                }
                if let ord = Self.ordinals[tok], let code = key(k + 1).flatMap(weekdayCode), let endPos = everyMonthSuffix(k + 2) {
                    r.freq = "MONTHLY"; r.byDay = ["\(ord)\(code)"]; return endPos
                }
                if let d = TimeText.dayNumber(tok), let endPos = everyMonthSuffix(k + 1) {
                    r.freq = "MONTHLY"; r.byMonthDay = d; return endPos
                }
                return nil
            }

            var allowDirectWeekday = false
            switch t {
            case "daily": r.freq = "DAILY"; j += 1
            case "weekly": r.freq = "WEEKLY"; j += 1; allowDirectWeekday = true
            case "biweekly", "bi-weekly", "fortnightly": r.freq = "WEEKLY"; r.interval = 2; j += 1; allowDirectWeekday = true
            case "monthly": r.freq = "MONTHLY"; j += 1
            case "bimonthly", "bi-monthly": r.freq = "MONTHLY"; r.interval = 2; j += 1
            case "quarterly": r.freq = "MONTHLY"; r.interval = 3; j += 1
            case "semiannually", "semi-annually", "biannually", "bi-annually": r.freq = "MONTHLY"; r.interval = 6; j += 1
            case "yearly", "annually": r.freq = "YEARLY"; j += 1
            case "weekdays": r.freq = "WEEKLY"; r.byDay = ["MO", "TU", "WE", "TH", "FR"]; j += 1
            case "weekends": r.freq = "WEEKLY"; r.byDay = ["SA", "SU"]; j += 1
            case "once":
                if key(j + 1) == "every" || key(j + 1) == "each", let endPos = parseEvery(from: j + 2, strictFallback: false) {
                    j = endPos
                } else if let prep = key(j + 1), (prep == "a" || prep == "per"), let u = key(j + 2) {
                    switch u {
                    case "day": r.freq = "DAILY"; j += 3
                    case "week", "wk": r.freq = "WEEKLY"; j += 3
                    case "month", "mo": r.freq = "MONTHLY"; j += 3
                    case "quarter": r.freq = "MONTHLY"; r.interval = 3; j += 3
                    case "year", "yr": r.freq = "YEARLY"; j += 3
                    default: return nil
                    }
                } else {
                    return nil
                }
            case "every":
                guard let endPos = parseEvery(from: j + 1, strictFallback: !hasIntro) else { return nil }
                j = endPos
            case "each":
                guard let endPos = parseEvery(from: j + 1, strictFallback: false) else { return nil }
                j = endPos
            case "on":
                let k = j + 1
                if key(k) == "weekdays" {
                    r.freq = "WEEKLY"; r.byDay = ["MO", "TU", "WE", "TH", "FR"]; j = k + 1
                } else if key(k) == "weekends" {
                    r.freq = "WEEKLY"; r.byDay = ["SA", "SU"]; j = k + 1
                } else if let endPos = parseOfEveryMonth(from: k) {
                    j = endPos
                } else if let list = readWeekdayList(k, allowRange: true), (list.hasPluralOrBundle || hasIntro) {
                    r.freq = "WEEKLY"; r.byDay = list.days; j = k + list.count
                } else {
                    return nil
                }
            default:
                if let endPos = parseOfEveryMonth(from: j) {
                    j = endPos
                } else if let list = readWeekdayList(j, allowRange: hasIntro), (list.hasPluralOrBundle || hasIntro) {
                    r.freq = "WEEKLY"; r.byDay = list.days; j += list.count
                } else {
                    return nil
                }
            }

            // Trailing qualifiers: "monthly on the 1st", "monthly on the last day", "monthly on the first mon",
            // "weekly on tue and thu", "every 2 weeks on thu", "yearly on Dec 25", "biweekly Thursdays".
            if key(j) == "on" {
                var k = j + 1
                if key(k) == "the" { k += 1 }
                if r.freq == "MONTHLY", r.byDay.isEmpty, r.byMonthDay == nil, let o = key(k) {
                    if o == "last", key(k + 1) == "day" { r.byMonthDay = -1; j = k + 2 }
                    else if let n = Self.ordinals[o], let code = key(k + 1).flatMap(weekdayCode) { r.byDay = ["\(n)\(code)"]; j = k + 2 }
                    else if let d = TimeText.dayNumber(o) { r.byMonthDay = d; j = k + 1 }
                } else if r.freq == "WEEKLY", r.byDay.isEmpty, let list = readWeekdayList(k, allowRange: true) {
                    r.byDay = list.days; j = k + list.count
                } else if r.freq == "YEARLY", r.byMonth == nil, r.byDay.isEmpty, r.byMonthDay == nil, let o = key(k) {
                    if let n = Self.ordinals[o], let code = key(k + 1).flatMap(weekdayCode),
                       key(k + 2) == "of", let mTok = key(k + 3), let m = TimeText.name(mTok, in: TimeText.months) {
                        r.byMonth = m + 1; r.byDay = ["\(n)\(code)"]; j = k + 4
                    } else if let m = TimeText.name(o, in: TimeText.months), let d = key(k + 1).flatMap(TimeText.dayNumber) {
                        r.byMonth = m + 1; r.byMonthDay = d; j = k + 2
                    } else if let d = TimeText.dayNumber(o), let mTok = key(k + 1), let m = TimeText.name(mTok, in: TimeText.months) {
                        r.byMonth = m + 1; r.byMonthDay = d; j = k + 2
                    }
                }
            } else if r.freq == "WEEKLY", r.byDay.isEmpty, let list = readWeekdayList(j, allowRange: false),
                      (allowDirectWeekday || list.hasPluralOrBundle) {
                r.byDay = list.days; j += list.count
            }
            return Match(kind: .repeat, count: j - i, effect: .repeat(r))
        }

        // "until june", "until dec 12", "until 12 dec", "until 6/30", "until fri", "through dec 12", "10 times", "for 6 sessions", "6x".
        func matchRepeatEnd(_ i: Int) -> Match? {
            guard let t = key(i) else { return nil }
            let isUntilWord = t == "until" || (rep != nil && ["through", "thru", "ending"].contains(t))
            if isUntilWord, until == nil, let u = key(i + 1) {
                if let (d, n) = date(i + 1) { return Match(kind: .repeat, count: 1 + n, effect: .until(d)) }
                if let m = TimeText.name(u, in: TimeText.months) {
                    let y = TimeText.year(key(i + 2))
                    return Match(kind: .repeat, count: y == nil ? 2 : 3, effect: .until(.month(m + 1, year: y)))
                }
                if rep != nil, let wd = TimeText.name(u, in: TimeText.weekdays) {
                    return Match(kind: .repeat, count: 2, effect: .until(.weekday(wd + 1, next: false)))
                }
            }
            if rep != nil, count == nil {
                if t.hasSuffix("x"), t.count > 1, let n = Int(t.dropLast()), (1...999).contains(n) {
                    return Match(kind: .repeat, count: 1, effect: .count(n))
                }
                var j = i
                if t == "for" { j += 1 }
                if let n = key(j).flatMap({ Int($0) }), (1...999).contains(n),
                   let unit = key(j + 1), ["times", "occurrences", "sessions"].contains(unit) {
                    return Match(kind: .repeat, count: j - i + 2, effect: .count(n))
                }
            }
            return nil
        }

        // A pasted or typed meeting URL ("https://us02web.zoom.us/j/...", "meet.google.com/abc-defg-hij", "at https://...", "on zoom https://...").
        func matchMeetingLink(_ i: Int) -> Match? {
            guard meetingLink == nil, let t = key(i) else { return nil }
            if let url = MeetingLink.normalizedMeetingURL(from: w[i].raw) {
                return Match(kind: .place, count: 1, effect: .meetingLink(url.absoluteString))
            }
            if Self.meetingPrepositions.contains(t), i + 1 < w.count, !w[i + 1].kept {
                if let url = MeetingLink.normalizedMeetingURL(from: w[i + 1].raw) {
                    return Match(kind: .place, count: 2, effect: .meetingLink(url.absoluteString))
                }
                if let svc = key(i + 1), Self.meetingServiceWords.contains(svc), i + 2 < w.count, !w[i + 2].kept,
                   let url = MeetingLink.normalizedMeetingURL(from: w[i + 2].raw) {
                    return Match(kind: .place, count: 3, effect: .meetingLink(url.absoluteString))
                }
            }
            if i != firstFree, Self.meetingServiceWords.contains(t), i + 1 < w.count, !w[i + 1].kept,
               let url = MeetingLink.normalizedMeetingURL(from: w[i + 1].raw) {
                return Match(kind: .place, count: 2, effect: .meetingLink(url.absoluteString))
            }
            return nil
        }

        func matchVideo(_ i: Int) -> Match? {
            guard video == nil, i != firstFree, let t = key(i), settings.videoWords.contains(t) else { return nil }
            return Match(kind: .video, count: 1, effect: .video(t))
        }

        // Everything but places and guests, which stop at any of these.
        func matchOther(_ i: Int, after: Kind?) -> Match? {
            let tries: [() -> Match?] = [{ matchEmail(i) }, { matchMeetingLink(i) }, { matchCalendar(i) }, { matchAlert(i) }, { matchRepeat(i) }, { matchRepeatEnd(i) },
                                         { matchAllDay(i) }, { matchRelative(i) }, { matchDay(i) }, { matchTime(i, after: after) }, { matchZone(i, after: after) },
                                         { matchLength(i) }, { matchVideo(i) }]
            for t in tries { if let m = t() { return m } }
            return nil
        }

        // "at Sightglass", "@ Tartine", "@Tartine", "in Room 4": up to the next recognized word or "with".
        func matchPlace(_ i: Int) -> Match? {
            guard place == nil, let t = key(i) else { return nil }
            var j = i, words: [String] = []
            if ["at", "@", "in"].contains(t) { j += 1 } else if t.hasPrefix("@"), t.count > 1 { words = [String(w[i].raw.dropFirst())]; j += 1 } else { return nil }
            while j < w.count, words.count < 8, let k = key(j), !["with", "w/", "at", "@"].contains(k), matchOther(j, after: .place) == nil {
                words.append(w[j].raw); j += 1
                if w[j - 1].comma { break }
            }
            guard !words.isEmpty else { return nil }
            let text = words.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ",;"))
            return Match(kind: .place, count: j - i, effect: .place(text))
        }

        // "with Priya", "w/ Sam and Dana", "with Sam, Dana and lee@example.com". Names stay in the title; addresses don't.
        func matchGuests(_ i: Int) -> Match? {
            guard let t = key(i), t == "with" || t == "w/" else { return nil }
            var j = i + 1, parts: [[Int]] = [[]]
            while j < w.count, j - i <= 10, let k = key(j), !["with", "w/", "at", "@", "in"].contains(k) {
                if k == "and" || k == "&" { parts.append([]); j += 1; continue }
                if matchEmail(j) == nil, matchOther(j, after: .guest) != nil { break }
                parts[parts.count - 1].append(j)
                if w[j].comma { parts.append([]) }
                j += 1
            }
            var found: [Guest] = [], title: [Int] = [i]
            for part in parts {
                var k = 0
                while k < part.count {
                    if case let .email(g)? = matchEmail(part[k]).map(\.effect) { found.append(g); k += 1; continue }
                    var matched = false
                    for len in stride(from: min(3, part.count - k), through: 1, by: -1) {
                        let idx = Array(part[k..<(k + len)])
                        let name = idx.map { w[$0].raw }.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ",;"))
                        let c = contacts(name)
                        guard !c.isEmpty else { continue }
                        found.append(Guest(typed: name, range: w[idx.first!].range.lowerBound..<w[idx.last!].range.upperBound, candidates: c, chosen: c.count == 1 ? c[0] : nil))
                        title += idx; k += len; matched = true
                        break
                    }
                    if !matched { title.append(part[k]); k += 1 }
                }
            }
            guard !found.isEmpty else { return nil }
            // Joining words between names stay in the title.
            for x in (i + 1)..<j where !title.contains(x) && matchEmail(x) == nil { title.append(x) }
            return Match(kind: .guest, count: j - i, effect: .guests(found, title: title.sorted()))
        }

        var i = 0, last: Kind?
        while i < w.count {
            guard !w[i].kept, let m = matchOther(i, after: last) ?? matchPlace(i) ?? matchGuests(i) else {
                titleWords.append(i); last = nil; i += 1; continue
            }
            let r = w[i].range.lowerBound..<w[i + m.count - 1].range.upperBound
            switch m.effect {
            case let .day(d, through):
                day = d
                lastDay = through
                tokens.append(Token(kind: .day, range: r))
            case let .daysAhead(s): daysAhead = s; tokens.append(Token(kind: .day, range: r))
            case let .startsIn(s): startsIn = s; tokens.append(Token(kind: .time, range: r))
            case let .clock(s, e): start = s; end = e; tokens.append(Token(kind: .time, range: r))
            case .allDay: explicitAllDay = true; tokens.append(Token(kind: .time, range: r))
            case let .length(s): spans += s; tokens.append(Token(kind: .length, range: r))
            case let .zone(z): zone = z; tokens.append(Token(kind: .zone, range: r))
            case let .place(p): place = p; tokens.append(Token(kind: .place, range: r))
            case let .meetingLink(url): meetingLink = url; tokens.append(Token(kind: .place, range: r))
            case let .guests(g, title):
                guests += g; titleWords += title
                tokens += g.map { Token(kind: .guest, range: $0.range) }
            case let .email(g): guests.append(g); tokens.append(Token(kind: .guest, range: r))
            case let .repeat(x): rep = x; tokens.append(Token(kind: .repeat, range: r))
            case let .until(d): until = d; tokens.append(Token(kind: .repeat, range: r))
            case let .count(n): count = n; tokens.append(Token(kind: .repeat, range: r))
            case let .video(v): video = v; tokens.append(Token(kind: .video, range: r))
            case let .calendar(c): calendarName = c; tokens.append(Token(kind: .calendar, range: r))
            case let .alert(a): alert = a; tokens.append(Token(kind: .alert, range: r))
            }
            last = m.kind
            i += m.count
        }

        // Title: leftover words in order, without joining words left hanging at either end.
        var left = titleWords.sorted()
        while let f = left.first, Self.joining.contains(w[f].key) { left.removeFirst() }
        while let l = left.last, Self.joining.contains(w[l].key) { left.removeLast() }
        var title = left.map { w[$0].raw }.joined(separator: " ")
        while let c = title.last, ",;:-".contains(c) { title.removeLast() }

        let effectiveLink = meetingLink ?? (video != nil ? settings.videoLink : nil)
        let resolvedPlace: String?
        switch (place, effectiveLink) {
        case let (p?, l?): resolvedPlace = "\(p) · \(l)"
        case let (p?, nil): resolvedPlace = p
        case let (nil, l?): resolvedPlace = l
        case (nil, nil): resolvedPlace = nil
        }

        var result = Result(text: text, title: title, tokens: tokens.sorted { $0.range.lowerBound < $1.range.lowerBound }, keptAsTitle: w.filter(\.kept).map(\.range),
                            start: nil, end: nil, isAllDay: false, timeZone: zone, place: resolvedPlace, guests: guests, recurrence: nil,
                            repeatNeedsEditor: rep?.unreadable == true, video: video, videoLink: effectiveLink, calendar: calendarName, alert: alert, problem: nil)
        if rep == nil, until != nil || count != nil { result.repeatNeedsEditor = true }
        result.defaultAlert = settings.defaultAlert

        // When.
        var cal = calendar
        if let zone { cal.timeZone = zone }
        let today = cal.startOfDay(for: now)
        let lengthWord = left.lazy.compactMap { settings.wordLengths[w[$0].key] }.first

        func fits(_ d: Date) -> Bool {
            guard let rep, rep.freq != nil else { return true }
            if let month = rep.byMonth, cal.component(.month, from: d) != month { return false }
            let wd = Self.weekdayCodes[cal.component(.weekday, from: d) - 1]
            let dom = cal.component(.day, from: d)
            let daysIn = cal.range(of: .day, in: .month, for: d)?.count ?? 31
            if let n = rep.byMonthDay {
                return n < 0 ? dom == daysIn + 1 + n : dom == n
            }
            if rep.byDay.isEmpty { return true }
            return rep.byDay.contains { code in
                guard code.count > 2 else { return code == wd }
                guard code.hasSuffix(wd), let n = Int(code.dropLast(2)) else { return false }
                return n > 0 ? (dom - 1) / 7 + 1 == n : dom + 7 > daysIn
            }
        }

        if let drawnRange, prefix != nil, zone == nil {
            if explicitAllDay {
                let d = cal.startOfDay(for: drawnRange.lowerBound)
                result.isAllDay = true
                result.start = d
                result.end = cal.date(byAdding: .day, value: 1, to: d)
            } else {
                result.start = drawnRange.lowerBound
                result.end = drawnRange.upperBound
            }
        } else if let day, let lastDay {
            result.isAllDay = true
            guard let first = TimeText.resolve(day, today: today, cal),
                  let last = TimeText.resolve(lastDay, today: today, cal),
                  let end = cal.date(byAdding: .day, value: 1, to: last) else { result.problem = .unreadable; return result }
            guard first <= last, (explicitAllDay || (start == nil && startsIn == nil)), spans.isEmpty else { result.problem = .badDateRange; return result }
            result.start = first
            result.end = end
            if first < today { result.problem = .past(nextYear: nil) }
        } else if let startsIn, !explicitAllDay {
            let s = now.addingTimeInterval(startsIn)
            result.start = s
            result.end = s.addingTimeInterval(TimeText.seconds(spans).flatMap { $0 > 0 ? $0 : nil } ?? lengthWord ?? settings.defaultLength)
        } else {
            // The day typed, or the first that fits the repeat, or today.
            var typed: Date?, nextYear: Date?
            if let daysAhead {
                typed = TimeText.calendarOffset(daysAhead, from: today, cal)
            } else if let day {
                guard let d = TimeText.resolve(day, today: today, cal) else { result.problem = .unreadable; return result }
                typed = d
                if case let .date(_, _, year) = day, year == nil { nextYear = cal.date(byAdding: .year, value: 1, to: d) }
            }
            let effectiveStart: TimeText.Clock?
            if explicitAllDay {
                effectiveStart = nil
            } else if let s = start {
                effectiveStart = day == .tonight ? TimeText.eveningBias(s) : s
            } else if day == .tonight {
                effectiveStart = (TimeText.tonightHour, 0, true)
            } else {
                effectiveStart = nil
            }
            let effectiveEnd: TimeText.Clock? = explicitAllDay ? nil : end.map { day == .tonight ? TimeText.eveningBias($0) : $0 }
            let clock: (start: (Int, Int), end: (Int, Int)?)? = effectiveStart.map { s in
                if let effectiveEnd { let both = TimeText.settle(s, effectiveEnd); return (both.start, both.end) }
                return (TimeText.settle(s), nil)
            }
            func at(_ d: Date) -> Date? { clock.flatMap { cal.date(bySettingHour: $0.start.0, minute: $0.start.1, second: 0, of: d) } ?? d }
            var first: Date?
            if let typed {
                let begin = at(typed)
                let passed = clock == nil ? typed < today : (begin ?? typed) <= now
                if passed {
                    result.problem = .past(nextYear: nextYear.flatMap { at($0) })
                }
                first = begin
            } else {
                for n in 0..<1500 {
                    guard let d = cal.date(byAdding: .day, value: n, to: today), fits(d), let b = at(d) else { continue }
                    if clock == nil || b > now { first = b; break }
                }
            }
            guard let begin = first else { result.problem = .unreadable; return result }
            result.start = begin
            if let clock {
                if let e = clock.end {
                    guard var stop = cal.date(bySettingHour: e.0, minute: e.1, second: 0, of: begin) else { result.problem = .unreadable; return result }
                    if stop <= begin { stop = cal.date(byAdding: .day, value: 1, to: stop) ?? stop }
                    result.end = stop
                } else if !spans.isEmpty {
                    guard let secs = TimeText.seconds(spans), !spans.contains(where: { TimeText.isCalendarUnit($0.unit) }) else {
                        if result.problem == nil { result.problem = .badLength }
                        return finish(&result, rep: rep, until: until, count: count, cal: cal, today: today)
                    }
                    result.end = begin.addingTimeInterval(secs)
                } else {
                    result.end = begin.addingTimeInterval(lengthWord ?? settings.defaultLength)
                }
                if let stop = result.end, case .failure = TimeText.checked(begin, stop), result.problem == nil { result.problem = .badLength }
            } else {
                // All day; a length in days or weeks spans that many days, a length in minutes or hours is left out.
                result.isAllDay = true
                let multi = spans.filter { TimeText.isCalendarUnit($0.unit) }
                result.end = (multi.isEmpty ? nil : TimeText.calendarOffset(multi, from: begin, cal)).flatMap { $0 > begin ? $0 : nil }
                    ?? cal.date(byAdding: .day, value: 1, to: begin)
            }
        }
        return finish(&result, rep: rep, until: until, count: count, cal: cal, today: today)
    }

    /// Writes the RRULE once the start is known: UNTIL is a date for an all-day event and UTC otherwise.
    private func finish(_ result: inout Result, rep: Repeat?, until: TimeText.Day?, count: Int?, cal: Calendar, today: Date) -> Result {
        guard let rep, let freq = rep.freq else { return result }
        var parts = ["FREQ=\(freq)"]
        if rep.interval > 1 { parts.append("INTERVAL=\(rep.interval)") }
        if let m = rep.byMonth { parts.append("BYMONTH=\(m)") }
        if !rep.byDay.isEmpty { parts.append("BYDAY=\(rep.byDay.joined(separator: ","))") }
        if let d = rep.byMonthDay { parts.append("BYMONTHDAY=\(d)") }
        if let count { parts.append("COUNT=\(count)") }
        if let until {
            // "until june" ends before June begins; "until dec 12" includes Dec 12. A date without a year is the coming one.
            var lastDay: Date?
            switch until {
            case let .month(m, year):
                if var first = TimeText.resolve(.month(m, year: year), today: today, cal) {
                    if year == nil, first <= today { first = cal.date(byAdding: .year, value: 1, to: first) ?? first }
                    lastDay = cal.date(byAdding: .day, value: -1, to: first)
                }
            case let .date(_, _, year):
                if var d = TimeText.resolve(until, today: today, cal) {
                    if year == nil, d < today { d = cal.date(byAdding: .year, value: 1, to: d) ?? d }
                    lastDay = d
                }
            case .weekday:
                lastDay = TimeText.resolve(until, today: today, cal)
            default: break
            }
            if let lastDay, lastDay >= (result.start.map { cal.startOfDay(for: $0) } ?? today) {
                var utc = Calendar(identifier: .gregorian)
                utc.timeZone = TimeZone(identifier: "UTC")!
                if result.isAllDay {
                    let c = cal.dateComponents([.year, .month, .day], from: lastDay)
                    parts.append(String(format: "UNTIL=%04d%02d%02d", c.year!, c.month!, c.day!))
                } else if let stop = cal.date(byAdding: DateComponents(day: 1, second: -1), to: lastDay) {
                    let c = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: stop)
                    parts.append(String(format: "UNTIL=%04d%02d%02dT%02d%02d%02dZ", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!))
                }
            } else {
                result.repeatNeedsEditor = true
            }
        }
        result.recurrence = parts.joined(separator: ";")
        return result
    }
}

extension QuickAdd {
    /// The line that reads back as `start` to `end` on one day, such as "dec 8 1:15pm 75m": quick add opens with it
    /// for a range dragged on the day panel, and the title is typed after it.
    public static func phrase(start: Date, end: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.month, .day, .hour, .minute], from: start)
        let month = TimeText.months[(c.month ?? 1) - 1].prefix(3)
        let h = c.hour ?? 0, m = c.minute ?? 0
        let clock = "\(h % 12 == 0 ? 12 : h % 12)" + (m == 0 ? "" : String(format: ":%02d", m)) + (h < 12 ? "am" : "pm")
        let minutes = max(15, Int(end.timeIntervalSince(start) / 60))
        return "\(month) \(c.day ?? 1) \(clock) \(minutes)m"
    }
}
