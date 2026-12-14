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

    static let parts: [String: Int] = ["morning": 9, "afternoon": 13, "evening": 18, "noon": 12, "lunch": 12]
    /// How long a part of the day runs from its start: morning 9 to 12, afternoon 1 to 5, evening 6 to 9.
    public static func partLength(_ part: String) -> TimeInterval { part == "afternoon" ? 4 * 3600 : 3 * 3600 }
    static let dayWord = #"(?:today|tomorrow|tonight|(?:next |this )?(?:mon|tue|tues|wed|thu|thur|thurs|fri|sat|sun)(?:day|nesday|sday|urday)?|(?:jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.? \d{1,2}(?:st|nd|rd|th)?|\d{1,2}/\d{1,2})"#
    static let timeWord = #"(?:\d{1,2}(?::\d{2})?\s?(?:am|pm|a\.m\.|p\.m\.)?|noon|morning|afternoon|evening|lunch)"#
    /// "Thursday at 3", "fri, dec 11 10:30am", "Friday morning", "tonight at 7", and the time first: "3pm on Thursday".
    /// "18:00 UTC", "3pm ET": a zone named after the time (`TimeText.zones`).
    static let zoneWord = "(?:" + TimeText.zones.keys.sorted { $0.count > $1.count }.joined(separator: "|") + ")"
    static let pattern = try! NSRegularExpression(
        pattern: #"\b(?:(?<d1>\#(dayWord))[ ,]+(?:at |around |in the |for )?(?<t1>\#(timeWord))(?: ?(?<z1>\#(zoneWord)))?|(?<t2>\#(timeWord))(?: ?(?<z2>\#(zoneWord)))? (?:on |this |next )?(?<d2>\#(dayWord)))\b"#,
        options: [.caseInsensitive])

    /// Newest message first, each message's times in the order written; one entry per start.
    public static func find(_ messages: [Message], now: Date = Date(), calendar: Calendar = .current) -> [Found] {
        var out: [Found] = [], seen = Set<Date>()
        for m in messages.sorted(by: { $0.sent > $1.sent }) {
            for sentence in sentences(own(m.text)) {
                let ns = sentence as NSString
                for match in pattern.matches(in: sentence, range: NSRange(location: 0, length: ns.length)) {
                    func group(_ n: String) -> String? {
                        let r = match.range(withName: n)
                        return r.location == NSNotFound ? nil : ns.substring(with: r).lowercased()
                    }
                    guard let dayText = group("d1") ?? group("d2"), var timeText = group("t1") ?? group("t2"),
                          let found = resolve(day: dayText, time: &timeText, zone: (group("z1") ?? group("z2")).flatMap { TimeText.zones[$0] }
                                                .flatMap(TimeZone.init(identifier:)), sent: m.sent, calendar: calendar),
                          found.start > now, seen.insert(found.start).inserted else { continue }
                    out.append(Found(start: found.start, part: found.part, phrase: phrase(found.start, calendar), sentence: sentence,
                                     author: m.author, sent: m.sent))
                }
            }
        }
        return out
    }

    static func resolve(day: String, time: inout String, zone: TimeZone? = nil, sent: Date, calendar local: Calendar) -> (start: Date, part: String?)? {
        // A named zone reads the day and the clock there; the start is the same moment wherever it is shown.
        var calendar = local
        if let zone { calendar.timeZone = zone }
        let dayText = day == "tonight" ? "today" : day.replacingOccurrences(of: ".", with: "")
            .replacingOccurrences(of: #"(\d)(st|nd|rd|th)\b"#, with: "$1", options: .regularExpression)
        guard let date = TimeText.day(dayText, now: sent, calendar: calendar) else { return nil }
        let part = parts[time]
        let clock: (hour: Int, minute: Int)
        if let h = part {
            clock = (h, 0)
        } else {
            time = time.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: " ", with: "")
            // A bare number reads as a time only beside a day; "2" alone could be anything, so 1–12 only.
            guard let t = TimeText.time(time) else { return nil }
            clock = day == "tonight" && t.hour < 12 ? (t.hour + 12, t.minute) : t
        }
        guard let start = calendar.date(bySettingHour: clock.hour, minute: clock.minute, second: 0, of: date) else { return nil }
        return (start, part == 12 ? nil : (part == nil ? nil : time))
    }

    /// "dec 10 3pm", "dec 10 3:30pm": what quick add reads back to the same start.
    public static func phrase(_ d: Date, _ cal: Calendar = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = cal
        f.timeZone = cal.timeZone
        f.dateFormat = cal.component(.minute, from: d) == 0 ? "MMM d ha" : "MMM d h:mma"
        return f.string(from: d).lowercased()
    }

    /// The message's own words: up to a quoted reply ("On … wrote:", lines starting ">") or a signature ("-- ").
    public static func own(_ text: String) -> String {
        var kept: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t == "--" || line.hasPrefix("-- ") || t.hasPrefix("Sent from my ") { break }
            if t.hasPrefix("On "), t.hasSuffix("wrote:") { break }
            if t.hasPrefix("-----Original Message") || t.hasPrefix("From: ") && !kept.isEmpty { break }
            if t.hasPrefix(">") { continue }
            kept.append(line)
        }
        return kept.joined(separator: "\n")
    }

    static func sentences(_ text: String) -> [String] {
        var out: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { s, _, _, _ in
            if let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { out.append(s) }
        }
        return out
    }
}
