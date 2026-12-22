import Foundation

/// Times proposed in a conversation, for an event made from an email (`B`, [spec › Quick add](../../../docs/mockups/calendar/spec.md#quick-add)).
/// Each message is read against its own sent date, so "Thursday at 3" means the Thursday after it was written. Quoted
/// replies and signatures are skipped, a day needs a time or a part of the day ("Friday morning"), and past times are
/// dropped. Pure, so the Mac and the iPhone read a thread alike, offline.
public enum EmailTimes {
    public struct Message: Sendable {
        public var text: String
        public var sent: Date
        /// The writer's name, or nil for the user.
        public var author: String?
        public init(text: String, sent: Date, author: String?) { self.text = text; self.sent = sent; self.author = author }
    }

    public struct Found: Sendable, Hashable {
        public var start: Date
        /// "morning", "afternoon" or "evening" when no clock time was written.
        public var part: String?
        /// The time as quick add reads it: "dec 10 3pm".
        public var phrase: String
        /// The sentence it came from, trimmed.
        public var sentence: String
        public var author: String?
        public var sent: Date
    }

    /// Every occurrence has its own range in the original message, including repeated suggestions.
    public struct Mention: Sendable, Hashable {
        public let range: NSRange
        public let found: Found
    }

    static let parts: [String: Int] = ["morning": 9, "afternoon": 13, "evening": 18, "noon": 12, "lunch": 12]
    /// How long a part of the day runs from its start: morning 9 to 12, afternoon 1 to 5, evening 6 to 9.
    public static func partLength(_ part: String) -> TimeInterval { part == "afternoon" ? 4 * 3600 : 3 * 3600 }

    private static let weekday = #"(?:(?:next|this)\s+)?(?:mon|tue|tues|wed|thu|thur|thurs|fri|sat|sun)(?:day|nesday|sday|urday)?"#
    private static let month = #"(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]{0,6}\.?"#
    private static let ordinal = #"(?:the\s+)?\d{1,2}(?:st|nd|rd|th)"#
    private static let dateWord = #"(?:(?:\#(month)\s+\d{1,2}(?:st|nd|rd|th)?|\#(ordinal)\s+(?:of\s+)?\#(month))(?:,?\s+\d{4})?|\d{1,2}/\d{1,2}(?:/\d{4})?|\#(ordinal))"#
    // Prefer a written date to the next weekday in "1:45 on Wednesday, January 6".
    private static let dayWord = #"(?:today|tomorrow|tonight|(?:\#(weekday),?\s+)?\#(dateWord)|\#(weekday))"#
    private static let timeWord = #"(?:\d{1,2}(?::\d{2})?(?:\s*(?:[ap]m|[ap]\.m\.?))?|noon|morning|afternoon|evening|lunch)"#
    private static let zoneWord = "(?:" + TimeText.zones.keys.sorted { $0.count > $1.count }.joined(separator: "|") + ")"
    /// "Thursday at 3", "Friday morning", "3pm ET on Thursday", "1:45 available on the 6th".
    private static let pattern = try! NSRegularExpression(
        pattern: #"(?<![:/$])\b(?:(?<d1>\#(dayWord))[,\s]+(?:at\s+|around\s+|in\s+the\s+|for\s+)?(?<t1>\#(timeWord))(?:\s*(?<z1>\#(zoneWord)))?"#
            + #"|(?<t2>\#(timeWord))(?:\s*(?<z2>\#(zoneWord)))?\s+(?:(?<gap>available|open|free|slot|appointment|opening)\s+)?(?:on\s+)?(?<d2>\#(dayWord)))(?!\w|[:/]\d)"#,
        options: [.caseInsensitive])

    /// Ranges are UTF-16 offsets. Scan only the writer's text and leave it intact for the reader.
    public static func mentions(_ message: Message, now: Date = Date(), calendar: Calendar = .current) -> [Mention] {
        let text = String(decoding: message.text.utf16.prefix(65_536), as: UTF16.self)
        let ns = text as NSString
        var out: [Mention] = []
        for block in ownBlocks(text) {
            let range = NSRange(block.startIndex..<block.endIndex, in: text)
            for match in pattern.matches(in: text, range: range) {
                func group(_ name: String) -> String? {
                    let r = match.range(withName: name)
                    return r.location == NSNotFound ? nil : ns.substring(with: r).lowercased()
                }
                guard let day = group("d1") ?? group("d2"), let time = group("t1") ?? group("t2") else { continue }
                // "3 available on the 6th" could be a quantity. Require a clock in that form.
                if group("gap") != nil, Int(time) != nil { continue }
                let zone = (group("z1") ?? group("z2")).flatMap { TimeText.zones[$0] }.flatMap(TimeZone.init(identifier:))
                guard let result = resolve(day: day, time: time, zone: zone, sent: message.sent, calendar: calendar),
                      result.start > now else { continue }
                let found = Found(start: result.start, part: result.part, phrase: phrase(result.start, calendar, relativeTo: now),
                                  sentence: sentence(containing: match.range, in: ns, within: range), author: message.author, sent: message.sent)
                out.append(Mention(range: match.range, found: found))
                if out.count == 32 { return out }
            }
        }
        return out
    }

    /// Newest message first, each message's times in the order written; one entry per start.
    public static func find(_ messages: [Message], now: Date = Date(), calendar: Calendar = .current) -> [Found] {
        var out: [Found] = [], seen = Set<Date>()
        for m in messages.sorted(by: { $0.sent > $1.sent }) {
            for hit in mentions(m, now: now, calendar: calendar) where seen.insert(hit.found.start).inserted {
                out.append(hit.found)
            }
        }
        return out
    }

    private static func resolve(day: String, time: String, zone: TimeZone?, sent: Date, calendar local: Calendar) -> (start: Date, part: String?)? {
        // The named zone applies to the date as well as the clock, including a month boundary.
        var calendar = local
        if let zone { calendar.timeZone = zone }
        guard let date = proposedDay(day, sent: sent, calendar: calendar) else { return nil }
        let part = parts[time]
        let clock: (hour: Int, minute: Int)
        if let h = part {
            clock = (h, 0)
        } else {
            let raw = time.filter { !$0.isWhitespace && $0 != "." }
            guard Int(raw).map({ (1...12).contains($0) }) ?? true, let t = TimeText.time(raw) else { return nil }
            clock = day == "tonight" && t.hour < 12 ? (t.hour + 12, t.minute) : t
        }
        guard let start = calendar.date(bySettingHour: clock.hour, minute: clock.minute, second: 0, of: date),
              calendar.isDate(start, inSameDayAs: date), calendar.component(.hour, from: start) == clock.hour else { return nil }
        return (start, part == 12 ? nil : (part == nil ? nil : time))
    }

    private static func proposedDay(_ day: String, sent: Date, calendar: Calendar) -> Date? {
        if day == "tonight" { return calendar.startOfDay(for: sent) }
        let words = day.split { $0.isWhitespace || $0 == "," || $0 == "." }
            .filter { $0 != "the" && $0 != "of" }.map(String.init)
        guard let last = words.last, let n = TimeText.dayNumber(last), last.last?.isLetter == true,
              words.count == 1 || TimeText.name(words[words.count - 2], in: TimeText.weekdays) != nil else {
            return TimeText.day(words.joined(separator: " "), now: sent, calendar: calendar)
        }

        // Anchor "the 6th" to the message. Reopening old mail must never roll it forward.
        let suffix = (11...13).contains(n) ? "th" : [1: "st", 2: "nd", 3: "rd"][n % 10] ?? "th"
        guard last.hasSuffix(suffix) else { return nil }
        let months = n < calendar.component(.day, from: sent) ? 1 : 0
        guard let month = calendar.date(byAdding: .month, value: months, to: sent) else { return nil }
        return TimeText.resolve(.date(month: calendar.component(.month, from: month), day: n, year: nil),
                                today: month, calendar)
    }

    /// "dec 10 3pm", "dec 10 3:30pm": what quick add reads back to the same start.
    public static func phrase(_ d: Date, _ cal: Calendar = .current, relativeTo now: Date? = nil) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = cal
        f.timeZone = cal.timeZone
        let year = now.map { !cal.isDate(d, equalTo: $0, toGranularity: .year) } ?? false
        f.dateFormat = (year ? "MMM d yyyy " : "MMM d ") + (cal.component(.minute, from: d) == 0 ? "ha" : "h:mma")
        return f.string(from: d).lowercased()
    }

    /// The message's own words: up to a quoted reply ("On … wrote:", lines starting ">") or a signature ("-- ").
    public static func own(_ text: String) -> String {
        ownBlocks(text).joined(separator: "\n")
    }

    private static func ownBlocks(_ text: String) -> [Substring] {
        var kept: [Substring] = []
        var start: String.Index?
        var end = text.startIndex
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t == "--" || line.hasPrefix("-- ") || t.hasPrefix("Sent from my ") { break }
            if t.hasPrefix("On "), t.hasSuffix("wrote:") { break }
            if t.hasPrefix("-----Original Message") || t.hasPrefix("From: ") && (start != nil || !kept.isEmpty) { break }
            if t.hasPrefix(">") {
                if let start { kept.append(text[start..<end]) }
                start = nil
                continue
            }
            if start == nil { start = line.startIndex }
            end = line.endIndex
        }
        if let start { kept.append(text[start..<end]) }
        return kept
    }

    private static func sentence(containing match: NSRange, in text: NSString, within block: NSRange) -> String {
        let lo = max(block.location, match.location - 240), hi = min(NSMaxRange(block), NSMaxRange(match) + 240)
        var result = match
        text.enumerateSubstrings(in: NSRange(location: lo, length: hi - lo), options: .bySentences) { _, range, _, stop in
            if NSIntersectionRange(range, match).length > 0 { result = NSUnionRange(result, range) }
            if NSMaxRange(range) >= NSMaxRange(match) { stop.pointee = true }
        }
        return text.substring(with: result).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
