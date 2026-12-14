import Foundation
import Testing
@testable import MailCore
@testable import MailUI

/// design.md "Command menu and search": event search, its filters, and the free stretches a day lookup lists.
@Suite struct EventSearchTests {
    let mail = FakeJMAPServer()
    let dav: FakeCalDAV
    let dir = URL.temporaryDirectory.appending(path: "courier-evsearch-\(UUID().uuidString)")
    let now = Date(timeIntervalSince1970: 1_796_000_000) // 2026-11-30T00:53Z
    var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }

    init() { dav = FakeCalDAV(mail: mail) }

    func context() async throws -> AccountContext {
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: mail.sessionURL, token: "t", transport: dav))
        try await ctx.syncCalendars(now: now)
        await ctx.waitForServer(300)
        return ctx
    }

    func fields(_ summary: String, _ start: String, location: String? = nil, notes: String? = nil,
                guests: [EventFields.Guest] = [], recurrence: String? = nil) -> EventFields {
        let s = ICal.wall(start)!
        return EventFields(summary: summary, start: s, end: s.addingTimeInterval(3600), timeZone: TimeZone(identifier: "UTC"),
                           location: location, notes: notes, guests: guests, recurrence: recurrence)
    }

    func search(_ ctx: AccountContext, _ text: String) throws -> [String] {
        let q = EventQuery.parse(text, now: now, calendar: utc)
        return try ctx.mail.read { try $0.searchEvents(q, now: now) }.map(\.summary)
    }

    @Test func filtersReadTheirValues() {
        let q = EventQuery.parse("with:priya lunch cal:work before:dec 5", now: now, calendar: utc)
        #expect(q.words == ["lunch"] && q.with == ["priya"] && q.cal == ["work"])
        #expect(q.before == utc.date(from: DateComponents(year: 2026, month: 12, day: 5)))
        #expect(EventQuery.parse("at:", now: now, calendar: utc).isEmpty)
    }

    @Test func wordsAndFiltersFindEventsOnePerSeries() async throws {
        let ctx = try await context()
        _ = try await ctx.createEvent(fields("Coffee", "20261203T150000", location: "Sightglass, Main St",
                                             guests: [.init(email: "priya@example.test", name: "Priya Shah")]))
        _ = try await ctx.createEvent(fields("Dentist", "20261125T100000", location: "Main St", notes: "Bring the forms"))
        _ = try await ctx.createEvent(fields("Standup", "20261201T090000", recurrence: "FREQ=DAILY;COUNT=5"))
        #expect(try search(ctx, "coffee") == ["Coffee"])
        #expect(try search(ctx, "with:priya") == ["Coffee"])
        #expect(try search(ctx, "at:sightglass") == ["Coffee"])
        #expect(try search(ctx, "forms") == ["Dentist"])
        // Upcoming first, then past.
        #expect(try search(ctx, "main") == ["Coffee", "Dentist"])
        #expect(try search(ctx, "main after:dec 1") == ["Coffee"])
        // A series is one result, at its next occurrence.
        let standup = try ctx.mail.read { try $0.searchEvents(EventQuery.parse("standup", now: now, calendar: utc), now: now) }
        #expect(standup.count == 1 && standup[0].start == ICal.wall("20261201T090000"))
        // Words found only in the iCalendar text's property names or zone are not matches.
        #expect(try search(ctx, "dtstart").isEmpty)
        #expect(try search(ctx, "vevent").isEmpty)
        #expect(try search(ctx, "100%").isEmpty)
    }

    @Test func onlyALineWithADayOrATimeMakesAnEventAsItStands() {
        let q = QuickAdd(now: now, calendar: utc) { $0.lowercased() == "sam" ? [.init(name: "Sam Lee", email: "sam@example.test")] : [] }
        let read = { (line: String) in CalendarLookup.makesEvent(q.parse(line)) }
        #expect(read("coffee with sam thu 4pm"))
        #expect(read("standup tomorrow"))
        #expect(!read("lunch with sam"))
        #expect(!read("thu 4pm"))
    }

    @Test func theMenuBarNamesTheNextOrCurrentMeeting() {
        let day = utc.date(from: DateComponents(year: 2026, month: 12, day: 10))!
        func item(_ name: String, _ from: Double, _ to: Double, link: Bool = false, answer: String? = nil, allDay: Bool = false) -> CalendarItem {
            CalendarItem(eventHref: name, recurrenceId: "", calendarHref: "c", calendarName: "Home", color: nil, uid: name,
                         start: day.addingTimeInterval(from * 3600), end: day.addingTimeInterval(to * 3600), allDay: allDay,
                         summary: name, location: nil, status: nil, joinURL: link ? URL(string: "https://meet.example.test/x") : nil, myPartstat: answer)
        }
        let items = [item("Standup", 9, 9.5, link: true), item("Review", 10, 11), item("Skipped", 10, 11, answer: "DECLINED"),
                     item("Holiday", 0, 24, allDay: true), item("Board prep", 33, 34)]
        let at = { (h: Double) in day.addingTimeInterval(h * 3600) }
        let early = MeetingAgenda(items, now: at(8.8), calendar: utc)
        #expect(early.today.map(\.summary) == ["Standup", "Review"] && early.tomorrow.map(\.summary) == ["Board prep"])
        #expect(early.title(at: at(8.8)) == "Standup in 12m" && early.joinTarget?.summary == "Standup")
        let during = MeetingAgenda(items, now: at(9.1), calendar: utc)
        #expect(during.title(at: at(9.1)) == "Standup · 24m left" && during.joinTarget?.summary == "Standup")
        // Under 15 minutes from the next one, the bar counts down to it.
        let late = MeetingAgenda(items, now: at(9.8), calendar: utc)
        #expect(late.title(at: at(9.8)) == "Review in 12m" && late.joinTarget == nil)
        #expect(MeetingAgenda(items, now: at(12), calendar: utc).title(at: at(12)).isEmpty)

        // The in-app banner: a meeting with a link, from a minute before until two minutes in.
        let minute = 1.0 / 60
        #expect(MeetingAgenda(items, now: at(9 - 2 * minute), calendar: utc).soon(at: at(9 - 2 * minute)) == nil)
        #expect(MeetingAgenda(items, now: at(9 - minute), calendar: utc).soon(at: at(9 - minute))?.summary == "Standup")
        #expect(MeetingAgenda(items, now: at(9 + minute), calendar: utc).soon(at: at(9 + minute))?.summary == "Standup")
        #expect(MeetingAgenda(items, now: at(9 + 3 * minute), calendar: utc).soon(at: at(9 + 3 * minute)) == nil)
        // No link, no banner.
        #expect(MeetingAgenda(items, now: at(10 - minute), calendar: utc).soon(at: at(10 - minute)) == nil)

        // Mobile calendar top Join strip: hidden until 5 minutes before start; stays while a linked meeting is under way,
        // hands off to a back-to-back meeting 5 minutes before it starts, and clears non-video blocks after 5 minutes in.
        #expect(MeetingAgenda(items, now: at(9 - 6 * minute), calendar: utc).upcomingStrip(at: at(9 - 6 * minute)) == nil)
        #expect(MeetingAgenda(items, now: at(9 - 5 * minute), calendar: utc).upcomingStrip(at: at(9 - 5 * minute))?.summary == "Standup")
        #expect(MeetingAgenda(items, now: at(9 + 15 * minute), calendar: utc).upcomingStrip(at: at(9 + 15 * minute))?.summary == "Standup")
        // Non-video block: shown 5 min before and 3 min in, hidden 10 min in.
        #expect(MeetingAgenda(items, now: at(10 - 6 * minute), calendar: utc).upcomingStrip(at: at(10 - 6 * minute)) == nil)
        #expect(MeetingAgenda(items, now: at(10 - 5 * minute), calendar: utc).upcomingStrip(at: at(10 - 5 * minute))?.summary == "Review")
        #expect(MeetingAgenda(items, now: at(10 + 3 * minute), calendar: utc).upcomingStrip(at: at(10 + 3 * minute))?.summary == "Review")
        #expect(MeetingAgenda(items, now: at(10 + 10 * minute), calendar: utc).upcomingStrip(at: at(10 + 10 * minute)) == nil)
        // Back-to-back handoff: 4 min before the 9:30 call starts while Standup (9:00–9:30) is still under way.
        let backToBack = [item("Standup", 9, 9.5, link: true), item("Sync", 9.5, 10, link: true)]
        #expect(MeetingAgenda(backToBack, now: at(9.5 - 6 * minute), calendar: utc).upcomingStrip(at: at(9.5 - 6 * minute))?.summary == "Standup")
        #expect(MeetingAgenda(backToBack, now: at(9.5 - 4 * minute), calendar: utc).upcomingStrip(at: at(9.5 - 4 * minute))?.summary == "Sync")
    }

    @Test @MainActor func freeStretchesAreHalfHoursInsideWorkingHours() {
        let day = utc.date(from: DateComponents(year: 2026, month: 12, day: 10))!
        func item(_ name: String, _ from: Double, _ to: Double) -> CalendarItem {
            CalendarItem(eventHref: name, recurrenceId: "", calendarHref: "c", calendarName: "Home", color: nil, uid: name,
                         start: day.addingTimeInterval(from * 3600), end: day.addingTimeInterval(to * 3600), allDay: false,
                         summary: name, location: nil, status: nil, joinURL: nil, myPartstat: nil)
        }
        let items = [item("Standup", 10, 11), item("Review", 11.25, 12), item("Lunch", 14, 15)]
        let gaps = AccountModel.gaps(items, day: day, now: day.addingTimeInterval(8 * 3600))
        #expect(gaps.map { ($0.start.timeIntervalSince(day) / 3600, $0.end.timeIntervalSince(day) / 3600) }.map { [$0.0, $0.1] }
            == [[9, 10], [12, 14], [15, 17.5]])
        #expect(gaps.map(\.note) == ["before Standup", "after Review, before Lunch", "end of working hours"])
        // From now on: a stretch already under way starts now.
        let later = AccountModel.gaps(items, day: day, now: day.addingTimeInterval(13 * 3600))
        #expect(later.first?.start == day.addingTimeInterval(13 * 3600) && later.first?.note == "before Lunch")
        #expect(AccountModel.gaps([], day: day, now: day).map(\.note) == ["all day"])
    }
}
