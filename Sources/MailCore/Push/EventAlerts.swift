import Foundation
import GRDB

// Event alerts (cf-mail-server `docs/extensions/calendar.md`, "Event alerts"): the server pushes an alert before an
// event starts, naming only the calendar resource and the occurrence. The notification extension fetches that one
// resource over CalDAV for the title, time, place and Join link; the app reads its own store.

extension AlertCategory {
    /// An event alert with a meeting link: Join first.
    public static let event = "EVENT"
    /// An event alert with a place and no link: Directions first.
    public static let eventPlace = "EVENT_PLACE"
    /// An event alert with neither.
    public static let eventPlain = "EVENT_PLAIN"
    public static let invitation = "INVITATION"

    /// The event categories, each with its own first button.
    public static let events: Set<String> = [event, eventPlace, eventPlain]
}

extension AlertAction {
    public static let join = "JOIN"
    public static let emailGuests = "EMAIL_GUESTS"
    public static let snoozeEvent = "SNOOZE_EVENT"
    public static let directions = "DIRECTIONS"
    /// Opens a reply to everyone on the event, "Running 5 minutes late", for the user to send.
    public static let runningLate = "RUNNING_LATE"
    public static let yes = "INVITE_YES"
    public static let maybe = "INVITE_MAYBE"
    public static let no = "INVITE_NO"

    /// The PARTSTAT an invitation alert's button answers with.
    public static func partstat(_ action: String) -> String? {
        [yes: "ACCEPTED", maybe: "TENTATIVE", no: "DECLINED"][action]
    }
}

/// Event alert notification action identifiers, including multi-interval snooze actions.
public enum EventAlertAction {
    public static let snooze5 = AlertAction.snoozeEvent
    public static let snooze10 = "SNOOZE_EVENT_10"
    public static let snooze15 = "SNOOZE_EVENT_15"

    /// Minutes to snooze an event alert for a given action identifier, or nil if not a snooze action.
    public static func snoozeMinutes(_ action: String) -> Int? {
        switch action {
        case snooze5: 5
        case snooze10: 10
        case snooze15: 15
        default: nil
        }
    }
}

/// The ids an event alert push carries, plus what the extension adds once it has read the event.
public struct EventAlertPayload: Sendable, Equatable {
    /// The account's id at its server.
    public var accountId: String
    /// The calendar resource's path, canonical as the store keeps it.
    public var eventHref: String
    public var uid: String
    /// The occurrence's RECURRENCE-ID as a UTC instant, for one of a series.
    public var recurrenceId: Date?
    public var start: Date
    public var deviceId: String?
    public var enriched: Bool
    public var localAccountId: String?
    /// The event's meeting link, once read: Join opens it without the network.
    public var join: URL?
    /// `start` and `recurrenceId` as the push wrote them: Snooze sends them back unchanged.
    public var wireStart: String?
    public var wireRecurrenceId: String?
    /// What a newer server writes into the push itself (calendar.md "Event alerts"), so the alert needs no fetch:
    /// the title, the end, the place, up to ten guests' first names and how many there are, the calendar's color.
    public var title: String?
    public var end: Date?
    public var location: String?
    public var guests: [String] = []
    public var guestCount = 0
    public var calendarColor: String?

    /// The category for what the event offers: Join with a link, Directions with a place.
    public static func category(join: URL?, location: String?) -> String {
        if join != nil { return AlertCategory.event }
        if EventAlertText.place(location) != nil { return AlertCategory.eventPlace }
        return AlertCategory.eventPlain
    }

    public init(accountId: String, eventHref: String, uid: String, recurrenceId: Date? = nil, start: Date, deviceId: String? = nil,
                enriched: Bool = false, localAccountId: String? = nil, join: URL? = nil) {
        self.accountId = accountId
        self.eventHref = CalDAVClient.canonical(eventHref)
        self.uid = uid
        self.recurrenceId = recurrenceId
        self.start = start
        self.deviceId = deviceId
        self.enriched = enriched
        self.localAccountId = localAccountId
        self.join = join
    }

    public init?(userInfo: [AnyHashable: Any]) {
        guard userInfo["kind"] as? String == "event", let account = userInfo["accountId"] as? String,
              let href = userInfo["eventHref"] as? String, !href.isEmpty, let uid = userInfo["uid"] as? String,
              let start = (userInfo["start"] as? String).flatMap(Self.instant) else { return nil }
        self.init(accountId: account, eventHref: href, uid: uid, recurrenceId: (userInfo["recurrenceId"] as? String).flatMap(Self.instant),
                  start: start, deviceId: userInfo["deviceId"] as? String, enriched: userInfo["enriched"] as? String == "1",
                  localAccountId: (userInfo["localAccountId"] as? String).flatMap { AccountRegistry.isValidId($0) ? $0 : nil },
                  join: (userInfo["join"] as? String).flatMap(Self.cleanJoin))
        wireStart = userInfo["start"] as? String
        wireRecurrenceId = (userInfo["recurrenceId"] as? String).flatMap { Self.instant($0) == nil ? nil : $0 }
        title = (userInfo["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        end = (userInfo["end"] as? String).flatMap(Self.instant)
        location = userInfo["location"] as? String
        if let rawGuests = userInfo["guests"] as? [Any] {
            guests = rawGuests.compactMap { $0 as? String }
        } else if let json = userInfo["guestsJson"] as? String,
                  let data = json.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([String].self, from: data) {
            guests = decoded
        } else {
            guests = []
        }
        guestCount = (userInfo["guestCount"] as? Int)
            ?? (userInfo["guestCount"] as? NSNumber)?.intValue
            ?? (userInfo["guestCount"] as? String).flatMap(Int.init)
            ?? guests.count
        calendarColor = userInfo["calendarColor"] as? String
    }

    public var userInfo: [String: String] {
        var out = ["kind": "event", "accountId": accountId, "eventHref": eventHref, "uid": uid, "start": wireStart ?? Self.format(start)]
        out["recurrenceId"] = wireRecurrenceId ?? recurrenceId.map(Self.format)
        out["deviceId"] = deviceId
        if enriched { out["enriched"] = "1" }
        out["localAccountId"] = localAccountId
        out["join"] = join?.absoluteString
        out["title"] = title
        out["end"] = end.map(Self.format)
        out["location"] = location
        out["calendarColor"] = calendarColor
        if !guests.isEmpty, let data = try? JSONEncoder().encode(guests) {
            out["guestsJson"] = String(decoding: data, as: UTF8.self)
        }
        if guestCount > 0 {
            out["guestCount"] = String(guestCount)
        }
        return out
    }

    /// One alert per occurrence and local account, as the server's collapse id keeps one per occurrence.
    public static func notificationId(local: String, href: String, start: Date) -> String { "\(local)/event\(href)@\(format(start))" }

    /// A meeting link the app may open: https only, no user info.
    static func cleanJoin(_ text: String) -> URL? { SignInLink.clean(text) }

    public static func instant(_ text: String) -> Date? {
        let f = ISO8601DateFormatter()
        if let d = f.date(from: text) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: text) { return d }
        // iCalendar's basic form, as RECURRENCE-ID writes it.
        let b = DateFormatter()
        b.locale = Locale(identifier: "en_US_POSIX")
        b.timeZone = TimeZone(identifier: "UTC")
        b.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return b.date(from: text)
    }

    public static func format(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }
}

/// The occurrence an event alert is about, as read from the resource or the store.
public struct EventAlertEvent: Sendable, Equatable {
    public var summary: String
    public var start: Date
    public var end: Date
    public var location: String?
    public var join: URL?
    /// Everyone on the event but this account: Email guests writes to them.
    public var guests: [EmailAddress]
    /// The calendar's hex color (`#RRGGBB`), when known from the local store.
    public var calendarColor: String?

    public init(summary: String, start: Date, end: Date, location: String? = nil, join: URL? = nil, guests: [EmailAddress] = [],
                calendarColor: String? = nil) {
        self.summary = summary
        self.start = start
        self.end = end
        self.location = location
        self.join = join
        self.guests = guests
        self.calendarColor = calendarColor
    }

    /// The occurrence starting at `payload.start` in a resource's VEVENTs: its own override (by RECURRENCE-ID or
    /// start), else the series with its length moved to that start.
    public static func pick(_ events: [ICalEvent], for payload: EventAlertPayload, me: Set<String> = []) -> EventAlertEvent? {
        let mine = events.filter { $0.uid == payload.uid }
        let override = mine.first { e in
            guard let rid = e.recurrenceId.flatMap(EventAlertPayload.instant) else { return false }
            return rid == payload.recurrenceId || rid == payload.start
        } ?? mine.first { $0.recurrenceId != nil && $0.start == payload.start }
        guard let e = override ?? mine.first(where: { $0.recurrenceId == nil }) ?? mine.first else { return nil }
        let start = override == nil ? payload.start : e.start
        let end = start.addingTimeInterval(e.end.timeIntervalSince(e.start))
        var everyone = e.attendees.map { EmailAddress(name: $0.name, email: $0.email) }
        if let o = e.organizer, !everyone.contains(where: { $0.email.lowercased() == o.lowercased() }) { everyone.insert(EmailAddress(email: o), at: 0) }
        return EventAlertEvent(summary: e.summary, start: start, end: end, location: e.location, join: e.joinURL,
                               guests: everyone.filter { !me.contains($0.email.lowercased()) })
    }
}

/// What an event alert shows (design.md "Event alerts"): the title; the time and how soon; the place and who is coming.
public struct EventAlertText: Sendable, Equatable {
    public var title: String
    public var subtitle: String
    public var body: String

    public init(title: String, subtitle: String, body: String) {
        self.title = title
        self.subtitle = subtitle
        self.body = body
    }

    /// From the event as read from its resource or the store, written as the server writes it.
    public init(event: EventAlertEvent, account: String? = nil, zone: TimeZone = .current, now: Date = Date()) {
        let names = event.guests.map { g in
            (g.name?.isEmpty == false ? g.name! : String(g.email.split(separator: "@").first ?? "")).split(separator: " ").first.map(String.init) ?? ""
        }.filter { !$0.isEmpty }
        self.init(title: event.summary, start: event.start, end: event.end, startsIn: Self.startsIn(event.start, now: now),
                  place: event.location, guests: names, guestCount: names.count, account: account, zone: zone)
    }

    /// From what the server wrote: its title and "in 10 min" (`startsIn`), with the local time range put before it.
    public init(title: String, start: Date, end: Date?, startsIn: String, place: String?, guests: [String], guestCount: Int,
                account: String? = nil, zone: TimeZone = .current) {
        self.title = title.isEmpty ? "Event" : title
        let time = Self.range(start, end, zone: zone)
        let when = startsIn.isEmpty ? time : "\(time) · \(startsIn)"
        subtitle = account.map { "\($0) · \(when)" } ?? when
        body = [Self.place(place), Self.guestsLine(guests, count: guestCount)].compactMap { $0 }.joined(separator: " · ")
    }

    /// "2:00 – 2:30 PM" in the device's zone, or the start alone.
    public static func range(_ start: Date, _ end: Date?, zone: TimeZone = .current) -> String {
        guard let end, end > start else {
            var style = Date.FormatStyle(date: .omitted, time: .shortened)
            style.timeZone = zone
            return start.formatted(style)
        }
        var style = Date.IntervalFormatStyle(date: .omitted, time: .shortened)
        style.timeZone = zone
        return (start..<end).formatted(style)
    }

    /// "Thu, Dec 11, 2:00 – 3:00 PM": an invitation's day and time.
    public static func day(_ start: Date, _ end: Date?, zone: TimeZone = .current) -> String {
        var day = Date.FormatStyle().weekday(.abbreviated).month(.abbreviated).day()
        day.timeZone = zone
        return "\(start.formatted(day)), \(range(start, end, zone: zone))"
    }

    /// A place to show and give directions to: not a meeting link.
    public static func place(_ location: String?) -> String? {
        guard let p = location?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty,
              !p.lowercased().hasPrefix("http") else { return nil }
        return p
    }

    /// "with Lee, Dana and 3 more", as the server writes it.
    public static func guestsLine(_ names: [String], count: Int) -> String? {
        let shown = Array(names.prefix(count > 3 ? 2 : 3))
        guard !shown.isEmpty else { return nil }
        let more = max(count, names.count) - shown.count
        if more > 0 { return "with \(shown.joined(separator: ", ")) and \(more) more" }
        if shown.count == 1 { return "with \(shown[0])" }
        return "with \(shown.dropLast().joined(separator: ", ")) and \(shown.last!)"
    }

    /// "now", "in 10 min", "in 2 hr".
    public static func startsIn(_ start: Date, now: Date) -> String {
        let min = Int((start.timeIntervalSince(now) / 60).rounded())
        if min <= 0 { return "now" }
        if min < 60 { return "in \(min) min" }
        return "in \(Int((Double(min) / 60).rounded())) hr"
    }
}

extension CalDAVClient {
    /// One calendar resource by its path, as an event alert names it. Nil when it is gone.
    public func resource(_ href: String) async throws -> [ICalEvent]? {
        let (data, http) = try await request("GET", try url(href), contentType: "text/calendar")
        if http.statusCode == 404 || http.statusCode == 410 { return nil }
        guard http.statusCode == 200 else { throw Failure.status(http.statusCode) }
        return ICal.events(String(decoding: data, as: UTF8.self))
    }
}

extension PushDirectory.Entry {
    /// A CalDAV client for this account, on its session's origin, with the token as stored.
    public func calDAV(credential: Credential, transport: any HTTPTransport) -> CalDAVClient {
        CalDAVClient(sessionURL: sessionURL, credentials: Credentials(credential, transport: transport), transport: transport)
    }
}

extension PushDirectory {
    /// The accounts an event alert may be for, as for mail (`entries(for:)`).
    public func entries(for payload: EventAlertPayload, now: Date = Date()) -> [Entry] {
        entries(for: AlertPayload(accountId: payload.accountId, emailId: "", threadId: "", kind: .other, deviceId: payload.deviceId), now: now)
            .filter { $0.loginId == nil }
    }
}

extension AccountContext {
    /// Snooze on an event alert: the server sends this occurrence's alert again in `minutes` (1 to 120), unless by then
    /// it has ended, moved or gone. Returns when it will. Only for a server that sends event alerts.
    @discardableResult
    public func snoozeEventAlert(_ payload: EventAlertPayload, minutes: Int = 5) async throws -> Date? {
        let session = try await client.sessionIfNeeded()
        guard Self.offersEventAlerts(session) else { throw PushDeviceError.unsupported }
        var b = RequestBuilder()
        let call = b.add("EventAlert/snooze", [
            "accountId": .string(try await client.accountId()),
            "eventHref": .string(payload.eventHref),
            "start": .string(payload.wireStart ?? EventAlertPayload.format(payload.start)),
            "recurrenceId": (payload.wireRecurrenceId ?? payload.recurrenceId.map(EventAlertPayload.format)).map(JSONValue.string) ?? .null,
            "minutes": .number(Double(max(1, min(120, minutes)))),
        ])
        return try await client.call(b).result(call)["at"]?.string.flatMap(EventAlertPayload.instant)
    }

    /// The invitation an invitation alert is about, from the store, once the email and its event are here.
    public nonisolated func alertInvitation(emailId: String) -> Invitation? {
        let me = localCalendarMe()
        return (try? mail.read { try $0.invitations([emailId], me: me) })?[emailId]
    }

    /// The occurrence an event alert names, from the store: no network.
    public nonisolated func eventAlertEvent(_ payload: EventAlertPayload) -> EventAlertEvent? {
        guard let row = try? mail.read({ db in
            try Row.fetchOne(db, sql: """
                SELECT e.ics, c.color FROM event e
                LEFT JOIN calendar c ON c.href = e.calendar_href
                WHERE e.href = ?
                """, arguments: [payload.eventHref])
        }), let ics: String = row["ics"],
        var picked = EventAlertEvent.pick(ICal.events(ics), for: payload, me: localCalendarMe())
        else { return nil }
        picked.calendarColor = row["color"]
        return picked
    }
}

extension EventAlertText {
    /// The server's own text (a newer server writes it all, so no fetch is needed), with the local time put before
    /// its "in 10 min" and the account named when the device has more than one.
    public static func served(_ payload: EventAlertPayload, subtitle: String, body: String, account: String?,
                              zone: TimeZone = .current) -> EventAlertText {
        let time = range(payload.start, payload.end, zone: zone)
        let when = subtitle.isEmpty ? time : "\(time) · \(subtitle)"
        return EventAlertText(title: payload.title ?? "Event", subtitle: account.map { "\($0) · \(when)" } ?? when, body: body)
    }
}

extension AlertText {
    /// An invitation's alert as the server wrote it, with the event's local day and time after its title and the
    /// time of what it overlaps: "Overlaps Dentist 2:30 PM".
    public static func invitation(title: String, subtitle: String, body: String, payload: AlertPayload, account: String?,
                                  zone: TimeZone = .current) -> (title: String, subtitle: String, body: String) {
        var sub = subtitle
        if let start = payload.inviteStart {
            let day = EventAlertText.day(start, payload.inviteEnd, zone: zone)
            sub = sub.isEmpty ? day : "\(sub) · \(day)"
        }
        if let account { sub = sub.isEmpty ? account : "\(account) · \(sub)" }
        var lines = body.components(separatedBy: "\n")
        if let first = lines.first, first.hasPrefix("Overlaps "), let c = payload.conflicts.first {
            var t = Date.FormatStyle(date: .omitted, time: .shortened)
            t.timeZone = zone
            lines[0] = "\(first) \(c.start.formatted(t))"
        }
        return (title, sub, lines.joined(separator: "\n"))
    }
}
