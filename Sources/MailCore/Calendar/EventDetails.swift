import Foundation
import GRDB

/// What event details and the editor show beyond an occurrence's row: the fields, who organizes, the guests and their
/// answers, and whether it repeats or can be changed.
public struct EventDetails: Sendable, Hashable {
    public var fields: EventFields
    /// The organizer's address; nil for an event without guests.
    public var organizer: String?
    public var attendees: [ICalEvent.Attendee]
    /// This account's own addresses, lowercased: which attendee is "You".
    public var me: Set<String>
    public var recurring: Bool
    /// The series' rule in words ("every weekday"); nil when it doesn't repeat.
    public var repeats: String?
    public var readOnly: Bool
    /// A change to it is waiting to go out.
    public var pending: Bool

    /// The user organizes it, or it has no guests: the user may change everything and guests get updates.
    public var mine: Bool { organizer.map { me.contains($0.lowercased()) } ?? true }
    /// The user is a guest: the answer buttons show.
    public var myAnswer: String? { attendees.first { me.contains($0.email.lowercased()) }?.partstat }
    /// Guests other than the user, who would get a message about a change.
    public var otherGuests: [ICalEvent.Attendee] { attendees.filter { !me.contains($0.email.lowercased()) } }
}

/// The last change made on this device, which Undo writes back (design.md "Calendar writes").
struct CalendarUndo: Sendable {
    var steps: [(before: EventSnapshot, summary: String, quiet: Bool)]
    var at: Date
}

extension AccountContext {
    /// The RRULE of the VEVENT without a RECURRENCE-ID.
    static func seriesRule(_ ics: String) -> String? {
        var stack: [String] = [], instance = false, rule: String?
        for line in ICal.lines(ics) {
            switch line.name {
            case "BEGIN":
                stack.append(line.value.uppercased())
                if stack.last == "VEVENT" { instance = false; rule = nil }
            case "END":
                if stack.last == "VEVENT", !instance, let rule { return rule }
                if !stack.isEmpty { stack.removeLast() }
            case "RECURRENCE-ID" where stack.last == "VEVENT": instance = true
            case "RRULE" where stack.last == "VEVENT": rule = line.value
            default: break
            }
        }
        return nil
    }

    public func eventDetails(_ item: CalendarItem) throws -> EventDetails {
        let fields = try eventFields(item)
        guard let snap = try mail.read({ try $0.eventSnapshot(item.eventHref) }), let ics = snap.ics else { throw CalendarWriteError.notFound }
        let events = ICal.events(ics)
        let event = events.first { ($0.recurrenceId ?? "") == item.recurrenceId } ?? events.first { $0.recurrenceId == nil } ?? events.first
        let calendar = try mail.read { try $0.calendars() }.first { $0.href == snap.calendar }
        let pending = try work.calendarChanges().contains { $0.href == item.eventHref }
        // The series' own rule: a VTIMEZONE's RRULE is its daylight-saving switch, not a repeat.
        let rule = Self.seriesRule(ics)
        return EventDetails(fields: fields, organizer: event?.organizer, attendees: event?.attendees ?? [], me: localCalendarMe(),
                            recurring: Database.isRecurring(ics), repeats: rule.map { Self.repeatWords($0) }, readOnly: calendar?.readOnly ?? true,
                            pending: pending)
    }

    /// An RRULE in words: "every day", "every weekday", "every 2 weeks on Tuesday", "every month on the 15th",
    /// "every month on the 3rd Thursday", "every month on the last Friday, until Jun 30", "every day, 10 times".
    public static func repeatWords(_ rule: String, calendar: Calendar = .current, now: Date? = nil) -> String {
        var parts: [String: String] = [:]
        for p in rule.split(separator: ";") {
            let kv = p.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { parts[kv[0].uppercased()] = String(kv[1]).uppercased() }
        }
        let n = Int(parts["INTERVAL"] ?? "1") ?? 1
        let days = (parts["BYDAY"] ?? "").split(separator: ",").map(String.init)
        let monthDays = (parts["BYMONTHDAY"] ?? "").split(separator: ",").compactMap { Int($0) }
        let months = (parts["BYMONTH"] ?? "").split(separator: ",").compactMap { Int($0) }
        let names = ["SU": "Sunday", "MO": "Monday", "TU": "Tuesday", "WE": "Wednesday", "TH": "Thursday", "FR": "Friday", "SA": "Saturday"]
        let monthNames = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]

        func every(_ unit: String) -> String { n == 1 ? "every \(unit)" : "every \(n) \(unit)s" }

        func ordinal(_ value: Int) -> String {
            if value == -1 { return "last" }
            let absVal = abs(value)
            let suffix: String
            if (11...13).contains(absVal % 100) {
                suffix = "th"
            } else {
                switch absVal % 10 {
                case 1: suffix = "st"
                case 2: suffix = "nd"
                case 3: suffix = "rd"
                default: suffix = "th"
                }
            }
            return value < 0 ? "\(absVal)\(suffix)-to-last" : "\(absVal)\(suffix)"
        }

        func formatByDay(_ token: String, withArticle: Bool) -> String? {
            if let plain = names[token] { return plain }
            guard token.count > 2 else { return nil }
            let code = String(token.suffix(2))
            guard let dayName = names[code], let ord = Int(token.dropLast(2)), ord != 0 else { return nil }
            let phrase = "\(ordinal(ord)) \(dayName)"
            return withArticle ? "the \(phrase)" : phrase
        }

        func formatMonthDays(_ list: [Int]) -> String? {
            guard !list.isEmpty else { return nil }
            if list.allSatisfy({ $0 > 0 }) {
                return "the " + ListFormatter.localizedString(byJoining: list.map(ordinal))
            }
            let pieces = list.map { d -> String in
                if d == -1 { return "the last day" }
                if d > 0 { return "the \(ordinal(d))" }
                return "\(-d) days before month end"
            }
            return ListFormatter.localizedString(byJoining: pieces)
        }

        var base: String
        switch parts["FREQ"] {
        case "DAILY":
            base = every("day")
        case "WEEKLY":
            if Set(days) == ["MO", "TU", "WE", "TH", "FR"], n == 1 {
                base = "every weekday"
            } else if Set(days) == ["SA", "SU"], n == 1 {
                base = "every weekend"
            } else {
                let on = days.compactMap { formatByDay($0, withArticle: false) }
                base = every("week") + (on.isEmpty ? "" : " on " + ListFormatter.localizedString(byJoining: on))
            }
        case "MONTHLY":
            base = every("month")
            let byDay = days.compactMap { formatByDay($0, withArticle: true) }
            if !byDay.isEmpty {
                base += " on " + ListFormatter.localizedString(byJoining: byDay)
            } else if let byMonthDay = formatMonthDays(monthDays) {
                base += " on " + byMonthDay
            }
        case "YEARLY":
            base = every("year")
            let namedMonths = months.compactMap { (1...12).contains($0) ? monthNames[$0 - 1] : nil }
            let byDay = days.compactMap { formatByDay($0, withArticle: true) }
            if !namedMonths.isEmpty && !byDay.isEmpty {
                base += " on " + ListFormatter.localizedString(byJoining: byDay) + " of " + ListFormatter.localizedString(byJoining: namedMonths)
            } else if !namedMonths.isEmpty && !monthDays.isEmpty && monthDays.allSatisfy({ $0 > 0 }) {
                let dayNums = ListFormatter.localizedString(byJoining: monthDays.map(String.init))
                base += " on " + ListFormatter.localizedString(byJoining: namedMonths) + " " + dayNums
            } else if !namedMonths.isEmpty {
                base += " in " + ListFormatter.localizedString(byJoining: namedMonths)
            } else if !byDay.isEmpty {
                base += " on " + ListFormatter.localizedString(byJoining: byDay)
            } else if let byMonthDay = formatMonthDays(monthDays) {
                base += " on " + byMonthDay
            }
        default:
            return "on a schedule"
        }

        if let countStr = parts["COUNT"], let c = Int(countStr), c > 0 {
            base += ", \(c == 1 ? "1 time" : "\(c) times")"
        } else if let untilRaw = parts["UNTIL"] {
            let line = ICal.Line(name: "UNTIL", params: untilRaw.count == 8 ? ["VALUE": "DATE"] : [:], value: untilRaw)
            if let (untilDate, _) = ICal.date(line, local: calendar.timeZone) {
                let formatter = DateFormatter()
                formatter.calendar = calendar
                formatter.timeZone = calendar.timeZone
                formatter.locale = calendar.locale ?? Locale(identifier: "en_US_POSIX")
                let sameYear = now.map { calendar.component(.year, from: untilDate) == calendar.component(.year, from: $0) } ?? true
                formatter.dateFormat = sameYear ? "MMM d" : "MMM d, yyyy"
                base += ", until \(formatter.string(from: untilDate))"
            }
        }
        return base
    }

    /// Undo (`Z`, within `window` seconds): writes back the events as they were before the last change made here. A
    /// change not yet sent is dropped instead; one already sent is followed by a write that restores the event, which the
    /// server's guest hold (`Schedule-Send: hold`) turns into no message at all. False when there is nothing to undo.
    @discardableResult
    public func undoCalendarChange(within window: TimeInterval = 5, now: Date = Date()) throws -> Bool {
        guard let undo = lastCalendarUndo, now.timeIntervalSince(undo.at) <= window else { return false }
        lastCalendarUndo = nil
        var changes: [CalendarChange] = []
        for (before, summary, quiet) in undo.steps {
            // A change guests were told nothing of is undone without telling them either.
            let current = try mail.read { try $0.eventSnapshot(before.href) } ?? EventSnapshot(href: before.href, calendar: before.calendar)
            let pending = try work.calendarChanges().contains { $0.href == before.href }
            if let ics = before.ics {
                // Restored: made again when it is gone (a delete), else written back over what is there now.
                changes.append(CalendarChange(id: 0, href: before.href, calendar: before.calendar, method: "PUT", ics: ics,
                                              ifMatch: pending ? nil : current.etag, isNew: current.ics == nil && !pending, quiet: quiet,
                                              before: current, after: before, summary: summary, attempts: 0, nextAt: nil))
            } else {
                // It was made by the change: deleting it drops a create not yet sent.
                changes.append(CalendarChange(id: 0, href: before.href, calendar: before.calendar, method: "DELETE", ics: nil,
                                              ifMatch: pending ? nil : current.etag, isNew: false, quiet: quiet,
                                              before: current, after: before, summary: summary, attempts: 0, nextAt: nil))
            }
        }
        // Undo a move in the safe direction too. Restore the original before deleting the copy.
        if changes.count == 2, changes[0].method == "DELETE", changes[1].method == "PUT" {
            changes.reverse()
        }
        try queue(changes, undoable: false)
        return true
    }
}
