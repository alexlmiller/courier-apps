import Foundation
import MailCore

// What changing an event holds while it is being changed, the same on the Mac and the iPhone (spec "Mac" and "iPhone":
// Quick add, Event details, Editor, Questions before a change). Each screen keeps its own flow over these.

/// The quick add line: what was typed, what it reads as, and the guest being chosen.
public struct QuickAddState {
    /// Opening another draft while the panel is still visible should focus its field again.
    public let id = UUID()
    public var text: String {
        didSet {
            // Editing the subject must not turn an address in it into a guest. Keep the boundary
            // with the untouched time and commands that follow the subject.
            guard let title = source?.literalTitle, !title.isEmpty, oldValue.hasPrefix(title),
                  literalTitleRange == nil else { return }
            let suffix = oldValue.dropFirst(title.count)
            if !suffix.isEmpty, text.hasSuffix(suffix) {
                source?.literalTitle = String(text.dropLast(suffix.count))
            }
        }
    }
    public var result: QuickAdd.Result?
    public var drawnRange: Range<Date>?
    /// Guests picked for an ambiguous name, by the name as typed.
    public var chosen: [String: QuickAdd.Contact] = [:]
    /// The row of "Which Priya?" under the arrow keys; the last row keeps the name in the title.
    public var choice = 0
    /// A deliberate choice wins over the default or a prefix until the slash phrase changes.
    public private(set) var calendarHref: String?
    public var calendarRow = 0
    public var hasCalendarRequest: Bool { calendarHref != nil || result?.calendar != nil }

    public mutating func chooseCalendar(_ calendar: CalendarInfo) {
        guard !calendar.readOnly else { return }
        calendarHref = calendar.href
        calendarRow = 0
    }

    public func calendarChoices(in calendars: [CalendarInfo]) -> [CalendarInfo] {
        guard calendarHref == nil, let name = result?.calendar else { return [] }
        let matches = QuickAdd.matchingCalendars(calendars, named: name)
        return matches.count > 1 ? matches : []
    }

    public mutating func moveCalendarRow(by step: Int, in calendars: [CalendarInfo]) -> Bool {
        let count = calendarChoices(in: calendars).count
        guard count > 0 else { return false }
        calendarRow = (calendarRow + step + count) % count
        return true
    }

    public mutating func pickCalendarRow(in calendars: [CalendarInfo]) -> Bool {
        let choices = calendarChoices(in: calendars)
        guard choices.indices.contains(calendarRow) else { return false }
        chooseCalendar(choices[calendarRow])
        return true
    }

    /// Made from an email (`B`): the line was written from the thread.
    public var source: EmailSource?

    public init(text: String = "") { self.text = text }

    /// The first guest still to be chosen.
    public var asking: QuickAdd.Guest? { result?.guests.first { $0.isAmbiguous } }

    /// The line as it would be added if the row under the arrow were picked: the preview and the grid's ghost show it.
    public var previewed: QuickAdd.Result? {
        guard var r = result, let g = asking, let i = r.guests.firstIndex(of: g) else { return result }
        if choice < g.candidates.count { r.guests[i].chosen = g.candidates[choice] } else { r.guests.remove(at: i) }
        return r
    }

    private var literalTitleRange: Range<String.Index>? {
        guard let title = source?.literalTitle, !title.isEmpty,
              let range = text.range(of: title, options: [.anchored, .literal]),
              range.upperBound == text.endIndex || text[range.upperBound].isWhitespace else { return nil }
        return range
    }

    public mutating func pickFound(_ index: Int) {
        guard let src = source, src.found.indices.contains(index) else { return }
        let phrase = src.found[index].phrase
        let start = literalTitleRange?.upperBound ?? text.startIndex
        if let old = src.picked, src.found.indices.contains(old),
           let range = text.range(of: src.found[old].phrase, range: start..<text.endIndex) {
            text.replaceSubrange(range, with: phrase)
        } else { text += " " + phrase }
        source?.picked = index
    }

    /// Reads the line again with `parser`, keeping the guests already chosen.
    public mutating func read(_ parser: QuickAdd, keepingAsTitle kept: [Range<String.Index>] = []) {
        // An inline appointment starts with the email subject. It isn't a command, date or guest list.
        var ranges = kept
        if let range = literalTitleRange { ranges.append(range) }
        var r = parser.parse(text, keepingAsTitle: ranges, drawnRange: drawnRange)
        if result?.calendar != r.calendar {
            calendarHref = nil
            calendarRow = 0
        }
        for i in r.guests.indices { if let c = chosen[r.guests[i].typed.lowercased()] { r.guests[i].chosen = c } }
        result = text.trimmingCharacters(in: .whitespaces).isEmpty ? nil : r
        if asking == nil { choice = 0 }
    }

    /// Re-parses the line treating `token` as literal title text (accumulating with any already restored tokens).
    public mutating func restore(_ token: QuickAdd.Token, using parser: QuickAdd) {
        guard let current = result, current.text == text else { return }
        var kept = current.keptAsTitle
        if !kept.contains(token.range) { kept.append(token.range) }
        read(parser, keepingAsTitle: kept)
    }

    /// The event the line makes, when it makes one, with the email it came from.
    public var event: EventFields? {
        guard var f = previewed.flatMap({ EventFields($0) }) else { return nil }
        source?.add(to: &f)
        return f
    }
}

/// What an event from an email keeps of its thread (spec: "Event from an email").
public struct EmailSource {
    /// The times in the conversation, newest message first; `⌘1`, `⌘2`… put one in the line.
    public var found: [EmailTimes.Found]
    /// When set, treat this exact subject prefix as title text.
    public var literalTitle: String?
    /// Beside each found time: "free", "overlaps Standup", "free 11 AM – 2 PM". Read once when quick add opens.
    public var notes: [(text: String, free: Bool)]
    public var picked: Int?
    /// The thread shortcut adds its participants. A time tapped in a message starts without guests.
    public var guests: [QuickAdd.Contact]
    /// Local email ID for Add and Reply when a proposal came from a specific message.
    public internal(set) var replyEmailId: String?
    /// The source message's Message-ID, linked from the event.
    public var messageId: String?

    public init(found: [EmailTimes.Found], notes: [(text: String, free: Bool)] = [], picked: Int? = nil, guests: [QuickAdd.Contact],
                messageId: String?, literalTitle: String? = nil) {
        self.literalTitle = literalTitle
        self.found = found
        self.notes = notes
        self.picked = picked
        self.guests = guests
        self.messageId = messageId
    }

    /// Carry the guests and email link into the event.
    public func add(to f: inout EventFields) {
        let have = Set(f.guests.map { $0.email.lowercased() })
        f.guests += guests.filter { !have.contains($0.email.lowercased()) }.map { EventFields.Guest(email: $0.email, name: $0.name) }
        f.emailLink = messageId
    }
}

/// The editor: every field, as typed.
public struct EditorState {
    /// The occurrence edited; nil for a new event.
    public var item: CalendarItem?
    public var original: EventFields
    public var fields: EventFields
    /// The calendar it goes on.
    public var calendar: String?
    /// When, in words ("Dec 10 3pm 45m"), read again only once it is edited.
    public var when: String
    public var whenEdited = false
    public var guestText = ""
    public var notify = true
    public var alertMinutes: Int?
    /// The alert the editor opened with, so existing events inheriting the default (`alerts == nil`) stay clean until changed.
    private let initialAlertMinutes: Int?
    /// Alerts past the first, which the editor doesn't show: kept as they were while the first is set.
    public var otherAlerts: [TimeInterval] = []
    /// When could not be read as typed: the field is marked, and Save waits until it reads.
    public var whenProblem = false
    /// Guests typed that matched nobody, or more than one person: kept in the field, marked, never invited unasked.
    public var unmatchedGuests: [String] = []
    /// Someone else's meeting: its time and title are the organizer's, so only what is the user's own can change.
    public var guestOnly = false
    /// `Esc` once with changes: the next one discards them.
    public var closing = false
    public var originalCalendar: String?

    public init(item: CalendarItem?, fields: EventFields, calendar: String?, defaultAlertMinutes: Int? = nil) {
        self.item = item
        original = fields
        self.fields = fields
        self.calendar = calendar
        when = Self.whenText(fields)
        let initial: Int? = if let alerts = fields.alerts {
            alerts.first.map { Int($0 / 60) }
        } else {
            fields.allDay ? nil : defaultAlertMinutes
        }
        initialAlertMinutes = initial
        alertMinutes = initial
        otherAlerts = Array(fields.alerts?.dropFirst() ?? [])
        originalCalendar = calendar
    }

    /// Something would be lost by closing: a change, or words typed into When or Guests not yet read.
    public var dirty: Bool {
        fields != original || calendar != originalCalendar || whenProblem || !guestText.trimmingCharacters(in: .whitespaces).isEmpty
            || alertMinutes != initialAlertMinutes
    }
    /// Save goes ahead: nothing typed is left unread.
    public var canSave: Bool { calendar != nil && !whenProblem && unmatchedGuests.isEmpty }

    /// Unified editable location text: surfaces `fields.location`, or falls back to a legacy `fields.url` when
    /// `location` is empty. Editing writes to `location` (for cross-calendar compatibility) and clears any superseded
    /// legacy `url` meeting link so no stale URL lingers behind.
    public var locationText: String {
        get {
            if let loc = fields.location, !loc.isEmpty { return loc }
            if let url = fields.url, !url.isEmpty { return url }
            return ""
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let wasShowingLegacyURL = (fields.location?.isEmpty ?? true) && !(fields.url?.isEmpty ?? true)
            fields.location = trimmed.isEmpty ? nil : newValue
            if wasShowingLegacyURL || (fields.url.flatMap(MeetingLink.serviceKind(in:)) != nil) {
                fields.url = nil
            }
            closing = false
        }
    }

    /// All day on: the day or days the event covers. Off: 9 AM for an hour, as a new event starts.
    public mutating func setAllDay(_ on: Bool, _ cal: Calendar = .current) {
        guard on != fields.allDay else { return }
        if on {
            let first = cal.startOfDay(for: fields.start)
            let last = cal.startOfDay(for: fields.end.addingTimeInterval(-1))
            fields.start = first
            fields.end = cal.date(byAdding: .day, value: 1, to: max(first, last))!
        } else {
            fields.start = cal.date(bySettingHour: 9, minute: 0, second: 0, of: fields.start)!
            fields.end = fields.start.addingTimeInterval(3600)
        }
        fields.allDay = on
        when = Self.whenText(fields, cal)
        whenProblem = false
        whenEdited = false
    }

    /// Times picked rather than typed: When shows them, and Save doesn't read it again.
    public mutating func setTimes(start: Date, end: Date) {
        fields.start = start
        fields.end = end
        when = Self.whenText(fields)
        whenProblem = false
        whenEdited = false
    }

    /// Before Save: When is read again only once it was typed in, and never for someone else's meeting, whose times
    /// are the organizer's. An untouched When keeps times the parser would refuse (over 12 hours) or shift (another zone).
    public mutating func readWhenForSave(_ parser: QuickAdd) {
        guard whenEdited, !guestOnly else { return }
        readWhen(parser)
    }
    /// The zone the times are shown in: a time written in UTC ("Z") names no zone, so it shows in the device's.
    public var shownZone: TimeZone? { fields.timeZone.flatMap { ["UTC", "GMT"].contains($0.identifier) ? nil : $0 } }

    /// The editor's When, in words its parser reads back: "Dec 10 3pm 45m", "Dec 10" all day.
    public static func whenText(_ f: EventFields, _ cal: Calendar = .current) -> String {
        // The editable grammar uses English month names and an inclusive last day.
        func date(_ instant: Date, year: Bool) -> String {
            var style = Date.FormatStyle.dateTime.month(.abbreviated).day().locale(Locale(identifier: "en_US_POSIX"))
            style.calendar = cal
            style.timeZone = cal.timeZone
            return instant.formatted(year ? style.year() : style)
        }
        let last = f.end.addingTimeInterval(-1)
        if f.allDay, last > f.start, !cal.isDate(f.start, inSameDayAs: last) {
            let crossesYear = !cal.isDate(f.start, equalTo: last, toGranularity: .year)
            return "\(date(f.start, year: crossesYear)) to \(date(last, year: true))"
        }
        let day = date(f.start, year: !cal.isDate(f.start, equalTo: Date(), toGranularity: .year))
        if f.allDay { return day }
        let c = cal.dateComponents([.hour, .minute], from: f.start)
        let time: String
        if CalendarText.uses24Hour {
            time = String(format: "%d:%02d", c.hour ?? 0, c.minute ?? 0)
        } else {
            let h = CalendarText.clockHour(c.hour ?? 0, twentyFour: false)
            time = (c.minute ?? 0) == 0 ? "\(h)\((c.hour ?? 0) < 12 ? "am" : "pm")" : String(format: "%d:%02d%@", h, c.minute ?? 0, (c.hour ?? 0) < 12 ? "am" : "pm")
        }
        let minutes = Int(f.end.timeIntervalSince(f.start) / 60)
        let length = minutes % 60 == 0 ? "\(minutes / 60)h" : minutes > 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
        return "\(day) \(time) \(length)"
    }

    /// Reads When again after an edit. A line the parser can't read leaves the times as they were and marks the field.
    public mutating func readWhen(_ parser: QuickAdd) {
        if when != Self.whenText(fields) { whenEdited = true }
        let r = parser.parse(when)
        // When holds only a when: a word read as a title or anything else is a word it didn't understand.
        let understood = r.title.trimmingCharacters(in: .whitespaces).isEmpty
            && r.tokens.contains { [.day, .time, .length].contains($0.kind) }
        // A time in the past is a time: an event is edited after it happened too.
        let refused: Bool = if let p = r.problem, case .past = p { false } else { r.problem != nil }
        if !refused, understood, let s = r.start, let end = r.end {
            fields.start = s
            fields.end = end
            fields.allDay = r.isAllDay
            if let z = r.timeZone { fields.timeZone = z }
            whenProblem = false
        } else {
            whenProblem = !when.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    /// The guests typed into the Add field: each that names one person is invited, and the rest stay in the field.
    @MainActor public mutating func addGuests(_ model: AccountModel) {
        unmatchedGuests = model.addGuests(guestText, to: &fields)
        guestText = unmatchedGuests.joined(separator: ", ")
    }

    /// The fields as they are saved: the alerts set, an empty title named.
    public var saved: EventFields {
        var f = fields
        if item != nil, fields.alerts == nil, alertMinutes == initialAlertMinutes {
            f.alerts = nil
        } else if let m = alertMinutes {
            let first = TimeInterval(m * 60)
            f.alerts = [first] + otherAlerts.filter { $0 != first }
        } else {
            f.alerts = f.allDay ? nil : []
        }
        if f.summary.trimmingCharacters(in: .whitespaces).isEmpty { f.summary = "New event" }
        return f
    }

    /// Duplicate: the same fields as a new event.
    public mutating func duplicate() {
        item = nil
        fields.summary = fields.summary.isEmpty ? "" : fields.summary + " (copy)"
        original = EventFields(summary: "", start: fields.start, end: fields.end)
        closing = false
    }
}

/// A question asked before a change goes out (MacAsks artboard).
public struct CalendarAsk: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case scope, notify }
    public var kind: Kind
    public var title: String
    public var detail: String?
    public var options: [String]
    public var keys: [String]
    public var choice = 0

    public init(kind: Kind, title: String, detail: String?, options: [String], keys: [String]) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.options = options
        self.keys = keys
    }

    /// "Change which events?" for a change to one occurrence of a series.
    public static func scope(_ d: EventDetails, verb: String) -> CalendarAsk {
        let title = verb == "Answer" ? "Answer for which events?" : "\(verb) which events?"
        return CalendarAsk(kind: .scope, title: title, detail: d.repeats.map { "\(d.fields.summary) repeats \($0)" },
                           options: ["This event", "This and following events", "All events"], keys: ["↩", "", ""])
    }

    /// "Tell Priya?" before a change goes to guests; nil when nobody else is told.
    public static func notify(_ c: PendingChange) -> CalendarAsk? {
        let guests: [ICalEvent.Attendee]
        switch c {
        case .save(_, _, let d, _), .delete(_, let d): guests = d.mine || c.isDelete ? d.otherGuests : []
        case .respond: guests = []
        }
        guard !guests.isEmpty else { return nil }
        let who = guests.count == 1 ? (guests[0].name ?? guests[0].email) : "the \(guests.count) guests"
        return CalendarAsk(kind: .notify, title: "Tell \(who)?", detail: c.change,
                           options: [c.isDelete ? (c.mine ? "Send cancellation" : "Send decline") : "Send update", "Don’t send"], keys: ["↩", "D"])
    }

    /// The scope picked on a `.scope` question.
    public static func scope(at i: Int) -> EventScope { [EventScope.this, .following, .all][min(max(i, 0), 2)] }
}

/// A change waiting on its questions.
public enum PendingChange {
    /// `moveTo`: another calendar, picked in the editor; the whole event moves there.
    case save(CalendarItem, EventFields, details: EventDetails, moveTo: String? = nil)
    case delete(CalendarItem, details: EventDetails)
    case respond(CalendarItem, String)

    public var isDelete: Bool { if case .delete = self { true } else { false } }
    /// Which occurrences is asked of a recurring event, except when the calendar changed: a move takes the whole series.
    public var asksScope: Bool { if case .save(_, _, _, let to) = self, to != nil { false } else { true } }
    public var mine: Bool {
        switch self {
        case .save(_, _, let d, _), .delete(_, let d): d.mine
        case .respond: false
        }
    }

    /// The question's second line: what the change does ("Moved to Thu 3:30 PM").
    public var change: String? {
        switch self {
        case .save(let item, let f, _, _):
            if f.start != item.start {
                return "Moved to " + f.start.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            }
            return f.end != item.end ? "Ends at " + f.end.formatted(date: .omitted, time: .shortened) : nil
        case .delete: return nil
        case .respond: return nil
        }
    }

    /// The occurrence the change is for.
    public var item: CalendarItem {
        switch self {
        case .save(let i, _, _, _), .delete(let i, _), .respond(let i, _): i
        }
    }
}

extension AccountModel {
    /// Runs a change once its questions are answered; false when it couldn't be made (the toast says why).
    @discardableResult
    public func run(_ c: PendingChange, scope: EventScope, notify: Bool) async -> Bool {
        switch c {
        case .save(let item, let f, _, let to): await saveEvent(item, scope: scope, to: f, notify: notify, moveTo: to)
        case .delete(let item, _): await deleteEvent(item, scope: scope, notify: notify)
        case .respond(let item, let p): await respond(item, scope: scope, partstat: p)
        }
    }

    public var defaultCalendar: String? { calendarSettings.defaultCalendar(in: calendars)?.href }

    /// Quick add's preview and save use the same destination. An explicit /work overrides the default.
    public func quickAddCalendar(named name: String?) -> CalendarInfo? {
        guard let name else { return calendarSettings.defaultCalendar(in: calendars) }
        let matches = QuickAdd.matchingCalendars(calendars, named: name)
        return matches.count == 1 ? matches.first : nil
    }

    public func quickAddCalendar(for draft: QuickAddState) -> CalendarInfo? {
        guard let href = draft.calendarHref else { return quickAddCalendar(named: draft.result?.calendar) }
        return calendars.first { !$0.readOnly && $0.href == href }
    }

    /// Guests typed into the editor's Add field, by address or by a name only one person the account has written to
    /// has. Returns what was typed and invited nobody: a name that matches no one, or more than one person.
    @discardableResult
    public func addGuests(_ text: String, to f: inout EventFields) -> [String] {
        var left: [String] = []
        for word in text.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !word.isEmpty {
            let email: String, name: String?
            if word.contains("@") {
                email = word
                name = nil
            } else {
                let found = context.suggestRecipients(matching: word, limit: 2)
                guard found.count == 1, let one = found.first else { left.append(word); continue }
                email = one.email
                name = one.name
            }
            guard !f.guests.contains(where: { $0.email.lowercased() == email.lowercased() }) else { continue }
            f.guests.append(EventFields.Guest(email: email, name: name))
        }
        return left
    }
}
