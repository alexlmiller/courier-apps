import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// design.md "Calendar writes": the queue, its preconditions, and edits to a series.
@Suite struct CalendarWriteTests {
    let mail = FakeJMAPServer()
    let dav: FakeCalDAV
    let dir = URL.temporaryDirectory.appending(path: "courier-calw-\(UUID().uuidString)")
    let now = Date(timeIntervalSince1970: 1_796_000_000) // 2026-11-30T00:53Z
    static let cal = FakeCalDAV.calendar

    init() { dav = FakeCalDAV(mail: mail) }

    func context() async throws -> AccountContext {
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: mail.sessionURL, token: "t", transport: dav))
        try ctx.mail.write { try $0.execute(sql: "INSERT INTO identity (id, name, email) VALUES ('i1', 'Alex', 'me@example.test')") }
        try await ctx.syncCalendars(now: now)
        // The changes' own sync would race the flushes these tests run by hand at a chosen time.
        await ctx.waitForServer(300)
        return ctx
    }

    func items(_ ctx: AccountContext) throws -> [CalendarItem] {
        try ctx.mail.read { try $0.occurrences(from: now.addingTimeInterval(-86_400 * 30), to: now.addingTimeInterval(86_400 * 30)) }
    }

    func pending(_ ctx: AccountContext) throws -> [CalendarChange] { try ctx.work.calendarChanges() }
    var writes: [(method: String, path: String, headers: [String: String], body: String)] { dav.state.withLock { $0.writes } }
    func server(_ name: String) -> String? { dav.state.withLock { $0.events[Self.cal + name]?.ics } }

    func fields(_ summary: String, _ start: String, hours: Double = 1) -> EventFields {
        let s = ICal.wall(start)!
        return EventFields(summary: summary, start: s, end: s.addingTimeInterval(hours * 3600), timeZone: TimeZone(identifier: "UTC"))
    }

    @Test func newEventsUseTheChosenCollectionAndExplicitDestinationsWin() async throws {
        let ctx = try await context()
        let home = "/dav/calendars/me/home-alternate/"
        try ctx.mail.write { try $0.execute(sql: "INSERT INTO calendar (href, name, read_only, position) VALUES (?, 'Home', 0, 1)", arguments: [home]) }
        try await ctx.setCalendarSettings(CalendarSettings(defaultCalendarHref: home), sync: false)
        try ctx.mail.write { try $0.execute(sql: "UPDATE calendar SET name = 'Renamed' WHERE href = ?", arguments: [home]) }
        let first = try await ctx.createEvent(fields("Dinner", "20261204T180000"))
        let second = try await ctx.createEvent(fields("Call", "20261205T100000"), calendar: Self.cal)
        let changes = try pending(ctx)
        #expect(changes.first { $0.href == first }?.calendar == home)
        #expect(changes.first { $0.href == second }?.calendar == Self.cal)
        #expect(ctx.calendarSettings().defaultCalendarHref == home)
    }

    @Test func aLostDefaultDoesNotSilentlyRedirectAnEvent() async throws {
        let ctx = try await context()
        let event = fields("Dinner", "20261204T180000")
        try await ctx.setCalendarSettings(CalendarSettings(defaultCalendarHref: "/away/"), sync: false)
        await #expect(throws: CalendarWriteError.noCalendar) { try await ctx.createEvent(event) }
        try ctx.mail.write { try $0.execute(sql: "INSERT INTO calendar (href, name, read_only, position) VALUES ('/away/', 'Away', 1, 1)") }
        await #expect(throws: CalendarWriteError.noCalendar) { try await ctx.createEvent(event) }
        await #expect(throws: CalendarWriteError.readOnly) { try await ctx.createEvent(event, calendar: "/away/") }
        #expect(try pending(ctx).isEmpty)
        try await ctx.createEvent(event, calendar: Self.cal)
        #expect(try pending(ctx).first?.calendar == Self.cal)
    }

    @Test func importMakesIndependentCopiesInTheChosenCalendarWithOneUndo() async throws {
        let ctx = try await context()
        let work = "/dav/calendars/me/work/"
        try ctx.mail.write { try $0.execute(sql: "INSERT INTO calendar (href, name, read_only, position) VALUES (?, 'Work', 0, 1)", arguments: [work]) }
        var coffee = fields("Coffee", "20261203T150000")
        coffee.guests = [.init(email: "guest@example.test")]
        coffee.alerts = [600]
        coffee.emailLink = "private@example.test"
        try await ctx.importEvents([coffee, fields("Lunch", "20261204T180000")], calendar: work)
        let changes = try pending(ctx)
        #expect(changes.count == 2)
        #expect(Set(changes.map(\.href)).count == 2)
        #expect(changes.allSatisfy { $0.calendar == work && $0.isNew && $0.quiet })
        for change in changes {
            let text = try #require(change.ics)
            #expect(!text.contains("ATTENDEE") && !text.contains("ORGANIZER") && !text.contains("mid:"))
            #expect(!text.contains("VALARM") && !text.contains("ACTION:NONE") && !text.contains("ACTION:DISPLAY") && !text.contains("ACTION:EMAIL"))
        }
        #expect(try items(ctx).map(\.summary) == ["Coffee", "Lunch"])
        #expect(try await ctx.undoCalendarChange())
        #expect(try items(ctx).isEmpty)
        #expect(try pending(ctx).isEmpty)
    }

    @Test func importRechecksTheCalendarBeforeWriting() async throws {
        let ctx = try await context()
        let events = [fields("Lunch", "20261204T180000")]
        try ctx.mail.write { try $0.execute(sql: "UPDATE calendar SET read_only = 1") }
        await #expect(throws: CalendarWriteError.readOnly) { try await ctx.importEvents(events, calendar: Self.cal) }
        await #expect(throws: CalendarWriteError.noCalendar) { try await ctx.importEvents(events, calendar: "/gone/") }
        #expect(try items(ctx).isEmpty)
        #expect(try pending(ctx).isEmpty)
    }

    @Test func aNewEventShowsAtOnceAndLandsWithItsETag() async throws {
        let ctx = try await context()
        let href = try await ctx.createEvent(fields("Coffee", "20261203T150000"))
        #expect(try items(ctx).map(\.summary) == ["Coffee"])
        #expect(try pending(ctx).count == 1)
        try await ctx.flushCalendarChanges(now: now)
        #expect(try pending(ctx).isEmpty)
        let w = writes
        #expect(w.count == 1 && w[0].method == "PUT" && w[0].headers["If-None-Match"] == "*" && w[0].path == href)
        let stored = try ctx.mail.read { try String.fetchOne($0, sql: "SELECT etag FROM event WHERE href = ?", arguments: [href]) }
        #expect(stored != nil && stored == dav.state.withLock { $0.events[href]?.etag })
        #expect(try items(ctx).map(\.summary) == ["Coffee"])
    }

    /// Another calendar picked in the editor: the event is put there first, then taken out of the old one quietly,
    /// as one change that one Undo takes back.
    @Test func aChangedCalendarIsSavedAsAMove() async throws {
        let ctx = try await context()
        let work = "/dav/calendars/me/work/"
        try ctx.mail.write { try $0.execute(sql: "INSERT INTO calendar (href, name, read_only, position) VALUES (?, 'Work', 0, 1)", arguments: [work]) }
        let href = try await ctx.createEvent(fields("Coffee", "20261203T150000"))
        try await ctx.flushCalendarChanges(now: now)
        let item = try #require(try items(ctx).first)
        var f = try await ctx.eventFields(item)
        f.summary = "Coffee with Priya"
        try await ctx.updateEvent(item, to: f, notify: false, moveTo: work)
        let p = try pending(ctx)
        #expect(p.map(\.method) == ["PUT", "DELETE"])
        #expect(p[0].calendar == work && p[0].isNew && p[0].ics?.contains("Coffee with Priya") == true)
        #expect(p[1].href == href && p[1].quiet)
        #expect(try items(ctx).map(\.calendarHref) == [work])
        #expect(try items(ctx).map(\.summary) == ["Coffee with Priya"])
        #expect(try await ctx.undoCalendarChange())
        #expect(try items(ctx).map(\.calendarHref) == [Self.cal])
        #expect(try items(ctx).map(\.summary) == ["Coffee"])
    }

    @Test func editsMadeOfflineGoOutAsOneWrite() async throws {
        let ctx = try await context()
        try await ctx.createEvent(fields("Coffee", "20261203T150000"))
        let item = try #require(try items(ctx).first)
        var f = try await ctx.eventFields(item)
        f.summary = "Coffee with Priya"
        try await ctx.updateEvent(item, to: f)
        #expect(try pending(ctx).count == 1)
        try await ctx.flushCalendarChanges(now: now)
        #expect(writes.count == 1)
        #expect(writes[0].body.contains("SUMMARY:Coffee with Priya"))
        // Deleting an event that never reached the server sends nothing.
        let ctx2Item = try #require(try items(ctx).first)
        try await ctx.deleteEvent(ctx2Item)
        try await ctx.flushCalendarChanges(now: now)
        #expect(writes.last?.method == "DELETE" && writes.last?.headers["If-Match"] != nil)
        #expect(try items(ctx).isEmpty)
    }

    @Test func aDeleteOfANeverSentEventSendsNothing() async throws {
        let ctx = try await context()
        try await ctx.createEvent(fields("Coffee", "20261203T150000"))
        try await ctx.deleteEvent(try #require(try items(ctx).first))
        #expect(try pending(ctx).isEmpty)
        try await ctx.flushCalendarChanges(now: now)
        #expect(writes.isEmpty)
        #expect(try items(ctx).isEmpty)
    }

    @Test func anEditCarriesItsETagAndKeepsWhatItDidNotTouch() async throws {
        dav.put("one.ics", CalendarTests.vevent("one", "20261202T150000Z", "20261202T160000Z", summary: "Review",
                                                 extra: "X-ODD;FOO=\"a:b\":kept as is\r\nSEQUENCE:2\r\n"))
        let ctx = try await context()
        let item = try #require(try items(ctx).first)
        var f = try await ctx.eventFields(item)
        f.location = "Room 4"
        try await ctx.updateEvent(item, to: f)
        try await ctx.flushCalendarChanges(now: now)
        let w = try #require(writes.first)
        #expect(w.headers["If-Match"] == "\"e2\"")
        // Guest messages wait out the server's hold, so Undo never reaches a guest.
        #expect(w.headers["Schedule-Send"] == "hold")
        #expect(w.body.contains("X-ODD;FOO=\"a:b\":kept as is\r\n"))
        #expect(w.body.contains("DTSTART:20261202T150000Z\r\n"))
        #expect(w.body.contains("LOCATION:Room 4\r\n"))
        #expect(w.body.contains("SEQUENCE:3\r\n"))
        #expect(try items(ctx).first?.location == "Room 4")
    }

    @Test func aChangeElsewhereWinsAndTheLocalChangeIsDropped() async throws {
        dav.put("one.ics", CalendarTests.vevent("one", "20261202T150000Z", "20261202T160000Z", summary: "Review"))
        let ctx = try await context()
        let events = ctx.events()
        let item = try #require(try items(ctx).first)
        var f = try await ctx.eventFields(item)
        f.summary = "Mine"
        try await ctx.updateEvent(item, to: f)
        dav.put("one.ics", CalendarTests.vevent("one", "20261202T150000Z", "20261202T160000Z", summary: "Theirs"))
        try await ctx.flushCalendarChanges(now: now)
        #expect(try pending(ctx).isEmpty)
        #expect(try items(ctx).map(\.summary) == ["Theirs"])
        var undone: String?
        for await e in events { if case .calendarChangeUndone(let t) = e { undone = t; break } }
        #expect(undone == "“Mine” changed elsewhere")
    }

    @Test func aRefusalTakesTheChangeBack() async throws {
        dav.put("one.ics", CalendarTests.vevent("one", "20261202T150000Z", "20261202T160000Z", summary: "Review"))
        let ctx = try await context()
        let item = try #require(try items(ctx).first)
        var f = try await ctx.eventFields(item)
        f.summary = "Mine"
        try await ctx.updateEvent(item, to: f)
        #expect(try items(ctx).map(\.summary) == ["Mine"])
        dav.state.withLock { $0.forced = [403] }
        try await ctx.flushCalendarChanges(now: now)
        #expect(try pending(ctx).isEmpty)
        #expect(try items(ctx).map(\.summary) == ["Review"])
    }

    @Test func transientRefusalsBackOffWithoutDiscardingTheChange() async throws {
        let ctx = try await context()
        try await ctx.createEvent(fields("Coffee", "20261203T150000"))
        dav.state.withLock { $0.forced = [503, 503] }
        try await ctx.flushCalendarChanges(now: now)
        var c = try #require(try pending(ctx).first)
        #expect(c.attempts == 1 && c.nextAt == now.addingTimeInterval(5))
        // Not before its time.
        try await ctx.flushCalendarChanges(now: now.addingTimeInterval(4))
        #expect(writes.count == 1)
        try await ctx.flushCalendarChanges(now: now.addingTimeInterval(6))
        c = try #require(try pending(ctx).first)
        #expect(c.attempts == 2 && c.nextAt == now.addingTimeInterval(16))
        try await ctx.flushCalendarChanges(now: now.addingTimeInterval(20))
        #expect(try pending(ctx).isEmpty)
        #expect(try items(ctx).map(\.summary) == ["Coffee"])

        try await ctx.createEvent(fields("Lunch", "20261204T150000"))
        dav.state.withLock { $0.forced = Array(repeating: 503, count: 8) }
        var attempt = now.addingTimeInterval(30)
        for delay in [5.0, 10, 20, 40, 80, 160, 300, 300] {
            try await ctx.flushCalendarChanges(now: attempt)
            attempt = attempt.addingTimeInterval(delay)
            #expect(try pending(ctx).first?.nextAt == attempt)
            #expect(try items(ctx).map(\.summary) == ["Coffee", "Lunch"])
        }
        try await ctx.flushCalendarChanges(now: attempt)
        #expect(try pending(ctx).isEmpty)
        #expect(try items(ctx).map(\.summary) == ["Coffee", "Lunch"])
    }

    @Test(arguments: [true, false]) func lostUpdateReplyKeepsTheNextEdit(_ failedReadback: Bool) async throws {
        dav.put("one.ics", CalendarTests.vevent("one", "20261202T150000Z", "20261202T160000Z", summary: "Review"))
        let ctx = try await context()
        let item = try #require(try items(ctx).first)
        var f = try await ctx.eventFields(item)
        f.location = "Room 4"
        try await ctx.updateEvent(item, to: f)
        dav.state.withLock { $0.dropNextPutReply = true }
        await #expect(throws: JMAPError.self) { try await ctx.flushCalendarChanges(now: now) }
        #expect(server("one.ics")?.contains("LOCATION:Room 4") == true)

        f.summary = "Follow-up"
        try await ctx.updateEvent(item, to: f)
        #expect(try pending(ctx).count == 2)
        if failedReadback {
            dav.state.withLock { $0.failing.insert(item.eventHref) }
            try await ctx.flushCalendarChanges(now: now.addingTimeInterval(5))
            #expect(try pending(ctx).count == 2)
            #expect(try items(ctx).first?.summary == "Follow-up")
            dav.state.withLock { $0.failing.removeAll() }
        }
        try await ctx.flushCalendarChanges(now: now.addingTimeInterval(15))
        #expect(try pending(ctx).isEmpty)
        #expect(writes.first?.body == writes[1].body)
        #expect(writes.last?.headers["If-Match"] == "\"e3\"")
        #expect(server("one.ics")?.contains("LOCATION:Room 4") == true)
        #expect(server("one.ics")?.contains("SUMMARY:Follow-up") == true)
        #expect(try items(ctx).first?.summary == "Follow-up")
    }

    @Test func aCreateWhoseAnswerWasLostIsDoneWhenTheReplayIsRefused() async throws {
        let ctx = try await context()
        let href = try await ctx.createEvent(fields("Coffee", "20261203T150000"))
        dav.put(String(href.dropFirst(Self.cal.count)), server(String(href.dropFirst(Self.cal.count))) ?? CalendarTests.vevent("x", "20261203T150000Z", "20261203T160000Z", summary: "Coffee"))
        try await ctx.flushCalendarChanges(now: now)
        #expect(try pending(ctx).isEmpty)
        #expect(try items(ctx).map(\.summary) == ["Coffee"])
    }

    @Test func aPutAnsweredWithoutAnETagIsReadBack() async throws {
        dav.state.withLock { $0.rewritesPuts = true }
        let ctx = try await context()
        let href = try await ctx.createEvent(fields("Coffee", "20261203T150000"))
        try await ctx.flushCalendarChanges(now: now)
        let row = try ctx.mail.read { try Row.fetchOne($0, sql: "SELECT etag, ics FROM event WHERE href = ?", arguments: [href]) }
        #expect(row?["etag"] == dav.state.withLock { $0.events[href]?.etag })
        #expect((row?["ics"] as String?)?.contains("X-SERVER:1") == true)
        // The next edit is made against the ETag read back.
        let item = try #require(try items(ctx).first)
        var f = try await ctx.eventFields(item)
        f.summary = "Tea"
        try await ctx.updateEvent(item, to: f)
        try await ctx.flushCalendarChanges(now: now)
        #expect(writes.last?.headers["If-Match"] == dav.state.withLock { _ in row?["etag"] as String? })
        #expect(try pending(ctx).isEmpty)
    }

    @Test func aSyncMeanwhileKeepsTheChangeShown() async throws {
        dav.put("one.ics", CalendarTests.vevent("one", "20261202T150000Z", "20261202T160000Z", summary: "Review"))
        let ctx = try await context()
        let item = try #require(try items(ctx).first)
        var f = try await ctx.eventFields(item)
        f.summary = "Mine"
        try await ctx.updateEvent(item, to: f)
        try await ctx.createEvent(fields("Coffee", "20261203T150000"))
        dav.state.withLock { $0.rejectTokens = true }
        try await ctx.syncCalendars(now: now)
        #expect(try items(ctx).map(\.summary) == ["Mine", "Coffee"])
    }

    @Test func aGuestsQuietDeleteSendsScheduleReplyF() async throws {
        dav.put("inv.ics", CalendarTests.vevent("inv", "20261202T150000Z", "20261202T160000Z", summary: "Invite",
                                                 extra: "ORGANIZER:mailto:dana@example.test\r\nATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:me@example.test\r\n"))
        let ctx = try await context()
        try await ctx.deleteEvent(try #require(try items(ctx).first), notify: false)
        try await ctx.flushCalendarChanges(now: now)
        #expect(writes.first?.headers["Schedule-Reply"] == "F")
        #expect(writes.first?.headers["Schedule-Send"] == "none")
        #expect(server("inv.ics") == nil)
    }

    @Test func dontSendTellsNoGuestOfAChange() async throws {
        dav.put("org.ics", CalendarTests.vevent("org", "20261202T150000Z", "20261202T160000Z", summary: "Planning",
                                                 extra: "ORGANIZER:mailto:me@example.test\r\nATTENDEE;PARTSTAT=ACCEPTED:mailto:sam@example.test\r\n"))
        let ctx = try await context()
        let item = try #require(try items(ctx).first)
        var f = try await ctx.eventFields(item)
        f.location = "Room 2"
        try await ctx.updateEvent(item, to: f, notify: false)
        try await ctx.flushCalendarChanges(now: now)
        #expect(writes.first?.headers["Schedule-Send"] == "none")
        #expect(writes.first?.headers["Schedule-Reply"] == nil)
    }

    @Test func answeringSetsThisAccountsPartstat() async throws {
        dav.put("inv.ics", CalendarTests.vevent("inv", "20261202T150000Z", "20261202T160000Z", summary: "Invite",
                                                 extra: "ORGANIZER:mailto:dana@example.test\r\nATTENDEE;PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:me@example.test\r\n" +
                                                     "ATTENDEE;PARTSTAT=ACCEPTED:mailto:sam@example.test\r\n"))
        let ctx = try await context()
        try await ctx.respond(try #require(try items(ctx).first), partstat: "ACCEPTED")
        #expect(try items(ctx).first?.myPartstat == "ACCEPTED")
        try await ctx.flushCalendarChanges(now: now)
        let body = try #require(writes.first?.body)
        #expect(body.contains("ATTENDEE;PARTSTAT=ACCEPTED:mailto:me@example.test"))
        #expect(body.contains("ATTENDEE;PARTSTAT=ACCEPTED:mailto:sam@example.test"))
        #expect(!body.contains("RSVP=TRUE:mailto:me"))
    }

    @Test func aQuickAddLineBecomesAnEvent() async throws {
        let ctx = try await context()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let qa = QuickAdd(now: now, calendar: cal, contacts: { _ in [.init(name: "Priya", email: "priya@example.test")] })
        let r = qa.parse("Coffee with Priya thu 3pm at Sightglass")
        let f = try #require(EventFields(r))
        #expect(f.guests == [.init(email: "priya@example.test", name: "Priya")])
        try await ctx.createEvent(f)
        let item = try #require(try items(ctx).first)
        #expect(item.location == "Sightglass")
        #expect(item.start == cal.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 15)))
        // A line with a problem makes no event.
        #expect(EventFields(qa.parse("Coffee feb 30")) == nil)
    }

    // MARK: A series

    func series(_ ctx: inout AccountContext?) async throws -> [CalendarItem] {
        dav.put("daily.ics", CalendarTests.vevent("daily", "20261201T170000Z", "20261201T173000Z", summary: "Standup", extra: "RRULE:FREQ=DAILY;COUNT=5\r\n"))
        let c = try await context()
        ctx = c
        return try items(c).filter { $0.summary == "Standup" }
    }

    /// A calendar move takes the whole series, whatever scope the edit names: one change set, one Undo.
    @Test func movingPartOfASeriesMovesTheWholeSeriesAsOneChange() async throws {
        var c: AccountContext?
        let list = try await series(&c)
        let ctx = try #require(c)
        let work = "/dav/calendars/me/work/"
        try ctx.mail.write { try $0.execute(sql: "INSERT INTO calendar (href, name, read_only, position) VALUES (?, 'Work', 0, 1)", arguments: [work]) }
        var f = try await ctx.eventFields(list[2])
        f.summary = "Team standup"
        try await ctx.updateEvent(list[2], scope: .this, to: f, notify: false, moveTo: work)
        let p = try pending(ctx)
        #expect(p.map(\.method) == ["PUT", "DELETE"])
        #expect(p[0].calendar == work)
        let moved = try items(ctx).filter { $0.calendarHref == work }
        #expect(moved.count == 5 && moved.allSatisfy { $0.summary == "Team standup" })
        #expect(try await ctx.undoCalendarChange())
        #expect(try items(ctx).filter { $0.calendarHref == work }.isEmpty)
        #expect(try items(ctx).filter { $0.summary == "Standup" }.count == 5)
    }

    @Test func oneOccurrenceBecomesAnOverride() async throws {
        var c: AccountContext?
        let list = try await series(&c)
        let ctx = try #require(c)
        var f = try await ctx.eventFields(list[2])
        #expect(f.start == list[2].start)
        f.start = f.start.addingTimeInterval(3600)
        f.end = f.end.addingTimeInterval(3600)
        try await ctx.updateEvent(list[2], scope: .this, to: f)
        let shown = try items(ctx).filter { $0.summary == "Standup" }.map(\.start)
        #expect(shown == list.map(\.start).enumerated().map { $0.offset == 2 ? $0.element.addingTimeInterval(3600) : $0.element }.sorted())
        try await ctx.flushCalendarChanges(now: now)
        let body = try #require(writes.first?.body)
        #expect(body.contains("RRULE:FREQ=DAILY;COUNT=5\r\n"))
        let override = try #require(body.components(separatedBy: "BEGIN:VEVENT").last)
        #expect(override.contains("RECURRENCE-ID:20261203T170000Z\r\n"))
        #expect(override.contains("DTSTART:20261203T180000Z\r\nDTEND:20261203T183000Z\r\n"))
        #expect(!override.contains("RRULE"))
    }

    @Test func thisAndFollowingEndsTheSeriesAndStartsAnother() async throws {
        var c: AccountContext?
        let list = try await series(&c)
        let ctx = try #require(c)
        var f = try await ctx.eventFields(list[3])
        f.summary = "Standup (new room)"
        try await ctx.updateEvent(list[3], scope: .following, to: f)
        let shown = try items(ctx).map(\.summary)
        #expect(shown == ["Standup", "Standup", "Standup", "Standup (new room)", "Standup (new room)"])
        try await ctx.flushCalendarChanges(now: now)
        #expect(writes.count == 2)
        #expect(writes[0].body.contains("RRULE:FREQ=DAILY;UNTIL=20261204T165959Z\r\n"))
        #expect(writes[1].headers["If-None-Match"] == "*")
        #expect(writes[1].body.contains("RRULE:FREQ=DAILY;COUNT=2\r\n"))
        #expect(writes[1].body.contains("DTSTART:20261204T170000Z\r\n"))
        #expect(writes[1].body.contains("SUMMARY:Standup (new room)\r\n"))
        #expect(!writes[1].body.contains("UID:daily\r\n"))
    }

    @Test func movingTheWholeSeriesMovesEveryOccurrence() async throws {
        var c: AccountContext?
        let list = try await series(&c)
        let ctx = try #require(c)
        var f = try await ctx.eventFields(list[1])
        f.start = f.start.addingTimeInterval(1800)
        f.end = f.end.addingTimeInterval(1800)
        try await ctx.updateEvent(list[1], scope: .all, to: f)
        #expect(try items(ctx).map(\.start) == list.map { $0.start.addingTimeInterval(1800) })
        try await ctx.flushCalendarChanges(now: now)
        #expect(writes.first?.body.contains("DTSTART:20261201T173000Z\r\nDTEND:20261201T180000Z\r\n") == true)
    }

    @Test func deletingOneOccurrenceAddsAnExdate() async throws {
        var c: AccountContext?
        let list = try await series(&c)
        let ctx = try #require(c)
        try await ctx.deleteEvent(list[1], scope: .this)
        #expect(try items(ctx).count == 4)
        try await ctx.flushCalendarChanges(now: now)
        #expect(writes.first?.body.contains("EXDATE:20261202T170000Z\r\n") == true)
        // The first occurrence and following: the whole series goes.
        let first = try #require(try items(ctx).first)
        try await ctx.deleteEvent(first, scope: .following)
        try await ctx.flushCalendarChanges(now: now)
        #expect(writes.last?.method == "DELETE")
    }

    // MARK: Writing iCalendar

    @Test func anOrganizerWithNoNameHasNoEmptyCommonName() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let f = EventFields(summary: "Guests", start: start, end: start.addingTimeInterval(3600), guests: [.init(email: "sam@example.test", name: nil)])
        for name in [nil, ""] as [String?] {
            var c = ICalDoc.Component("VEVENT")
            EventText.write(f, over: nil, into: &c, organizer: (name: name, email: "me@example.test"), isMaster: true, local: .gmt, now: start)
            let text = ICalDoc(root: ICalDoc.Component("VCALENDAR", children: [c])).serialized()
            #expect(text.contains("ORGANIZER:mailto:me@example.test\r\n"), "\(text)")
        }
    }

    @Test func linesAreFoldedAt75OctetsAndTextIsEscaped() throws {
        var c = ICalDoc.Component("VEVENT")
        c.setText("DESCRIPTION", "Notes; with, commas\nand é" + String(repeating: "x", count: 80))
        let text = ICalDoc(root: ICalDoc.Component("VCALENDAR", children: [c])).serialized()
        for line in text.components(separatedBy: "\r\n") { #expect(line.utf8.count <= 75) }
        let back = try #require(ICal.lines(text).first { $0.name == "DESCRIPTION" })
        #expect(ICal.text(back.value) == "Notes; with, commas\nand é" + String(repeating: "x", count: 80))
    }

    @Test func aNewTimedEventCarriesItsZoneAndReadsBackToTheSameInstant() async throws {
        let ctx = try await context()
        let la = TimeZone(identifier: "America/Los_Angeles")!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = la
        for (m, d) in [(1, 15), (7, 15)] {
            let start = cal.date(from: DateComponents(year: 2027, month: m, day: d, hour: 9))!
            let f = EventFields(summary: "Zoned", start: start, end: start.addingTimeInterval(3600), timeZone: la,
                                guests: [.init(email: "priya@example.test", name: "Priya")], alerts: [600])
            let href = try await ctx.createEvent(f)
            let ics = try #require(try ctx.mail.read { try String.fetchOne($0, sql: "SELECT ics FROM event WHERE href = ?", arguments: [href]) })
            #expect(ics.contains("DTSTART;TZID=America/Los_Angeles:2027\(String(format: "%02d", m))15T090000\r\n"))
            #expect(ics.contains("BEGIN:VTIMEZONE\r\nTZID:America/Los_Angeles\r\n"))
            #expect(ics.contains("RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=2SU"))
            #expect(ics.contains("RRULE:FREQ=YEARLY;BYMONTH=11;BYDAY=1SU"))
            #expect(ics.contains("ORGANIZER;CN=Alex:mailto:me@example.test"))
            #expect(ics.contains("TRIGGER:-PT10M"))
            #expect(ICal.events(ics).first?.start == start)
            // The VTIMEZONE alone, as another reader would see it, gives the same instant.
            let customOnly = ics.replacingOccurrences(of: "TZID=America/Los_Angeles", with: "TZID=Pacific Custom")
                .replacingOccurrences(of: "TZID:America/Los_Angeles", with: "TZID:Pacific Custom")
            #expect(ICal.events(customOnly).first?.start == start)
        }
    }

    @Test func anAllDayEventIsWrittenAsDates() async throws {
        let ctx = try await context()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let day = cal.date(from: DateComponents(year: 2026, month: 12, day: 8))!
        let href = try await ctx.createEvent(EventFields(summary: "Offsite", start: day, end: cal.date(byAdding: .day, value: 2, to: day)!, allDay: true))
        let ics = try #require(try ctx.mail.read { try String.fetchOne($0, sql: "SELECT ics FROM event WHERE href = ?", arguments: [href]) })
        #expect(ics.contains("DTSTART;VALUE=DATE:20261208\r\nDTEND;VALUE=DATE:20261210\r\n"))
        #expect(!ics.contains("VTIMEZONE"))
    }

    @Test func quickAddRangeSurvivesTheEditorAndCalendarWrite() async throws {
        let ctx = try await context()
        let parser = QuickAdd(now: now)
        var draft = QuickAddState(text: "Trip? from feb 11 to feb 14 2027")
        draft.read(parser)
        let fields = try #require(draft.event)
        #expect(fields.summary == "Trip?" && fields.allDay)
        var editor = EditorState(item: nil, fields: fields, calendar: "/home/")
        #expect(editor.when.contains("2027"))
        editor.whenEdited = true
        editor.readWhenForSave(parser)
        #expect(editor.canSave && editor.saved == fields)
        let href = try await ctx.createEvent(editor.saved)
        let ics = try #require(try ctx.mail.read { try String.fetchOne($0, sql: "SELECT ics FROM event WHERE href = ?", arguments: [href]) })
        #expect(ics.contains("DTSTART;VALUE=DATE:20270211\r\nDTEND;VALUE=DATE:20270215\r\n"))
    }

    // MARK: Undo and details

    @Test func undoingACreateNotYetSentSendsNothing() async throws {
        let ctx = try await context()
        try await ctx.createEvent(fields("Coffee", "20261203T150000"))
        #expect(try await ctx.undoCalendarChange())
        #expect(try pending(ctx).isEmpty)
        #expect(try items(ctx).isEmpty)
        try await ctx.flushCalendarChanges(now: now)
        #expect(writes.isEmpty)
        // Nothing is left to undo.
        #expect(try await ctx.undoCalendarChange() == false)
    }

    @Test func undoingASentEditWritesTheEventBack() async throws {
        dav.put("one.ics", CalendarTests.vevent("one", "20261202T150000Z", "20261202T160000Z", summary: "Review"))
        let ctx = try await context()
        let item = try #require(try items(ctx).first)
        var f = try await ctx.eventFields(item)
        f.summary = "Review moved"
        try await ctx.updateEvent(item, to: f, notify: false)
        try await ctx.flushCalendarChanges(now: now)
        #expect(server("one.ics")?.contains("SUMMARY:Review moved") == true)
        #expect(try await ctx.undoCalendarChange())
        #expect(try items(ctx).map(\.summary) == ["Review"])
        try await ctx.flushCalendarChanges(now: now)
        let w = writes
        #expect(w.count == 2 && w[1].method == "PUT" && w[1].headers["If-Match"] != nil && !w[1].body.contains("moved"))
        // A change guests were told nothing of is undone without telling them.
        #expect(w[1].headers["Schedule-Send"] == "none")
    }

    @Test func undoingASentDeleteMakesTheEventAgain() async throws {
        dav.put("one.ics", CalendarTests.vevent("one", "20261202T150000Z", "20261202T160000Z", summary: "Review"))
        let ctx = try await context()
        try await ctx.deleteEvent(try #require(try items(ctx).first))
        try await ctx.flushCalendarChanges(now: now)
        #expect(server("one.ics") == nil)
        #expect(try await ctx.undoCalendarChange())
        try await ctx.flushCalendarChanges(now: now)
        let w = writes
        #expect(w.last?.method == "PUT" && w.last?.headers["If-None-Match"] == "*" && w.last?.headers["Schedule-Send"] == "hold")
        #expect(server("one.ics")?.contains("SUMMARY:Review") == true)
        #expect(try items(ctx).map(\.summary) == ["Review"])
    }

    @Test func undoExpires() async throws {
        let ctx = try await context()
        try await ctx.createEvent(fields("Coffee", "20261203T150000"))
        #expect(try await ctx.undoCalendarChange(now: Date().addingTimeInterval(6)) == false)
        #expect(try items(ctx).count == 1)
    }

    @Test func detailsNameTheGuestsAndTheRule() async throws {
        dav.put("one.ics", CalendarTests.vevent("one", "20261202T150000Z", "20261202T153000Z", summary: "Standup", extra: """
            RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR\r
            ORGANIZER:mailto:maya@example.test\r
            ATTENDEE;CN=Maya;PARTSTAT=ACCEPTED:mailto:maya@example.test\r
            ATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:me@example.test\r
            ATTENDEE;CN=Tom;PARTSTAT=TENTATIVE:mailto:tom@example.test\r

            """))
        let ctx = try await context()
        let item = try #require(try items(ctx).first)
        let d = try await ctx.eventDetails(item)
        #expect(d.recurring && d.repeats == "every weekday" && !d.readOnly && !d.pending)
        #expect(!d.mine && d.myAnswer == "NEEDS-ACTION" && d.otherGuests.map(\.email) == ["maya@example.test", "tom@example.test"])
        #expect(AccountContext.repeatWords("FREQ=WEEKLY;INTERVAL=2;BYDAY=TU") == "every 2 weeks on Tuesday")
        #expect(AccountContext.repeatWords("FREQ=DAILY") == "every day" && AccountContext.repeatWords("FREQ=YEARLY") == "every year")
    }

    @Test func aZonedEventDoesNotRepeat() async throws {
        let ctx = try await context()
        var f = fields("Coffee", "20261203T150000")
        f.timeZone = TimeZone(identifier: "America/Denver")
        try await ctx.createEvent(f)
        let d = try await ctx.eventDetails(try #require(try items(ctx).first))
        // Its VTIMEZONE carries a yearly RRULE for daylight saving; that is no repeat.
        #expect(d.repeats == nil && !d.recurring)
    }

    @Test func anEventFromAnEmailLinksBackToIt() async throws {
        let ctx = try await context()
        var f = fields("Coffee", "20261203T150000")
        f.emailLink = "<abc@example.test>"
        try await ctx.createEvent(f)
        try await ctx.flushCalendarChanges(now: now)
        let path = try #require(writes.last?.path)
        let name = String(path.split(separator: "/").last ?? "")
        let ics = try #require(server(name))
        #expect(ics.contains("LINK;LINKREL=related;VALUE=URI:mid:abc@example.test"))
        let item = try #require(try items(ctx).first)
        #expect(try await ctx.eventDetails(item).fields.emailLink == "abc@example.test")
        // Changing something else keeps the link; clearing it takes the LINK away.
        var g = try await ctx.eventFields(item)
        g.summary = "Coffee with Priya"
        try await ctx.updateEvent(item, to: g)
        let changed = try #require(try items(ctx).first)
        #expect(try await ctx.eventFields(changed).emailLink == "abc@example.test")
        g.emailLink = nil
        try await ctx.updateEvent(changed, to: g)
        let cleared = try #require(try items(ctx).first)
        #expect(try await ctx.eventFields(cleared).emailLink == nil)
        try ctx.mail.write { db in
            try db.execute(sql: "INSERT INTO email (id, thread_id, received_at, message_id) VALUES ('e1', 't1', 0, '<abc@example.test>')")
        }
        let found = try ctx.mail.read { try $0.email(messageId: "abc@example.test") }
        #expect(found?.threadId == "t1")
        let missing = try ctx.mail.read { try $0.email(messageId: "<other@example.test>") }
        #expect(missing == nil)
    }

    @Test func anInvitationEmailShowsItsEventOverlapsAndGuests() async throws {
        dav.put("inv.ics", CalendarTests.vevent("inv", "20261202T150000Z", "20261202T160000Z", summary: "Year-end plan", extra: """
            ORGANIZER;CN=Priya:mailto:priya@example.test\r
            ATTENDEE;CN=Priya;PARTSTAT=ACCEPTED:mailto:priya@example.test\r
            ATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:me@example.test\r
            ATTENDEE;CN=Dana;PARTSTAT=NEEDS-ACTION:mailto:dana@example.test\r

            """))
        dav.put("dentist.ics", CalendarTests.vevent("dentist", "20261202T153000Z", "20261202T163000Z", summary: "Dentist"))
        let ctx = try await context()
        let decode = { (json: String) in try JSONDecoder().decode(EmailDTO.self, from: Data(json.utf8)) }
        try ctx.mail.write { db in
            try db.execute(sql: "INSERT INTO email (id, thread_id, received_at) VALUES ('e1', 't1', 0), ('e2', 't1', 1)")
            try db.noteCalendarEvent(try decode(#"{"id": "e1", "calendarEvent": {"uid": "inv", "method": "request"}}"#))
            // A fact not read yet (null) never clears one already stored.
            try db.noteCalendarEvent(try decode(#"{"id": "e1"}"#))
        }
        let found = try ctx.mail.read { try $0.invitations(["e1", "e2"], me: ["me@example.test"], now: now) }
        #expect(found.keys.sorted() == ["e1"])
        let inv = try #require(found["e1"])
        #expect(inv.method == "REQUEST" && inv.item?.summary == "Year-end plan")
        #expect(inv.conflicts.map(\.summary) == ["Dentist"])
        #expect(inv.people == ["Priya", nil, "Dana"] && inv.from == "Priya")
        #expect(inv.myAnswer == "NEEDS-ACTION" && inv.writable && inv.answerable)
    }
    /// Yes on an invitation's alert answers the event the email names, as the card does.
    @Test func anInvitationAlertFindsItsEventByTheEmailAndAnswersIt() async throws {
        dav.put("inv.ics", CalendarTests.vevent("inv", "20261202T150000Z", "20261202T160000Z", summary: "Year-end plan", extra: """
            ORGANIZER;CN=Priya:mailto:priya@example.test\r
            ATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:me@example.test\r

            """))
        let ctx = try await context()
        #expect(ctx.alertInvitation(emailId: "e1") == nil)
        try ctx.mail.write { db in
            try db.execute(sql: "INSERT INTO email (id, thread_id, received_at) VALUES ('e1', 't1', 0)")
            try db.noteCalendarEvent(try JSONDecoder().decode(EmailDTO.self, from: Data(#"{"id": "e1", "calendarEvent": {"uid": "inv", "method": "request"}}"#.utf8)))
        }
        let inv = try #require(ctx.alertInvitation(emailId: "e1"))
        let item = try #require(inv.item)
        #expect(inv.answerable)
        try await ctx.respond(item, partstat: try #require(AlertAction.partstat(AlertAction.yes)))
        #expect(ctx.alertInvitation(emailId: "e1")?.myAnswer == "ACCEPTED")
    }

    @Test func addingGuestsToAnExistingEventSetsOrganizer() async throws {
        dav.put("solo.ics", CalendarTests.vevent("solo", "20261202T150000Z", "20261202T160000Z", summary: "Solo focus"))
        let ctx = try await context()
        try ctx.mail.write { db in
            try db.execute(sql: "INSERT INTO identity (id, name, email) VALUES ('id1', 'Alex', 'me@example.test')")
        }
        let item = try #require(try items(ctx).first)
        var f = try await ctx.eventFields(item)
        f.guests = [EventFields.Guest(email: "priya@example.test", name: "Priya")]
        try await ctx.updateEvent(item, to: f)
        try await ctx.flushCalendarChanges(now: now)
        let ics = try #require(server("solo.ics")).replacingOccurrences(of: "\r\n ", with: "")
        #expect(ics.contains("ORGANIZER;CN=Alex:mailto:me@example.test"))
        #expect(ics.contains("ATTENDEE;"))
        #expect(ics.contains("mailto:priya@example.test"))
    }

    @Test func deleteLandedPromotesQueuedUndoPutToCreate() throws {
        let workDir = dir.appending(path: "work-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let work = try WorkStore(path: workDir.appending(path: "work.sqlite").path)
        let href = "/dav/calendars/alex/default/ev1.ics"
        let cal = "/dav/calendars/alex/default/"
        let snap = EventSnapshot(href: href, calendar: cal, etag: "\"e1\"", ics: "BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n")
        try work.enqueue(CalendarChange(id: 0, href: href, calendar: cal, method: "DELETE", ics: nil,
                                        ifMatch: "\"e1\"", isNew: false, quiet: false, before: snap,
                                        after: EventSnapshot(href: href, calendar: cal), summary: "Lunch",
                                        attempts: 0, nextAt: nil), notMerging: nil)
        let del = try #require(try work.calendarChanges().first)
        // Undo arrives while DELETE is in-flight: queued as a follow-up PUT.
        try work.enqueue(CalendarChange(id: 0, href: href, calendar: cal, method: "PUT", ics: snap.ics,
                                        ifMatch: nil, isNew: true, quiet: false,
                                        before: EventSnapshot(href: href, calendar: cal), after: snap,
                                        summary: "Lunch", attempts: 0, nextAt: nil), notMerging: del.id)
        try work.calendarChangeLanded(del, etag: nil)
        let undoPut = try #require(try work.calendarChanges().first)
        #expect(undoPut.method == "PUT")
        #expect(undoPut.isNew == true)
        #expect(undoPut.ifMatch == nil)
    }

    @Test func untitledEventsDoNotMergeAndWritableCalendarsRankFirst() {
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        let end = start.addingTimeInterval(3600)
        let a = CalendarItem(eventHref: "/dav/a/1.ics", recurrenceId: "", calendarHref: "/dav/a/", calendarName: "A",
                             color: nil, uid: "u1", start: start, end: end, allDay: false, summary: "", location: nil,
                             status: nil, joinURL: nil, myPartstat: nil)
        let b = CalendarItem(eventHref: "/dav/b/2.ics", recurrenceId: "", calendarHref: "/dav/b/", calendarName: "B",
                             color: nil, uid: "u2", start: start, end: end, allDay: false, summary: "", location: nil,
                             status: nil, joinURL: nil, myPartstat: nil)
        #expect(!CalendarGrid.sameMeeting(a, b))
        #expect(CalendarGrid.merge([a, b], order: ["/dav/a/", "/dav/b/"]).count == 2)
    }
}


extension CalendarWriteTests {
    @Test(arguments: [true, false]) func moveReplayChecksNormalizedDestination(_ same: Bool) async throws {
        let ctx = try await context()
        let work = "/dav/calendars/me/work/"
        try ctx.mail.write { try $0.execute(sql: "INSERT INTO calendar (href, name, read_only, position) VALUES (?, 'Work', 0, 1)", arguments: [work]) }
        let href = try await ctx.createEvent(fields("Coffee", "20261203T150000"))
        try await ctx.flushCalendarChanges(now: now)
        try await ctx.moveEvent(href, to: work)
        let change = try #require(try pending(ctx).first)
        let data = try #require(change.ics)
        var doc = try #require(ICalDoc.parse(data))
        let index = try #require(doc.masterIndex)
        doc.root.children[index].set("SEQUENCE", "3")
        if !same { doc.root.children[index].setText("SUMMARY", "Unrelated") }
        doc.root.children[index].props.reverse()
        let stored = doc.serialized().replacingOccurrences(of: "\r\n", with: "\n")
        dav.state.withLock { $0.events[change.href] = ("\"normalized\"", stored) }
        try await ctx.flushCalendarChanges(now: now)
        #expect(writes.contains { $0.method == "DELETE" } == same)
        #expect(try pending(ctx).isEmpty)
        #expect(dav.state.withLock { $0.events[href] == nil } == same)
    }

    @Test(arguments: [403, 503, 412]) func moveRequiresConfirmedDestination(_ refusal: Int) async throws {
        let ctx = try await context()
        let work = "/dav/calendars/me/work/"
        try ctx.mail.write { try $0.execute(sql: "INSERT INTO calendar (href, name, read_only, position) VALUES (?, 'Work', 0, 1)", arguments: [work]) }
        let href = try await ctx.createEvent(fields("Coffee", "20261203T150000"))
        try await ctx.flushCalendarChanges(now: now)
        try await ctx.moveEvent(href, to: work)
        dav.state.withLock { $0.forced = [refusal] }
        try await ctx.flushCalendarChanges(now: now)
        let serverCount = dav.state.withLock { $0.events.count }
        #expect(!writes.map(\.method).contains("DELETE"))
        if refusal == 503 {
            let waiting = try pending(ctx)
            #expect(waiting.count == 2 && waiting.last?.waitsFor == waiting.first?.id)
            try await ctx.flushCalendarChanges(now: now.addingTimeInterval(60))
            #expect(writes.last?.method == "DELETE")
        } else {
            #expect(try pending(ctx).isEmpty)
            #expect(try items(ctx).first?.calendarHref == Self.cal)
        }
        #expect(serverCount == 1)
    }
}
