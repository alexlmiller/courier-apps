import Foundation
import GRDB

/// The week the calendar mockups show (docs/mockups/calendar, MacWeek), as stored events: the same made-up people and
/// places, in the week of `now` (Sunday to Saturday). No real events.
enum SampleCalendar {
    struct Cal { let href, name, color: String; var readOnly = false }
    static let personal = Cal(href: "/dav/calendars/casey/personal/", name: "Personal", color: "#2563EB")
    static let capital = Cal(href: "/dav/calendars/casey/capital/", name: "fund.example.test", color: "#0F766E")
    static let family = Cal(href: "/dav/calendars/casey/family/", name: "Family", color: "#C2410C")
    static let team = Cal(href: "/dav/calendars/casey/team/", name: "Team", color: "#7C3AED", readOnly: true)
    static let quinn = Cal(href: "/dav/calendars/casey/quinn/", name: "Quinn", color: "#C2410C", readOnly: true)
    static let calendars = [personal, capital, family, team, quinn]

    struct Event {
        let cal: Cal
        let title: String
        /// Day of the week, 0 for Sunday.
        let day: Int
        /// Hours of the day; an all-day event's `start` is unused and `days` says how many.
        var start = 0.0, end = 0.0
        var allDay = false, days = 1
        var place: String?
        var url: String?
        /// Casey's answer as a guest: NEEDS-ACTION, TENTATIVE, DECLINED.
        var answer: String?
        /// Also on these calendars (the same UID).
        var also: [Cal] = []
        /// Casey organizes it and invites these (name, address).
        var guests: [(String, String)] = []
        /// A weekday series: one resource, an occurrence Monday to Friday.
        var weekdays = false
    }

    static let events: [Event] = [
        Event(cal: family, title: "Quinn’s mom visiting", day: 2, allDay: true, days: 3),
        Event(cal: personal, title: "Rent due", day: 2, allDay: true),
        Event(cal: team, title: "Tom out of office", day: 5, allDay: true),
        Event(cal: personal, title: "Farmers market", day: 0, start: 10, end: 11),
        Event(cal: capital, title: "Portfolio review", day: 1, start: 10, end: 11),
        Event(cal: personal, title: "Gym", day: 1, start: 13, end: 14),
        Event(cal: team, title: "1:1 Tom", day: 1, start: 15, end: 15.5),
        Event(cal: personal, title: "Lease review with Priya", day: 2, start: 10, end: 10.5),
        Event(cal: capital, title: "Pitch: Northwind Robotics", day: 2, start: 11, end: 12, place: "Meet",
              url: "https://meet.google.com/abc-defg-hij", also: [team]),
        Event(cal: personal, title: "Lunch with Sam", day: 2, start: 12.5, end: 13.5, place: "Tartine"),
        Event(cal: personal, title: "CPA year-end plan", day: 2, start: 14, end: 15, place: "Zoom", answer: "NEEDS-ACTION"),
        Event(cal: family, title: "Dentist", day: 2, start: 14.5, end: 15.5),
        Event(cal: family, title: "Quinn’s recital", day: 2, start: 16, end: 17, place: "Lincoln School"),
        Event(cal: personal, title: "Deep work", day: 3, start: 10, end: 11.5),
        Event(cal: capital, title: "Board prep", day: 3, start: 13, end: 14),
        Event(cal: capital, title: "Pitch: Halcyon Bio", day: 4, start: 11, end: 11.75),
        Event(cal: team, title: "Design sync", day: 4, start: 14, end: 15),
        Event(cal: family, title: "School pickup", day: 4, start: 16, end: 16.75),
        Event(cal: capital, title: "LP update call", day: 5, start: 10, end: 11, place: "Zoom", url: "https://zoom.us/j/5550100"),
        Event(cal: personal, title: "Vendor demo", day: 5, start: 14, end: 14.5, answer: "DECLINED"),
        Event(cal: personal, title: "Weekly review", day: 5, start: 15, end: 16),
        Event(cal: quinn, title: "Trailhead hike with Quinn", day: 6, start: 9, end: 11, place: "Tennessee Valley"),
        Event(cal: capital, title: "Standup", day: 1, start: 9, end: 9.5,
              guests: [("Sam Ortega", "sam@example.test"), ("Dana Whitlock", "dana@example.test")], weekdays: true),
    ]

    /// The UID `make` gives the event with this title.
    static func uid(of title: String) -> String? { events.firstIndex { $0.title == title }.map { "mock-event-\($0)@example.test" } }

    /// `links`: event title to the Message-ID of the email it was made from.
    static func make(_ db: Database, now: Date, me: String, zone: TimeZone = .current, links: [String: String] = [:], mockup: Bool = true) throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        let today = cal.startOfDay(for: now)
        let sunday = cal.date(byAdding: .day, value: -(cal.component(.weekday, from: today) - 1), to: today)!
        for (i, c) in calendars.enumerated() {
            try db.execute(sql: "INSERT INTO calendar (href, name, color, read_only, position) VALUES (?, ?, ?, ?, ?)",
                           arguments: [c.href, c.name, c.color, c.readOnly, i])
        }
        for (i, var e) in events.enumerated() {
            if !mockup { e.url = nil }
            let day = cal.date(byAdding: .day, value: e.day, to: sunday)!
            let uid = "mock-event-\(i)@example.test"
            for c in [e.cal] + e.also {
                var ics = text(e, uid: uid, day: day, cal: cal, me: me)
                if let mid = links[e.title] {
                    ics = ics.replacingOccurrences(of: "UID:\(uid)", with: "UID:\(uid)\r\nLINK;LINKREL=related;VALUE=URI:mid:\(mid)")
                }
                let href = c.href + "mock-\(i).ics"
                // A series is stored the way the server sends it: the rule, and its occurrences expanded (here, from four
                // weeks back to eight ahead).
                var instances: [ICalEvent]?
                if e.weekdays {
                    var one = e
                    one.weekdays = false
                    instances = (-4...8).flatMap { w in (0..<5).compactMap { d -> ICalEvent? in
                        let at = cal.date(byAdding: .day, value: w * 7 + d, to: day)!
                        let start = ICalWrite.utc(cal.date(byAdding: .minute, value: Int(e.start * 60), to: at)!)
                        let ics = text(one, uid: uid, day: at, cal: cal, me: me)
                            .replacingOccurrences(of: "UID:\(uid)", with: "UID:\(uid)\r\nRECURRENCE-ID:\(start)")
                        return ICal.events(ics, local: zone).first
                    } }
                }
                try db.storeEvent(PreparedEvent(DAVResource(href: href, etag: "\"mock\""), ics: ics, instances: instances, me: [me], zone: zone),
                                  calendar: c.href)
            }
        }
    }

    static func text(_ e: Event, uid: String, day: Date, cal: Calendar, me: String) -> String {
        func at(_ h: Double) -> Date { cal.date(byAdding: .minute, value: Int(h * 60), to: day)! }
        func date(_ d: Date) -> String {
            let c = cal.dateComponents([.year, .month, .day], from: d)
            return String(format: "%04d%02d%02d", c.year!, c.month!, c.day!)
        }
        var lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//courier//mockup//EN", "BEGIN:VEVENT", "UID:\(uid)",
                     "DTSTAMP:20261201T000000Z", "SUMMARY:\(ICalWrite.escape(e.title))"]
        if e.allDay {
            lines += ["DTSTART;VALUE=DATE:\(date(day))", "DTEND;VALUE=DATE:\(date(cal.date(byAdding: .day, value: e.days, to: day)!))"]
        } else {
            lines += ["DTSTART:\(ICalWrite.utc(at(e.start)))", "DTEND:\(ICalWrite.utc(at(e.end)))"]
        }
        if let p = e.place { lines.append("LOCATION:\(ICalWrite.escape(p))") }
        if let u = e.url { lines.append("URL:\(u)") }
        if e.weekdays { lines.append("RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR") }
        if !e.guests.isEmpty {
            lines.append("ORGANIZER;CN=Casey:mailto:\(me)")
            lines += e.guests.map { "ATTENDEE;CN=\($0.0);PARTSTAT=ACCEPTED:mailto:\($0.1)" }
        }
        if let a = e.answer {
            lines += ["ORGANIZER;CN=Priya Raman:mailto:priya@example.test", "ATTENDEE;CN=Priya Raman;PARTSTAT=ACCEPTED:mailto:priya@example.test",
                      "ATTENDEE;CN=Casey;PARTSTAT=\(a):mailto:\(me)",
                      "ATTENDEE;CN=Dana Whitlock;PARTSTAT=ACCEPTED:mailto:dana@whitlocklaw.example"]
        }
        lines += ["END:VEVENT", "END:VCALENDAR"]
        return lines.joined(separator: "\r\n") + "\r\n"
    }
}
