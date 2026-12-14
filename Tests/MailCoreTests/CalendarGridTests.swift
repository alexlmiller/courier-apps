import Foundation
import GRDB
import Testing
@testable import MailCore

// Ported from the work app's grid tests (`Tests/CalendarTests.swift`: `gridLayoutTests`, `gridClockTests`),
// on `CalendarItem`, plus the spec's Sunday week, Monday-to-Friday work week, merging and the mini month.

private func zoned(_ id: String) -> Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: id)!
    c.locale = Locale(identifier: "en_US")
    return c
}

/// The clock time `h` (hours; 24 and past are the next day) of `day` in `cal`, as a wall clock reads it.
private func clock(_ day: Date, _ h: Double, _ cal: Calendar) -> Date {
    let d = h >= 24 ? cal.date(byAdding: .day, value: Int(h / 24), to: day)! : day, hh = h.truncatingRemainder(dividingBy: 24)
    return cal.date(bySettingHour: Int(hh), minute: Int((hh - hh.rounded(.down)) * 60 + 0.5), second: 0, of: d)!
}

private func ev(_ id: String, _ day: Date, _ s: Double, _ e: Double, cal: Calendar, calendar: String = "me", allDay: Bool = false, days: Int = 1,
                uid: String? = nil, partstat: String? = nil) -> GridEvent {
    let start = allDay ? day : clock(day, s, cal)
    let end = allDay ? cal.date(byAdding: .day, value: days, to: day)! : clock(day, e, cal)
    return GridEvent(item: CalendarItem(eventHref: "/\(calendar)/\(id).ics", recurrenceId: "", calendarHref: calendar, calendarName: calendar, color: nil,
                                        uid: uid ?? id, start: start, end: end, allDay: allDay, summary: "Synthetic \(id)", location: nil, status: nil,
                                        joinURL: nil, myPartstat: partstat))
}

@Suite struct CalendarGridTests {
    let cal = zoned("America/Denver")
    /// Monday, November 23 2026.
    var monday: Date { cal.date(from: DateComponents(year: 2026, month: 11, day: 23))! }
    var week: [Date] { CalendarSpan(start: monday, days: 7, calendar: cal).dayStarts(cal) }

    func id(_ e: CalendarGrid.Block) -> String { String(e.item.item.eventHref.split(separator: "/").last!.dropLast(4)) }

    // MARK: Spans

    @Test func aWeekStartsOnSundayAndAWorkWeekOnMonday() {
        let wed = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 15))!
        let w = CalendarSpan.showing(wed, days: 7, calendar: cal), five = CalendarSpan.showing(wed, days: 5, calendar: cal)
        #expect(cal.component(.weekday, from: w.start) == 1 && cal.component(.day, from: w.start) == 6)
        #expect(cal.component(.weekday, from: five.start) == 2 && cal.component(.day, from: five.start) == 7)
        // A Saturday's work week is the next one; a Sunday's is the one it starts.
        let sat = cal.date(from: DateComponents(year: 2026, month: 12, day: 12))!, sun = cal.date(from: DateComponents(year: 2026, month: 12, day: 13))!
        #expect(cal.component(.day, from: CalendarSpan.showing(sat, days: 5, calendar: cal).start) == 14)
        #expect(cal.component(.day, from: CalendarSpan.showing(sun, days: 5, calendar: cal).start) == 14)
        // Moving a work week moves a week; other counts start on the day and move by their length.
        #expect(cal.component(.day, from: five.shifted(1, cal).start) == 14)
        let three = CalendarSpan.showing(wed, days: 3, calendar: cal)
        #expect(cal.component(.day, from: three.start) == 9 && cal.component(.day, from: three.shifted(-1, cal).start) == 6)
        #expect(CalendarSpan(start: wed, days: 40, calendar: cal).days == 14 && CalendarSpan(start: wed, days: 0, calendar: cal).days == 1)
    }

    @Test func resizingKeepsTodayOnScreen() {
        let today = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 10))!
        let w = CalendarSpan.showing(today, days: 7, calendar: cal)
        #expect(w.resized(1, today: today, cal).start == cal.startOfDay(for: today))
        let later = w.shifted(2, cal)
        #expect(later.resized(1, today: today, cal).start == later.start)
        #expect(w.bringing(today, cal) == w && w.bringing(cal.date(byAdding: .day, value: 20, to: today)!, cal) != w)
    }

    @Test func aSlidePassesTheSpansBetween() {
        let tue = cal.date(from: DateComponents(year: 2026, month: 12, day: 8))!
        func days(_ spans: [CalendarSpan]) -> [Int] { spans.map { cal.component(.day, from: $0.start) } }
        let day = CalendarSpan(start: tue, days: 1, calendar: cal)
        #expect(days(day.passing(to: day.moved(days: 3, cal), cal)) == [8, 9, 10, 11])
        #expect(days(day.passing(to: day.moved(days: -2, cal), cal)) == [6, 7, 8])
        #expect(days(day.passing(to: day, cal)) == [8])
        // Too far to pass through: the two ends side by side.
        #expect(days(day.passing(to: day.moved(days: 40, cal), limit: 10, cal)) == [8, 17])
        #expect(day.passing(to: day.moved(days: 11, cal), limit: 10, cal).count == 12)
        // Work weeks move a week at a time; spans that don't line up stop short of the target.
        let five = CalendarSpan.showing(tue, days: 5, calendar: cal)
        #expect(days(five.passing(to: CalendarSpan.showing(cal.date(byAdding: .day, value: 21, to: tue)!, days: 5, calendar: cal), cal)) == [7, 14, 21, 28])
        let three = CalendarSpan(start: tue, days: 3, calendar: cal)
        #expect(days(three.passing(to: CalendarSpan(start: cal.date(byAdding: .day, value: 7, to: tue)!, days: 3, calendar: cal), cal)) == [8, 11, 15])
        #expect(days(three.passing(to: CalendarSpan(start: cal.date(byAdding: .day, value: -7, to: tue)!, days: 3, calendar: cal), cal)) == [1, 5, 8])
    }

    @Test func titlesAndWeekNumbers() {
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 8))!
        let w = CalendarSpan.showing(now, days: 7, calendar: cal)
        #expect(w.title(now: now, cal).replacingOccurrences(of: "\u{2009}", with: " ") == "December 6 – 12")
        #expect(w.week(cal) == 50)
        #expect(CalendarSpan(start: now, days: 1, calendar: cal).title(now: now, cal) == "Tuesday, December 8")
        let span = CalendarSpan(start: cal.date(from: DateComponents(year: 2026, month: 12, day: 27))!, days: 7, calendar: cal)
        #expect(span.title(now: now, cal).contains("2027"))
    }

    // MARK: The grid

    @Test func overlappingEventsSitSideBySide() {
        let me = "me", team = "team", dana = "dana"
        let items = [ev("a", week[0], 10, 11, cal: cal, calendar: me), ev("b", week[0], 10.5, 11.5, cal: cal, calendar: dana),
                     ev("c", week[0], 10, 10.5, cal: cal, calendar: team), ev("d", week[0], 13, 14, cal: cal, calendar: dana),
                     ev("e", week[1], 10, 11, cal: cal, calendar: team)]
        let l = CalendarGrid.layout(items, days: week, calendar: cal, order: [me, team, dana])
        func block(_ name: String, _ day: Int = 0) -> CalendarGrid.Block? { l.blocks.first { id($0) == name && $0.day == day } }
        #expect(block("a")?.column == 0 && block("c")?.column == 1 && block("b")?.column == 1)
        #expect([block("a"), block("b"), block("c")].allSatisfy { $0?.columns == 2 })
        #expect(block("d")?.columns == 1 && block("e", 1)?.columns == 1)
        #expect(block("a")?.top == 10 && block("a")?.bottom == 11 && block("b")?.top == 10.5 && l.blocks.count == 5 && l.banners.isEmpty)
        let b2b = CalendarGrid.layout([ev("x", week[2], 9, 10, cal: cal), ev("y", week[2], 10, 11, cal: cal)], days: week, calendar: cal)
        #expect(b2b.blocks.allSatisfy { $0.columns == 1 && $0.column == 0 })
    }

    @Test func allDayAndLongEventsAreBannersInLanes() {
        let items = [ev("off", week[1], 0, 0, cal: cal, allDay: true, days: 3), ev("due", week[2], 0, 0, cal: cal, allDay: true),
                     ev("conf", week[4], 9, 24 + 17, cal: cal),
                     ev("long", cal.date(byAdding: .day, value: -2, to: week[0])!, 0, 0, cal: cal, allDay: true, days: 4),
                     ev("next", week[6], 0, 0, cal: cal, allDay: true, days: 3)]
        let b = CalendarGrid.layout(items, days: week, calendar: cal)
        func banner(_ name: String) -> CalendarGrid.Banner? { b.banners.first { $0.item.item.uid == name } }
        #expect(banner("off")?.first == 1 && banner("off")?.last == 3 && banner("due")?.first == 2 && banner("off")?.lane != banner("due")?.lane)
        #expect(banner("conf")?.first == 4 && banner("conf")?.last == 5 && b.blocks.isEmpty)
        #expect(banner("long")?.first == 0 && banner("long")?.last == 1 && banner("long")?.fromBefore == true && banner("long")?.untilAfter == false)
        #expect(banner("next")?.first == 6 && banner("next")?.untilAfter == true && b.lanes == 2)
        let crowd = (0..<5).map { ev("c\($0)", week[3], 0, 0, cal: cal, allDay: true) }
        let c = CalendarGrid.layout(crowd, days: week, calendar: cal)
        #expect(c.lanes == 5 && c.more == [3: 2])
        let phone = CalendarGrid.layout(crowd, days: week, calendar: cal, compact: true)
        #expect(phone.banners.count == 5 && phone.more == [3: 4])
        let outside = CalendarGrid.layout([ev("o", cal.date(byAdding: .day, value: 7, to: week[0])!, 9, 10, cal: cal),
                                           ev("p", cal.date(byAdding: .day, value: -1, to: week[0])!, 9, 10, cal: cal)], days: week, calendar: cal)
        #expect(outside.blocks.isEmpty && outside.banners.isEmpty)
    }

    @Test func midnightAndTheClocksChanging() {
        let tue = cal.date(from: DateComponents(year: 2026, month: 11, day: 24))!
        let days = CalendarSpan(start: tue, days: 3, calendar: cal).dayStarts(cal)
        let night = CalendarGrid.layout([ev("n", days[0], 22.5, 25, cal: cal)], days: days, calendar: cal)
        let first = night.blocks.first { $0.day == 0 }, second = night.blocks.first { $0.day == 1 }
        #expect(night.blocks.count == 2 && first?.top == 22.5 && first?.bottom == 24 && first?.untilAfter == true)
        #expect(second?.top == 0 && second?.bottom == 1 && second?.fromBefore == true)
        let edge = CalendarGrid.layout([ev("m", days[0], 23, 24, cal: cal), ev("z", days[1], 0, 0, cal: cal)], days: days, calendar: cal)
        #expect(edge.blocks.filter { id($0) == "m" }.map(\.day) == [0])
        #expect(edge.blocks.first { id($0) == "z" }.map { $0.day == 1 && $0.top == 0 && $0.bottom == CalendarGrid.minHours } == true)
        let spring = cal.date(from: DateComponents(year: 2026, month: 3, day: 8))!
        let s = CalendarGrid.layout([ev("s", spring, 1.5, 3.5, cal: cal)], days: [spring], calendar: cal)
        #expect(s.blocks.first.map { $0.top == 1.5 && $0.bottom == 3.5 } == true)
        let fall = cal.date(from: DateComponents(year: 2026, month: 11, day: 1))!
        let w = CalendarSpan.showing(fall, days: 7, calendar: cal).dayStarts(cal)
        #expect(w.count == 7 && Set(w.map { cal.component(.hour, from: $0) }) == [0])
    }

    @Test func layingOutABusyWeekIsFast() {
        let many = (0..<4).flatMap { k in week.flatMap { d in (0..<12).map { i in
            ev("m\(k)-\(i)-\(Int(d.timeIntervalSince1970))", d, 8 + Double(i) * 0.75, 9 + Double(i) * 0.75, cal: cal, calendar: "cal\(k)") } } }
        let clock = ContinuousClock()
        var l = CalendarGrid.Layout()
        let took = clock.measure { l = CalendarGrid.layout(many, days: week, calendar: cal, order: ["cal0", "cal1", "cal2", "cal3"]) }
        #expect(l.blocks.count == 336)
        #expect(took < .milliseconds(100))
    }

    // MARK: Merging, walking, the next meeting

    @Test func oneEventOnSeveralCalendarsDrawsOnceInTheFirstCalendarsColor() {
        let a = ev("pitch", week[2], 11, 12, cal: cal, calendar: "team", uid: "u1"), b = ev("pitch", week[2], 11, 12, cal: cal, calendar: "capital", uid: "u1")
        let other = ev("other", week[2], 11, 12, cal: cal, calendar: "team", uid: "u2")
        let merged = CalendarGrid.merge([a.item, b.item, other.item], order: ["personal", "capital", "team"])
        #expect(merged.count == 2)
        #expect(merged.first { $0.item.uid == "u1" }.map { $0.item.calendarHref == "capital" && $0.also == ["team"] } == true)
        // An occurrence of the same series on another day is its own event.
        let later = ev("pitch", week[3], 11, 12, cal: cal, calendar: "team", uid: "u1")
        #expect(CalendarGrid.merge([a.item, later.item], order: []).count == 2)
    }

    /// cf-mail-server `docs/extensions/calendar.md` "Copies of one meeting": a forwarded invitation saved by hand on a
    /// second calendar has its own UID.
    @Test func copiesWithoutAUIDMatchByTimeTitleAndPeople() {
        func item(_ id: String, _ calendar: String, _ title: String, start s: Double = 11, end e: Double = 12, people: Set<String> = [],
                  status: String? = nil) -> CalendarItem {
            var i = ev(id, week[2], s, e, cal: cal, calendar: calendar).item
            i.summary = title
            i.people = people
            i.status = status
            return i
        }
        let order = ["work", "home"]
        // Rule 2: same end, titles equal once case, spacing and an Invitation: or Re: prefix are gone.
        #expect(CalendarGrid.merge([item("a", "work", "Board  review"), item("b", "home", "Invitation: Re: board review")], order: order).count == 1)
        // A different end, a cancelled copy, or the same calendar is two meetings.
        #expect(CalendarGrid.merge([item("a", "work", "Board review"), item("b", "home", "Board review", end: 12.5)], order: order).count == 2)
        #expect(CalendarGrid.merge([item("a", "work", "Board review"), item("b", "home", "Board review", status: "CANCELLED")], order: order).count == 2)
        #expect(CalendarGrid.merge([item("a", "work", "Board review"), item("b", "work", "Board review")], order: order).count == 2)
        // Rule 3: one title inside the other, and a person in common.
        let dana: Set<String> = ["dana@example.test"]
        let merged = CalendarGrid.merge([item("a", "home", "Board review", people: dana), item("b", "work", "Q4 board review prep", people: dana)], order: order)
        #expect(merged.count == 1 && merged[0].item.calendarHref == "work" && merged[0].also == ["home"])
        #expect(CalendarGrid.merge([item("a", "home", "Board review", people: dana), item("b", "work", "Q4 board review prep", people: ["sam@example.test"])],
                                   order: order).count == 2)
    }

    /// cf-mail-server sync rules: a copy names its source in `X-COURIER-SYNC-OCC`, and folds into it whatever its title.
    @Test func aSyncRuleCopyFoldsIntoItsSourceAndTheOriginalShows() {
        func item(_ id: String, _ calendar: String, _ title: String, start s: Double = 11, copyOf: String? = nil, detail: Int = 0) -> CalendarItem {
            var i = ev(id, week[2], s, s + 1, cal: cal, calendar: calendar).item
            i.summary = title
            i.copyOf = copyOf
            i.detail = detail
            return i
        }
        let source = item("w1", "work", "Design review", detail: 8)
        let busy = item("cs1", "personal", "Busy", copyOf: "w1")
        // The copy's calendar is first in the sidebar, and the copy is listed first: the original still shows.
        for list in [[busy, source], [source, busy]] {
            let merged = CalendarGrid.merge(list, order: ["personal", "work"])
            #expect(merged.count == 1 && merged[0].item.uid == "w1" && merged[0].also == ["personal"])
        }
        // A full-details copy has more detail than a bare original, and still doesn't win.
        let full = item("cs2", "personal", "Design review", copyOf: "p1", detail: 6)
        #expect(CalendarGrid.merge([full, item("p1", "work", "Design review")], order: ["personal", "work"]).first?.item.uid == "p1")
        // Two copies of one source group without it; a copy at another time or an unrelated event at the same time doesn't.
        #expect(CalendarGrid.merge([busy, item("cs3", "family", "Out", copyOf: "w1")], order: []).count == 1)
        #expect(CalendarGrid.merge([source, item("cs4", "personal", "Busy", start: 13, copyOf: "w1")], order: []).count == 2)
        #expect(CalendarGrid.merge([item("w2", "work", "Lunch"), busy], order: []).count == 2)
    }

    @Test func twoRulesCanMirrorOneSourceIntoTheSameCalendar() {
        let original = ev("source", monday, 10, 11, cal: cal, calendar: "travel").item
        var a = ev("mirror1", monday, 10, 11, cal: cal, calendar: "personal").item
        var b = ev("mirror2", monday, 10, 11, cal: cal, calendar: "personal").item
        a.copyOf = original.uid
        b.copyOf = original.uid
        for items in [[original, a, b], [original, b, a], [a, original, b], [b, original, a], [a, b, original], [b, a, original]] {
            let merged = CalendarGrid.merge(items, order: ["personal", "travel"])
            #expect(merged == [GridEvent(item: original, also: ["personal"])])
        }
        #expect(CalendarGrid.merge([a, b], order: []).count == 1)
        let list = [a, original, b]
        #expect(CalendarGrid.merge(list, calendars: [], hidden: ["travel"]).isEmpty)
        let copies = CalendarGrid.merge(list, calendars: [], hidden: ["travel"], showHiddenCopies: true)
        #expect(copies.count == 1 && copies.first?.item.calendarHref == "personal")
        #expect(CalendarGrid.merge(list, calendars: [], hidden: ["personal"]) == [GridEvent(item: original)])
        #expect(CalendarGrid.merge([b], calendars: [], hidden: ["travel"]).count == 1)
        let next = ev("source", week[1], 10, 11, cal: cal, calendar: "travel").item
        #expect(CalendarGrid.merge([a, next], calendars: [], hidden: ["travel"]).first?.item == a)
        let invite = ev("other", monday, 10, 11, cal: cal, calendar: "work", uid: original.uid).item
        #expect(CalendarGrid.merge(list + [invite], calendars: [], hidden: ["travel"]).first?.item == invite)
        b.copyOf = "different"
        b.calendarHref = "family"
        a.summary = "Busy"
        b.summary = "Busy"
        #expect(CalendarGrid.merge([a, b], order: []).count == 2)
    }

    @Test func timelineFitsTheUsableSpaceAndAnchorsThePinch() {
        for height in [320.0, 416, 458, 556, 702] {
            let fit = CalendarTimeline(height: height, hours: CalendarTimeline.defaultHours)
            #expect(abs(fit.hourHeight * 10 + 2 * CalendarTimeline.inset - height) < 0.001)
            let y = height * 0.3
            let time = fit.hour(offset: fit.offset(hour: 9, at: CalendarTimeline.inset), at: y)
            for hours in [4.0, 5, 12, 16] {
                let zoomed = CalendarTimeline(height: height, hours: hours)
                for opening in [0.0, 9.0, 13.5, 23.9] {
                    let available = 24 * zoomed.hourHeight + 2 * CalendarTimeline.inset - height
                    let initial = zoomed.initialAnchor(hour: opening) * available
                    let target = zoomed.offset(hour: opening.rounded(.down), at: CalendarTimeline.inset)
                    #expect(abs(initial - target) < 0.001)
                }
                let offset = zoomed.offset(hour: time, at: y)
                #expect(abs(zoomed.hour(offset: offset, at: y) - time) < 0.001)
                #expect(zoomed.offset(hour: 0, at: y) == 0)
                #expect(zoomed.offset(hour: 24, at: y) <= 24 * zoomed.hourHeight + 16 - height)
            }
        }
        #expect(CalendarTimeline(height: 500, hours: 0).hours == 4)
        #expect(CalendarTimeline(height: 500, hours: 50).hours == 16)
        #expect(CalendarTimeline(height: 500, hours: .nan).hours == 10)
    }

    @Test func compactTimelineProtectsShortEventsAndMarksSmallOverlaps() {
        let items = [ev("prep", monday, 14.25, 14.5, cal: cal), ev("call", monday, 14.5, 15.5, cal: cal),
                     ev("hotel", monday, 17, 18, cal: cal), ev("flight", monday, 17 + 58.0 / 60, 19, cal: cal)]
        let layout = CalendarGrid.layout(items, days: [monday], calendar: cal, compact: true)
        #expect(layout.blocks.map(\.columns) == [1, 1, 1, 1])
        #expect(layout.blocks.map(\.overlapMinutes) == [0, 0, 0, 2])
        #expect(layout.blocks.last?.item.item.start == items.last?.item.start)
        for height in [21.0, 44, 55.5, 125] {
            let targets = CalendarTimeline.slots(layout.blocks).map { $0.target(hourHeight: height) }
            #expect(targets[0].upperBound - targets[0].lowerBound >= 43.99)
            for (left, right) in zip(targets, targets.dropFirst()) { #expect(left.upperBound <= right.lowerBound + 0.001) }
        }
        let overlap = [items[2], ev("other", monday, 17.5, 18.5, cal: cal)]
        #expect(CalendarGrid.layout(overlap, days: [monday], calendar: cal, compact: true).blocks.map(\.columns) == [2, 2])
        #expect(CalendarGrid.layout(items, days: [monday], calendar: cal).blocks.map(\.columns) == [1, 1, 2, 2])
    }

    @Test func compactLabelsKeepRoomsAndShortenCalls() {
        var e = ev("call", monday, 10, 11, cal: cal).item
        for (value, expected) in [("https://us02web.zoom.us/j/55501000001", "Zoom"),
                                  ("https://meet.google.com/abc-defg-hij", "Meet"),
                                  ("https://teams.microsoft.com/l/meetup-join/demo", "Teams"),
                                  ("Boardroom 4 — https://meet.google.com/abc-defg-hij", "Boardroom 4"),
                                  ("Join meeting: https://teams.cloud.microsoft/meet/demo", "Teams"),
                                  ("https://example.webex.com/meet/test", "Webex"),
                                  ("https://facetime.apple.com/join", "FaceTime"),
                                  ("https://whereby.com/room", "Whereby"), ("https://meet.jit.si/demo", "Jitsi"),
                                  ("tel:+13035550123;ext=10", "Phone"), ("+1 (303) 555-0142", "Phone"),
                                  ("+44 20 7946 0000,,123#", "Phone"), ("Meeting room 4", "Meeting room 4"),
                                  ("123 Main St", "123 Main St")] {
            e.location = value
            #expect(e.compactPlace == expected)
        }
        e.location = "https://calendar.example.test/event"
        #expect(e.compactPlace == nil)
        e.joinURL = URL(string: "https://meet.google.com/abc-defg-hij")
        e.location = "Conference room A"
        #expect(e.compactPlace == "Conference room A")
        e.location = nil
        #expect(e.compactPlace == "Meet")
    }

    @Test func migrationRecognizesPreviouslyCachedWorkLocations() throws {
        let queue = try DatabaseQueue()
        var migrator = DatabaseMigrator()
        MailStore.registerCalendar(&migrator)
        try migrator.migrate(queue, upTo: "calendar.copies")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO calendar (href,name,read_only,position) VALUES ('c','Work',1,0)")
            for kind in ["workingLocation", "default"] {
                let body = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:u\r\nDTSTART;VALUE=DATE:20261123\r\nSUMMARY:Home\r\nX-GOOGLE-EVENT-TYPE:\(kind)\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
                try db.execute(sql: "INSERT INTO event (href,calendar_href,uid,ics,recurring,fetched_at) VALUES (?,'c','u',?,0,0)",
                               arguments: [kind, body])
            }
        }
        try migrator.migrate(queue)
        let locations = try queue.read { try String.fetchAll($0, sql: "SELECT href FROM event WHERE working_location = 1") }
        #expect(locations == ["workingLocation"])
    }

    @Test func onlyTypedWorkLocationsAreMarkedInTheCache() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "locations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try MailStore(path: dir.appending(path: "mail.sqlite").path)
        try store.write { db in
            try db.execute(sql: "INSERT INTO calendar (href,name,read_only,position) VALUES ('c','Work',1,0)")
            for typed in [true, false] {
                let ics = """
                BEGIN:VCALENDAR
                BEGIN:VEVENT
                UID:office
                DTSTART;VALUE=DATE:20261123
                SUMMARY:Home
                \(typed ? "X-GOOGLE-EVENT-TYPE:workingLocation" : "X-GOOGLE-EVENT-TYPE:default")
                END:VEVENT
                END:VCALENDAR
                """
                let resource = DAVResource(href: "c/office.ics", etag: "1", data: nil)
                try db.storeEvent(PreparedEvent(resource, ics: ics, instances: nil, me: [], zone: cal.timeZone), calendar: "c")
                let stored = try db.occurrences(from: monday, to: week[1])
                #expect(stored.first?.workingLocation == typed)
            }
        }
    }

    @Test func ofTwoOriginalsTheWritableOneThenTheFullerOneShows() {
        func item(_ id: String, _ calendar: String, detail: Int) -> CalendarItem {
            var i = ev(id, week[2], 11, 12, cal: cal, calendar: calendar, uid: "u1").item
            i.detail = detail
            return i
        }
        let order = ["home", "work", "feed"]
        #expect(CalendarGrid.merge([item("a", "home", detail: 0), item("b", "work", detail: 12)], order: order).first?.item.calendarHref == "work")
        #expect(CalendarGrid.merge([item("a", "work", detail: 0), item("b", "feed", detail: 12)], order: order, readOnly: ["feed"])
            .first?.item.calendarHref == "work")
    }

    @Test func aCopyNamesItsSourceAndAnEventCountsItsDetail() {
        let copy = """
            BEGIN:VCALENDAR\r
            BEGIN:VEVENT\r
            UID:cs\(String(repeating: "0", count: 40))\r
            DTSTART:20261210T170000Z\r
            DTEND:20261210T180000Z\r
            SUMMARY:Busy\r
            X-COURIER-SYNC-RULE:r1\r
            X-COURIER-SYNC-OCC:w1@example.test|20261210T170000Z\r
            END:VEVENT\r
            END:VCALENDAR\r

            """
        let e = ICal.events(copy).first
        #expect(e?.copyOf == "w1@example.test" && e?.detail == 0)
        let source = """
            BEGIN:VCALENDAR\r
            BEGIN:VEVENT\r
            UID:w1@example.test\r
            DTSTART:20261210T170000Z\r
            DTEND:20261210T180000Z\r
            SUMMARY:Design review\r
            LOCATION:Room 4\r
            ATTENDEE;PARTSTAT=ACCEPTED:mailto:bo@example.test\r
            END:VEVENT\r
            END:VCALENDAR\r

            """
        let s = ICal.events(source).first
        #expect(s?.copyOf == nil && s?.detail == 10)
    }

    @Test func anOccurrenceKeepsItsPeople() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "grid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try MailStore(path: dir.appending(path: "mail.sqlite").path)
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 9, minute: 48))!
        try store.write { db in try SampleCalendar.make(db, now: now, me: "casey@example.test", zone: cal.timeZone) }
        let w = CalendarSpan.showing(now, days: 7, calendar: cal)
        let items = try store.read { try $0.occurrences(from: w.start, to: w.end(cal)) }
        #expect(items.contains { !$0.people.isEmpty && $0.people.allSatisfy { $0 == $0.lowercased() && $0.contains("@") } })
    }

    @Test func walkingEventsAndTheNextMeeting() {
        let now = clock(week[1], 10.5, cal)
        let items = [ev("past", week[1], 9, 10, cal: cal), ev("now", week[1], 10, 11, cal: cal), ev("soon", week[1], 12, 13, cal: cal),
                     ev("no", week[1], 11, 11.5, cal: cal, partstat: "DECLINED"), ev("day", week[1], 0, 0, cal: cal, allDay: true)]
        #expect(CalendarGrid.next(in: items, now: now)?.item.uid == "soon")
        let first = CalendarGrid.neighbor(of: nil, in: items, by: 1, now: now)
        #expect(first?.item.uid == "day")
        #expect(CalendarGrid.neighbor(of: items[1].id, in: items, by: 1, now: now)?.item.uid == "no")
        #expect(CalendarGrid.neighbor(of: items[0].id, in: items, by: -1, now: now)?.item.uid == "day")
        #expect(CalendarGrid.neighbor(of: nil, in: items, by: -1, now: now)?.item.uid == "now")
    }

    @Test func offHoursAndWhereTheGridOpens() {
        let off = CalendarGrid.offHours([week[6], week[1]], calendar: cal)   // Sunday, Tuesday
        #expect(off[0] == [0..<24] && off[1] == [0..<9, 17.5..<24])
        #expect(CalendarGrid.openingHour([week[1]], now: clock(week[1], 14.5, cal), calendar: cal) == 13.5)
        #expect(CalendarGrid.openingHour([week[2]], now: clock(week[1], 14.5, cal), calendar: cal) == 9)
    }

    // MARK: The mini month

    @Test func theMiniMonthRunsSundayToSaturday() {
        let dec = cal.date(from: DateComponents(year: 2026, month: 12, day: 15))!
        let rows = MiniMonth.rows(dec, cal)
        #expect(rows.count == 5 && rows.allSatisfy { $0.count == 7 })
        #expect(cal.component(.day, from: rows[0][0]) == 29 && cal.component(.weekday, from: rows[0][0]) == 1)
        #expect(MiniMonth.weekdays(cal).first == "S")
        let a = cal.date(from: DateComponents(year: 2026, month: 12, day: 8))!, b = cal.date(from: DateComponents(year: 2026, month: 12, day: 10))!
        #expect(MiniMonth.span(from: a, to: b, cal) == CalendarSpan(start: a, days: 3, calendar: cal))
        #expect(MiniMonth.span(from: b, to: a, cal) == CalendarSpan(start: a, days: 3, calendar: cal))
        let far = cal.date(from: DateComponents(year: 2027, month: 1, day: 20))!
        #expect(MiniMonth.span(from: a, to: far, cal).days == 14 && MiniMonth.span(from: a, to: far, cal).start == a)
        let back = MiniMonth.span(from: far, to: a, cal)
        #expect(back.days == 14 && back.end(cal) == cal.date(byAdding: .day, value: 1, to: far)!)
    }

    @Test func theMockupWeekIsStored() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "grid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try MailStore(path: dir.appending(path: "mail.sqlite").path)
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 9, minute: 48))!
        try store.write { db in try SampleCalendar.make(db, now: now, me: "casey@example.test", zone: cal.timeZone) }
        let w = CalendarSpan.showing(now, days: 7, calendar: cal)
        let items = try store.read { try $0.occurrences(from: w.start, to: w.end(cal)) }
        let merged = CalendarGrid.merge(items, order: try store.read { try $0.calendars() }.map(\.href))
        // The weekday Standup is one event with five occurrences in the week.
        #expect(merged.count == SampleCalendar.events.count + 4)
        #expect(merged.filter { $0.item.summary == "Standup" }.count == 5)
        #expect(merged.first { $0.item.summary == "Pitch: Northwind Robotics" }?.also.count == 1)
        #expect(merged.first { $0.item.summary == "Vendor demo" }?.item.declined == true)
        #expect(CalendarGrid.next(in: merged, now: now)?.item.summary == "Lease review with Priya")
    }
}
