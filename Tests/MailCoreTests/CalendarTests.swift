import Foundation
import GRDB
import Synchronization
import SwiftUI
import Testing
@testable import MailCore
@testable import MailUI

/// A CalDAV server big enough for discovery, `sync-collection`, `calendar-multiget` and `CALDAV:expand`. Mail
/// requests go to the JMAP fake.
final class FakeCalDAV: HTTPTransport, Sendable {
    struct State {
        /// href -> (etag, ics), in one calendar.
        var events: [String: (etag: String, ics: String)] = [:]
        var token = 1
        /// Hrefs changed or removed at each token.
        var log: [(token: Int, href: String)] = []
        var rejectTokens = false
        var noCalDAV = false
        var homeOffOrigin = false
        /// `/.well-known/caldav` answers with this redirect status and Location instead of a multistatus.
        var wellKnownRedirect: (status: Int, location: String)?
        /// Authorization headers seen on PROPFINDs, by path.
        var auth: [String: String] = [:]
        var davOnOptionsOnly = false
        var multigets: [[String]] = []
        var expandedHrefs: [String] = []
        /// Expanding more than one event at once, or any of these, answers 403 max-instances.
        var tooManyInstances: Set<String>?
        /// Expanded to empty calendar data: no instance falls in the window.
        var noInstances: Set<String> = []
        /// A multiget answers these with a 500 propstat; an expand answers `failingExpand` so.
        var failing: Set<String> = []
        var failingExpand: Set<String> = []
        /// Left out of an expand answer altogether.
        var omitted: Set<String> = []
        /// A PROPFIND's DAV header lacks calendar-auto-schedule, which OPTIONS lists.
        var davWithoutScheduling = false
        /// Every request answers 401.
        var signedOut = false
        /// A multiget names each resource by its absolute URL, though the listing names it by its path.
        var absoluteHrefs = false
        /// A multiget answers the ETag and the data in two `200` propstats.
        var splitPropstats = false
        /// The home's listing answers the calendar with a 500 propstat.
        var calendarFails = false
        /// A full listing longer than this is truncated (507 on the collection) and continued with a paging token.
        var pageSize: Int?
        var listings = 0
        /// PUTs and DELETEs, in order.
        var writes: [(method: String, path: String, headers: [String: String], body: String)] = []
        /// Statuses the next writes answer with instead of doing anything.
        var forced: [Int] = []
        /// A PUT is stored with SEQUENCE raised and answered without an ETag, as a scheduling server may.
        var rewritesPuts = false
        var dropNextPutReply = false
    }
    let state = Mutex(State())
    let mail: FakeJMAPServer
    static let calendar = "/dav/calendars/me/default/"

    init(mail: FakeJMAPServer) { self.mail = mail }

    func put(_ name: String, _ ics: String) {
        state.withLock { s in
            s.token += 1
            let href = Self.calendar + name
            s.events[href] = ("\"e\(s.token)\"", ics)
            s.log.append((s.token, href))
        }
    }

    func delete(_ name: String) {
        state.withLock { s in
            s.token += 1
            s.events[Self.calendar + name] = nil
            s.log.append((s.token, Self.calendar + name))
        }
    }

    func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = r.url!
        let path = url.path()
        guard path.hasPrefix("/dav") || path.hasPrefix("/.well-known/caldav") else { return try await mail.send(r) }
        let body = String(decoding: r.httpBody ?? Data(), as: UTF8.self)
        func reply(_ status: Int, _ xml: String, headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
            (Data(xml.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!)
        }
        func ms(_ inner: String, token: String? = nil) -> String {
            "<?xml version=\"1.0\"?><d:multistatus xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\" xmlns:a=\"http://apple.com/ns/ical/\">\(inner)" +
                (token.map { "<d:sync-token>\($0)</d:sync-token>" } ?? "") + "</d:multistatus>"
        }
        func ok(_ href: String, _ props: String) -> String {
            "<d:response><d:href>\(href)</d:href><d:propstat><d:prop>\(props)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
        }
        return try state.withLock { s in
            if s.noCalDAV { return reply(404, "") }
            if s.signedOut { return reply(401, "") }
            if r.httpMethod == "PROPFIND" { s.auth[path] = r.value(forHTTPHeaderField: "Authorization") ?? "" }
            switch (r.httpMethod ?? "", path) {
            case ("PROPFIND", "/.well-known/caldav") where s.wellKnownRedirect != nil:
                return reply(s.wellKnownRedirect!.status, "", headers: ["Location": s.wellKnownRedirect!.location])
            case ("PROPFIND", "/dav/"), ("PROPFIND", "/.well-known/caldav"):
                return reply(207, ms(ok("/.well-known/caldav", "<d:current-user-principal><d:href>/dav/principals/me/</d:href></d:current-user-principal>")),
                             headers: s.davOnOptionsOnly ? [:] : ["DAV": s.davWithoutScheduling ? "1, 3, calendar-access" : "1, 3, calendar-access, calendar-auto-schedule"])
            case ("OPTIONS", _):
                return reply(200, "", headers: ["DAV": "1, 3, calendar-access, calendar-auto-schedule"])
            case ("PROPFIND", "/dav/principals/me/"):
                let home = s.homeOffOrigin ? "https://evil.example.test/dav/calendars/me/" : "/dav/calendars/me/"
                return reply(207, ms(ok("/dav/principals/me/", "<c:calendar-home-set><d:href>\(home)</d:href></c:calendar-home-set>")))
            case ("PROPFIND", "/dav/calendars/me/") where s.calendarFails:
                return reply(207, ms(ok("/dav/calendars/me/", "<d:resourcetype><d:collection/></d:resourcetype>") +
                    "<d:response><d:href>\(Self.calendar)</d:href><d:propstat><d:prop><d:resourcetype/><d:displayname/></d:prop>" +
                    "<d:status>HTTP/1.1 500 Internal Server Error</d:status></d:propstat></d:response>"))
            case ("PROPFIND", "/dav/calendars/me/"):
                return reply(207, ms(ok("/dav/calendars/me/", "<d:resourcetype><d:collection/></d:resourcetype>") +
                    ok(Self.calendar, "<d:resourcetype><d:collection/><c:calendar/></d:resourcetype><d:displayname>Personal</d:displayname>" +
                        "<a:calendar-color>#3478F6FF</a:calendar-color><d:sync-token>tok-\(s.token)</d:sync-token>" +
                        "<d:current-user-privilege-set><d:privilege><d:write/></d:privilege></d:current-user-privilege-set>")))
            case ("REPORT", Self.calendar) where body.contains("sync-collection"):
                let sent = body.components(separatedBy: "<d:sync-token>").last?.components(separatedBy: "</d:sync-token>").first ?? ""
                if !sent.isEmpty, s.rejectTokens {
                    return reply(403, "<d:error xmlns:d=\"DAV:\"><d:valid-sync-token/></d:error>")
                }
                s.listings += 1
                let offset = sent.hasPrefix("page-") ? Int(sent.dropFirst(5)) ?? 0 : 0
                let since = sent.hasPrefix("page-") ? 0 : Int(sent.replacingOccurrences(of: "tok-", with: "")) ?? 0
                var inner = ""
                var hrefs = (since == 0 ? Array(s.events.keys) : Array(Set(s.log.filter { $0.token > since }.map(\.href)))).sorted()
                if since == 0, let n = s.pageSize, hrefs.count > offset + n {
                    hrefs = Array(hrefs[offset..<offset + n])
                    for h in hrefs { if let e = s.events[h] { inner += ok(h, "<d:getetag>\(e.etag)</d:getetag>") } }
                    inner += "<d:response><d:href>\(Self.calendar)</d:href><d:status>HTTP/1.1 507 Insufficient Storage</d:status></d:response>"
                    return reply(207, ms(inner, token: "page-\(offset + n)"))
                }
                if since == 0 { hrefs = Array(hrefs.dropFirst(offset)) }
                for h in hrefs {
                    if let e = s.events[h] { inner += ok(h, "<d:getetag>\(e.etag)</d:getetag>") } else {
                        inner += "<d:response><d:href>\(h)</d:href><d:status>HTTP/1.1 404 Not Found</d:status></d:response>"
                    }
                }
                return reply(207, ms(inner, token: "tok-\(s.token)"))
            case ("REPORT", _) where body.contains("calendar-multiget"):
                let hrefs = body.components(separatedBy: "<d:href>").dropFirst().compactMap { $0.components(separatedBy: "</d:href>").first }
                let expand = body.contains("<c:expand")
                if expand, let big = s.tooManyInstances, hrefs.count > 1 || hrefs.contains(where: big.contains) {
                    return reply(403, "<d:error xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\"><c:max-instances/></d:error>")
                }
                if expand { s.expandedHrefs += hrefs } else { s.multigets.append(hrefs) }
                var inner = ""
                for h in hrefs {
                    guard let e = s.events[h] else {
                        inner += "<d:response><d:href>\(h)</d:href><d:status>HTTP/1.1 404 Not Found</d:status></d:response>"
                        continue
                    }
                    if expand && s.omitted.contains(h) { continue }
                    if (expand ? s.failingExpand : s.failing).contains(h) {
                        inner += "<d:response><d:href>\(h)</d:href><d:propstat><d:prop><c:calendar-data/></d:prop>" +
                            "<d:status>HTTP/1.1 500 Internal Server Error</d:status></d:propstat></d:response>"
                        continue
                    }
                    let data = expand ? (s.noInstances.contains(h) ? "" : Self.expand(e.ics)) : e.ics
                    let named = s.absoluteHrefs ? "\(url.scheme!)://\(url.host()!)\(h)" : h
                    if s.splitPropstats {
                        let stat = "<d:status>HTTP/1.1 200 OK</d:status>"
                        inner += "<d:response><d:href>\(named)</d:href><d:propstat><d:prop><d:getetag>\(e.etag)</d:getetag></d:prop>\(stat)</d:propstat>" +
                            "<d:propstat><d:prop><c:calendar-data>\(CalDAVClient.escape(data))</c:calendar-data></d:prop>\(stat)</d:propstat></d:response>"
                    } else {
                        inner += ok(named, "<d:getetag>\(e.etag)</d:getetag><c:calendar-data>\(CalDAVClient.escape(data))</c:calendar-data>")
                    }
                }
                return reply(207, ms(inner))
            case ("GET", _):
                guard let e = s.events[path] else { return reply(404, "") }
                return reply(200, e.ics, headers: ["ETag": e.etag, "Content-Type": "text/calendar"])
            case ("PUT", _), ("DELETE", _):
                let headers = r.allHTTPHeaderFields ?? [:]
                s.writes.append((r.httpMethod!, path, headers, body))
                if !s.forced.isEmpty { return reply(s.forced.removeFirst(), "") }
                let current = s.events[path]
                if let m = headers["If-Match"], current?.etag != m { return reply(412, "") }
                if headers["If-None-Match"] == "*", current != nil { return reply(412, "") }
                s.token += 1
                s.log.append((s.token, path))
                if r.httpMethod == "DELETE" {
                    guard current != nil else { return reply(404, "") }
                    s.events[path] = nil
                    return reply(204, "")
                }
                let etag = "\"e\(s.token)\""
                s.events[path] = (etag, s.rewritesPuts ? body.replacingOccurrences(of: "END:VEVENT", with: "X-SERVER:1\r\nEND:VEVENT") : body)
                if s.dropNextPutReply {
                    s.dropNextPutReply = false
                    throw URLError(.timedOut)
                }
                return reply(current == nil ? 201 : 204, "", headers: s.rewritesPuts ? [:] : ["ETag": etag])
            default:
                return reply(405, "")
            }
        }
    }

    /// What a server's expand gives for a daily series with COUNT: one UTC VEVENT per day with RECURRENCE-ID.
    static func expand(_ ics: String) -> String {
        guard let e = ICal.events(ics).first, let rule = ICal.lines(ics).first(where: { $0.name == "RRULE" })?.value,
              let count = rule.components(separatedBy: ";").first(where: { $0.hasPrefix("COUNT=") }).flatMap({ Int($0.dropFirst(6)) }) else { return ics }
        var out = "BEGIN:VCALENDAR\r\n"
        for i in 0..<count {
            let start = e.start.addingTimeInterval(Double(i) * 86_400), end = e.end.addingTimeInterval(Double(i) * 86_400)
            out += "BEGIN:VEVENT\r\nUID:\(e.uid)\r\nRECURRENCE-ID:\(CalDAVClient.utc(start))\r\nDTSTART:\(CalDAVClient.utc(start))\r\n" +
                "DTEND:\(CalDAVClient.utc(end))\r\nSUMMARY:\(e.summary)\r\nEND:VEVENT\r\n"
        }
        return out + "END:VCALENDAR\r\n"
    }
}

@Suite struct CalendarTests {
    let mail = FakeJMAPServer()
    let dav: FakeCalDAV
    let dir = URL.temporaryDirectory.appending(path: "courier-cal-\(UUID().uuidString)")
    let now = Date(timeIntervalSince1970: 1_796_000_000) // 2026-11-30T00:53Z

    init() { dav = FakeCalDAV(mail: mail) }

    func context() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: mail.sessionURL, token: "t", transport: dav))
    }

    static func vevent(_ uid: String, _ start: String, _ end: String, summary: String = "Meeting", extra: String = "") -> String {
        "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:\(uid)\r\nDTSTART:\(start)\r\nDTEND:\(end)\r\nSUMMARY:\(summary)\r\n\(extra)END:VEVENT\r\nEND:VCALENDAR\r\n"
    }

    func items(_ ctx: AccountContext, days: Double = 30) throws -> [CalendarItem] {
        try ctx.mail.read { try $0.occurrences(from: now.addingTimeInterval(-86_400 * days), to: now.addingTimeInterval(86_400 * days)) }
    }

    @Test @MainActor func quickAddUsesTheLatestCalendarSelectionUnlessTheLineNamesAnother() async throws {
        let ctx = try context()
        try ctx.mail.write { db in
            try db.execute(sql: """
                INSERT INTO calendar (href, name, read_only, position) VALUES
                    ('/work/', 'Work', 0, 0), ('/home/', 'Home', 0, 1), ('/feed/', 'Holidays', 1, 2)
                """)
        }
        let record = AccountRecord(id: "test", sessionURL: mail.sessionURL, username: "test", name: "Test")
        let model = AccountModel(record: record, context: ctx)
        model.reloadAgenda(now: now)
        for _ in 0..<400 where !model.hasCalendar { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.defaultCalendar == "/work/")

        var settings = model.calendarSettings
        settings.defaultCalendarHref = "/home/"
        model.saveCalendarSettings(settings)
        // Preview immediately, before the asynchronous settings save has a chance to run.
        #expect(model.defaultCalendar == "/home/")
        #expect(model.quickAddCalendar(named: nil)?.href == "/home/")
        let line = model.quickAddParser(now: now).parse("Planning Friday 9am /Wo")
        #expect(model.quickAddCalendar(named: line.calendar)?.href == "/work/")
        #expect(model.quickAddCalendar(named: "Holidays") == nil)
        #expect(model.quickAddCalendar(named: "Missing") == nil)
        #expect(model.defaultCalendar == "/home/")

        for unavailable in ["/feed/", "/removed/"] {
            model.calendarSettings.defaultCalendarHref = unavailable
            #expect(model.defaultCalendar == nil)
            #expect(model.quickAddCalendar(named: nil) == nil)
            #expect(model.quickAddCalendar(named: line.calendar)?.href == "/work/")
        }
    }

    // MARK: iCalendar

    @Test func parsesFoldedLinesZonesAllDayDurationsAndGuests() throws {
        let ics = """
            BEGIN:VCALENDAR\r
            BEGIN:VTIMEZONE\r
            TZID:America/New_York\r
            BEGIN:STANDARD\r
            DTSTART:19701101T020000\r
            END:STANDARD\r
            END:VTIMEZONE\r
            BEGIN:VEVENT\r
            UID:a@example.test\r
            DTSTART;TZID=America/New_York:20261201T090000\r
            DURATION:PT1H30M\r
            SUMMARY:Design review\\, part 2\r
            DESCRIPTION:Agenda:\\nJoin https://zoom.us/j/123 to talk about th\r
             e plan\r
            ORGANIZER;CN="Dana: lead":mailto:dana@example.test\r
            ATTENDEE;CN=Me;PARTSTAT=TENTATIVE:mailto:Me@Example.test\r
            BEGIN:VALARM\r
            TRIGGER:-PT10M\r
            SUMMARY:not the event\r
            END:VALARM\r
            END:VEVENT\r
            BEGIN:VEVENT\r
            UID:b@example.test\r
            DTSTART;VALUE=DATE:20261224\r
            DTEND;VALUE=DATE:20261226\r
            SUMMARY:Holiday\r
            END:VEVENT\r
            END:VCALENDAR\r
            """
        let events = ICal.events(ics)
        #expect(events.count == 2)
        let a = events[0]
        #expect(a.summary == "Design review, part 2")
        #expect(a.start == Date(timeIntervalSince1970: 1_796_133_600)) // 2026-12-01T14:00Z
        #expect(a.end.timeIntervalSince(a.start) == 5_400)
        #expect(a.description?.contains("the plan") == true)
        #expect(a.joinURL?.absoluteString == "https://zoom.us/j/123")
        #expect(a.organizer == "dana@example.test")
        #expect(a.attendees.first?.partstat == "TENTATIVE")
        let b = events[1]
        #expect(b.allDay)
        #expect(b.end.timeIntervalSince(b.start) == 2 * 86_400)
        #expect(Calendar.current.component(.day, from: b.start) == 24)
    }

    @Test func aMalformedEventIsSkippedNotFatal() {
        #expect(ICal.events("BEGIN:VEVENT\r\nSUMMARY:no uid\r\nEND:VEVENT\r\n").isEmpty)
        #expect(ICal.events("garbage").isEmpty)
        #expect(ICal.duration("P1W2DT3H") == TimeInterval(788_400))
    }

    // MARK: Sync

    @Test func firstSyncStoresEventsAndTheServersExpansion() async throws {
        dav.put("one.ics", Self.vevent("one", "20261202T150000Z", "20261202T160000Z", summary: "One-off",
                                        extra: "ATTENDEE;PARTSTAT=DECLINED:mailto:me@example.test\r\n"))
        dav.put("daily.ics", Self.vevent("daily", "20261201T170000Z", "20261201T173000Z", summary: "Standup", extra: "RRULE:FREQ=DAILY;COUNT=3\r\n"))
        let ctx = try context()
        try await ctx.syncCalendars(now: now)
        let list = try items(ctx)
        #expect(list.map(\.summary) == ["Standup", "One-off", "Standup", "Standup"])
        #expect(list.first { $0.summary == "One-off" }?.declined == true)
        #expect(list.first?.color == "#3478F6FF")
        #expect(dav.state.withLock { $0.expandedHrefs } == [FakeCalDAV.calendar + "daily.ics"])
        #expect(await ctx.calendarClient().schedules)
    }

    @Test func oneEventWithTooManyInstancesDoesNotStopTheCalendar() async throws {
        dav.put("daily.ics", Self.vevent("daily", "20261201T170000Z", "20261201T173000Z", summary: "Standup", extra: "RRULE:FREQ=DAILY;COUNT=3\r\n"))
        dav.put("minutely.ics", Self.vevent("minutely", "20261201T170000Z", "20261201T170100Z", summary: "Spam", extra: "RRULE:FREQ=MINUTELY\r\n"))
        dav.state.withLock { $0.tooManyInstances = [FakeCalDAV.calendar + "minutely.ics"] }
        let ctx = try context()
        try await ctx.syncCalendars(now: now)
        let list = try items(ctx)
        #expect(list.filter { $0.summary == "Standup" }.count == 3)
        // The refused event keeps its own VEVENT.
        #expect(list.filter { $0.summary == "Spam" }.count == 1)
    }

    /// Review round 5: a recurring event with no instance in the window stored its master as an occurrence.
    @Test func aSeriesWithNoInstanceInTheWindowShowsNothing() async throws {
        dav.put("old.ics", Self.vevent("old", "20201201T170000Z", "20201201T173000Z", summary: "Ended", extra: "RRULE:FREQ=DAILY;COUNT=2\r\n"))
        dav.state.withLock { $0.noInstances = [FakeCalDAV.calendar + "old.ics"] }
        let ctx = try context()
        try await ctx.syncCalendars(now: now)
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM occurrence") } == 0)
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM event") } == 1)
    }

    /// Review round 6: a resource the server failed to send or expand was stored with no occurrence, and the sync
    /// token moved past it.
    @Test func aFailedResourceIsAskedForAgainNotStoredEmpty() async throws {
        dav.put("one.ics", Self.vevent("one", "20261202T150000Z", "20261202T160000Z", summary: "One-off"))
        dav.put("daily.ics", Self.vevent("daily", "20261201T170000Z", "20261201T173000Z", summary: "Standup", extra: "RRULE:FREQ=DAILY;COUNT=3\r\n"))
        dav.put("pair.ics", Self.vevent("pair", "20261201T180000Z", "20261201T183000Z", summary: "Sync", extra: "RRULE:FREQ=DAILY;COUNT=2\r\n"))
        dav.state.withLock {
            $0.failing = [FakeCalDAV.calendar + "one.ics"]
            $0.failingExpand = [FakeCalDAV.calendar + "daily.ics"]
            $0.omitted = [FakeCalDAV.calendar + "pair.ics"]
        }
        let ctx = try context()
        func token() throws -> String? { try ctx.mail.read { try String.fetchOne($0, sql: "SELECT sync_token FROM calendar") } }
        try await ctx.syncCalendars(now: now)
        #expect(try items(ctx).isEmpty)
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM event") } == 0)
        #expect(try token() == nil)
        dav.state.withLock { $0.failing = []; $0.failingExpand = []; $0.omitted = [] }
        try await ctx.syncCalendars(now: now)
        var list = try items(ctx)
        #expect(list.filter { $0.summary == "Standup" }.count == 3)
        #expect(list.filter { $0.summary == "Sync" }.count == 2)
        #expect(list.filter { $0.summary == "One-off" }.count == 1)
        let synced = try token()
        #expect(synced != nil)
        // A change that fails to arrive keeps the stored version and the old token until it does.
        dav.put("one.ics", Self.vevent("one", "20261202T150000Z", "20261202T160000Z", summary: "Moved"))
        dav.state.withLock { $0.failing = [FakeCalDAV.calendar + "one.ics"] }
        try await ctx.syncCalendars(now: now)
        #expect(try items(ctx).contains { $0.summary == "One-off" })
        #expect(try token() == synced)
        dav.state.withLock { $0.failing = [] }
        try await ctx.syncCalendars(now: now)
        list = try items(ctx)
        #expect(list.contains { $0.summary == "Moved" } && !list.contains { $0.summary == "One-off" })
        #expect(try token() != synced)
    }

    /// Review round 5: a 401 from CalDAV was swallowed, leaving the account looking signed in.
    @Test func aRefusedSignInOnCalDAVSignsTheAccountOut() async throws {
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(await ctx.status == .idle)
        dav.state.withLock { $0.signedOut = true }
        await ctx.calendarChanged()
        await #expect(throws: JMAPError.unauthorized) { try await ctx.syncCalendarsIfDue(now: now) }
        // Through the sync loop, as it runs: mail still answers, and the account is signed out.
        await ctx.calendarChanged()
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(await ctx.status == .signedOut)
    }

    /// Review round 5: the agenda's window scanned every past occurrence, and listing a calendar's events
    /// scanned the table.
    @Test func calendarQueriesUseIndexes() throws {
        let ctx = try context()
        let plan = { (sql: String) in
            try ctx.mail.read { db in try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql).map { $0["detail"] as String } }
        }
        let window = try plan("SELECT * FROM occurrence o WHERE \(Database.occurrenceWindowSQL)".replacingOccurrences(of: "?", with: "1"))
        #expect(window.contains { $0.contains("occurrence_end") })
        let listing = try plan("SELECT href, etag FROM event WHERE calendar_href = 'x'")
        #expect(listing.contains { $0.contains("event_calendar") })
    }

    /// Review round 5: an all-day event on a DST day ran into the next day, and DURATION days were 24 hours.
    @Test func daysAreCalendarDaysAcrossDST() {
        let timed = ICal.events("BEGIN:VEVENT\r\nUID:d\r\nDTSTART;TZID=America/Denver:20260307T120000\r\nDURATION:P1DT1H\r\nEND:VEVENT\r\n")
        // 2026-03-08 is spring forward in Denver: noon to 1 pm next day is 24 hours, not 25.
        let minutes = timed.first.map { Int(($0.end.timeIntervalSince($0.start) / 60).rounded()) }
        #expect(minutes == 1440)
        let allDay = ICal.events("BEGIN:VEVENT\r\nUID:a\r\nDTSTART;VALUE=DATE:20260308\r\nEND:VEVENT\r\n")
        let start = allDay.first!.start
        #expect(allDay.first?.end == Calendar.current.date(byAdding: .day, value: 1, to: start))
        #expect(ICal.durationParts("P1W2DT3H")! == (9, 10_800))
        #expect(ICal.durationParts("-PT15M")! == (0, -900))
    }

    /// Review round 5: a TZID the system doesn't know fell back to local time.
    @Test func aCustomTimeZoneIsReadFromItsVTIMEZONE() {
        let zone = """
            BEGIN:VCALENDAR\r
            BEGIN:VTIMEZONE\r
            TZID:Custom Mountain\r
            BEGIN:STANDARD\r
            DTSTART:19701101T020000\r
            RRULE:FREQ=YEARLY;BYMONTH=11;BYDAY=1SU\r
            TZOFFSETFROM:-0600\r
            TZOFFSETTO:-0700\r
            END:STANDARD\r
            BEGIN:DAYLIGHT\r
            DTSTART:19700308T020000\r
            RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=2SU\r
            TZOFFSETFROM:-0700\r
            TZOFFSETTO:-0600\r
            END:DAYLIGHT\r
            END:VTIMEZONE\r
            BEGIN:VEVENT\r
            UID:s\r
            DTSTART;TZID=Custom Mountain:20260715T100000\r
            DTEND;TZID=Custom Mountain:20260715T110000\r
            END:VEVENT\r
            BEGIN:VEVENT\r
            UID:w\r
            DTSTART;TZID=Custom Mountain:20260115T100000\r
            END:VEVENT\r
            END:VCALENDAR\r
            """
        let events = ICal.events(zone)
        #expect(events.map { CalDAVClient.utc($0.start) } == ["20260715T160000Z", "20260115T170000Z"])
        // A VTIMEZONE that names its Olson zone, or a TZID that ends in one.
        let named = "BEGIN:VTIMEZONE\r\nTZID:Mine\r\nX-LIC-LOCATION:Europe/Paris\r\nEND:VTIMEZONE\r\n" +
            "BEGIN:VEVENT\r\nUID:p\r\nDTSTART;TZID=Mine:20260715T100000\r\nEND:VEVENT\r\n" +
            "BEGIN:VEVENT\r\nUID:m\r\nDTSTART;TZID=/mozilla.org/20050126_1/America/Denver:20260715T100000\r\nEND:VEVENT\r\n"
        #expect(ICal.events(named).map { CalDAVClient.utc($0.start) } == ["20260715T080000Z", "20260715T160000Z"])
    }

    /// Review round 10: a time before a VTIMEZONE's first observance took that observance's TZOFFSETTO, though the
    /// zone was then on its TZOFFSETFROM.
    @Test func aTimeBeforeTheFirstObservanceUsesItsOffsetFrom() {
        let ics = "BEGIN:VCALENDAR\r\nBEGIN:VTIMEZONE\r\nTZID:Late\r\nBEGIN:STANDARD\r\nDTSTART:20001105T020000\r\n" +
            "TZOFFSETFROM:-0600\r\nTZOFFSETTO:-0700\r\nEND:STANDARD\r\nEND:VTIMEZONE\r\n" +
            "BEGIN:VEVENT\r\nUID:old\r\nDTSTART;TZID=Late:19900715T100000\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        #expect(ICal.events(ics).map { CalDAVClient.utc($0.start) } == ["19900715T160000Z"])
    }

    /// Review round 6: a huge DURATION or zone rule trapped on overflow; values out of range now make the event or
    /// rule malformed instead.
    @Test func hostileDurationsAndZoneRulesAreRefusedNotFatal() {
        #expect(ICal.durationParts("P9223372036854775807W") == nil)
        #expect(ICal.durationParts("P99999999W") == nil)
        #expect(ICal.durationParts("P1M") == nil)
        #expect(ICal.durationParts("P") == nil)
        #expect(ICal.durationParts("PT") == nil)
        #expect(ICal.durationParts("P1DT2H")! == (1, 7_200))
        #expect(ICal.events("BEGIN:VEVENT\r\nUID:d\r\nDTSTART:20261201T100000Z\r\nDURATION:P9223372036854775807W\r\nEND:VEVENT\r\n").isEmpty)
        let hostile = "BEGIN:VTIMEZONE\r\nTZID:Hostile\r\nBEGIN:STANDARD\r\nDTSTART:19701101T020000\r\n" +
            "RRULE:FREQ=YEARLY;BYMONTH=9223372036854775807;BYDAY=-1SU\r\nTZOFFSETFROM:-0600\r\nTZOFFSETTO:-0700\r\nEND:STANDARD\r\n" +
            "END:VTIMEZONE\r\nBEGIN:VEVENT\r\nUID:h\r\nDTSTART;TZID=Hostile:20260715T100000\r\nEND:VEVENT\r\n"
        // The rule is dropped; the observance still counts from its DTSTART.
        #expect(ICal.events(hostile).map { CalDAVClient.utc($0.start) } == ["20260715T170000Z"])
        #expect(ICal.yearlyRule("FREQ=YEARLY;BYMONTH=13;BYDAY=1SU", offsetFrom: 0) == nil)
        #expect(ICal.yearlyRule("FREQ=YEARLY;BYMONTH=3;BYDAY=9SU", offsetFrom: 0) == nil)
        #expect(ICal.yearlyRule("FREQ=YEARLY;BYMONTH=3;BYDAY=2SU;COUNT=0", offsetFrom: 0) == nil)
        // A rule it can't follow whole is dropped rather than followed in part.
        #expect(ICal.yearlyRule("FREQ=YEARLY;BYMONTH=3;BYDAY=2SU;UNTIL=2007XX", offsetFrom: 0) == nil)
        #expect(ICal.yearlyRule("FREQ=YEARLY;INTERVAL=2;BYMONTH=3;BYDAY=2SU", offsetFrom: 0) == nil)
        #expect(ICal.yearlyRule("FREQ=YEARLY;BYMONTH=3;BYDAY=2SU;BYMONTHDAY=8", offsetFrom: 0) == nil)
        #expect(ICal.yearlyRule("FREQ=YEARLY;INTERVAL=1;BYMONTH=3;BYDAY=2SU;WKST=MO", offsetFrom: 0) != nil)
        let noon = ICal.wall("20260101T120000")!
        #expect(CustomZone.nth(-1, 1, month: 12, year: 2026, timeOf: noon).map(CalDAVClient.utc) == "20261227T120000Z")
        #expect(CustomZone.nth(5, 1, month: 2, year: 2026, timeOf: noon) == nil)
        #expect(ICal.offset("-0700") == -25_200)
        #expect(ICal.offset("+053045") == 19_845)
        #expect(ICal.offset("+2500") == nil)
        #expect(ICal.offset("+0575") == nil)
        #expect(ICal.offset("+-500") == nil)
    }

    /// Review round 6: a day in a custom zone was counted on the device's clock, and its UNTIL, COUNT and RDATEs
    /// were ignored.
    @Test func aCustomZoneKeepsItsOwnDaysAndEras() {
        func utc(_ zone: String, _ events: String) -> [String] {
            ICal.events("BEGIN:VCALENDAR\r\nBEGIN:VTIMEZONE\r\n\(zone)END:VTIMEZONE\r\n\(events)END:VCALENDAR\r\n").map {
                CalDAVClient.utc($0.start) + "-" + CalDAVClient.utc($0.end)
            }
        }
        func event(_ tzid: String, _ start: String, _ extra: String = "") -> String {
            "BEGIN:VEVENT\r\nUID:\(start)\r\nDTSTART;TZID=\(tzid):\(start)\r\n\(extra)END:VEVENT\r\n"
        }
        func observance(_ kind: String, _ start: String, _ from: String, _ to: String, _ extra: String) -> String {
            "BEGIN:\(kind)\r\nDTSTART:\(start)\r\n\(extra)TZOFFSETFROM:\(from)\r\nTZOFFSETTO:\(to)\r\nEND:\(kind)\r\n"
        }
        // 2026-03-29 is the EU spring change: noon to noon next day is 23 hours, whatever the device's zone.
        let cet = "TZID:Custom Central European\r\n" +
            observance("STANDARD", "19701025T030000", "+0200", "+0100", "RRULE:FREQ=YEARLY;BYMONTH=10;BYDAY=-1SU\r\n") +
            observance("DAYLIGHT", "19700329T020000", "+0100", "+0200", "RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=-1SU\r\n")
        #expect(utc(cet, event("Custom Central European", "20260328T120000", "DURATION:P1D\r\n")) == ["20260328T110000Z-20260329T100000Z"])
        // US rules before and after 2007: the old era ends at its UNTIL.
        let eras = "TZID:Old Mountain\r\n" +
            observance("DAYLIGHT", "19870405T020000", "-0700", "-0600", "RRULE:FREQ=YEARLY;UNTIL=20060402T090000Z;BYMONTH=4;BYDAY=1SU\r\n") +
            observance("STANDARD", "19671029T020000", "-0600", "-0700", "RRULE:FREQ=YEARLY;UNTIL=20061029T080000Z;BYMONTH=10;BYDAY=-1SU\r\n") +
            observance("DAYLIGHT", "20070311T020000", "-0700", "-0600", "RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=2SU\r\n") +
            observance("STANDARD", "20071104T020000", "-0600", "-0700", "RRULE:FREQ=YEARLY;BYMONTH=11;BYDAY=1SU\r\n")
        let old = utc(eras, event("Old Mountain", "20261028T100000") + event("Old Mountain", "20051028T100000") + event("Old Mountain", "20050401T100000"))
        #expect(old.map { String($0.prefix(16)) } == ["20261028T160000Z", "20051028T160000Z", "20050401T170000Z"])
        // Daylight time for two years only.
        let counted = "TZID:Counted\r\n" +
            observance("STANDARD", "20231105T020000", "-0600", "-0700", "RRULE:FREQ=YEARLY;BYMONTH=11;BYDAY=1SU\r\n") +
            observance("DAYLIGHT", "20240310T020000", "-0700", "-0600", "RRULE:FREQ=YEARLY;COUNT=2;BYMONTH=3;BYDAY=2SU\r\n")
        #expect(utc(counted, event("Counted", "20250715T100000") + event("Counted", "20260715T100000")).map { String($0.prefix(16)) }
                == ["20250715T160000Z", "20260715T170000Z"])
        // Onsets listed one by one.
        let listed = "TZID:Listed\r\n" +
            observance("STANDARD", "20201101T020000", "-0600", "-0700", "RDATE:20211107T020000,20221106T020000\r\n") +
            observance("DAYLIGHT", "20210314T020000", "-0700", "-0600", "RDATE:20220313T020000\r\n")
        #expect(utc(listed, event("Listed", "20220715T100000") + event("Listed", "20221201T100000")).map { String($0.prefix(16)) }
                == ["20220715T160000Z", "20221201T170000Z"])
    }

    /// Review round 5: a deeply nested or DTD-bearing answer is refused, not recursed into.
    @Test func deepOrDTDXMLIsRefused() {
        let deep = String(repeating: "<a>", count: 200) + String(repeating: "</a>", count: 200)
        #expect(XMLNode.parse(Data(deep.utf8)) == nil)
        let dtd = "<?xml version=\"1.0\"?><!DOCTYPE d [<!ENTITY x \"y\">]><d>&x;</d>"
        #expect(XMLNode.parse(Data(dtd.utf8)) == nil)
        #expect(XMLNode.parse(Data("<d><e>ok</e></d>".utf8))?.first("{}e")?.text == "ok")
    }

    @Test func timeZoneRulesDoNotMakeAnEventRecurring() {
        let zoned = "BEGIN:VCALENDAR\r\nBEGIN:VTIMEZONE\r\nTZID:America/New_York\r\nBEGIN:DAYLIGHT\r\nRRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=2SU\r\n" +
            "END:DAYLIGHT\r\nEND:VTIMEZONE\r\nBEGIN:VEVENT\r\nUID:x\r\nDTSTART;TZID=America/New_York:20261202T100000\r\n" +
            "BEGIN:VALARM\r\nRDATE:20261202T090000Z\r\nEND:VALARM\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        #expect(!Database.isRecurring(zoned))
        #expect(Database.isRecurring(Self.vevent("d", "20261201T170000Z", "20261201T173000Z", extra: "RRULE:FREQ=DAILY\r\n")))
        // A stray END does not hide a later VEVENT's rule.
        #expect(Database.isRecurring("END:VALARM\r\n" + Self.vevent("d", "20261201T170000Z", "20261201T173000Z", extra: "RRULE:FREQ=DAILY\r\n")))
    }

    @Test func deltaSyncFetchesOnlyWhatChangedAndDropsWhatWentAway() async throws {
        dav.put("a.ics", Self.vevent("a", "20261202T150000Z", "20261202T160000Z", summary: "A"))
        dav.put("b.ics", Self.vevent("b", "20261203T150000Z", "20261203T160000Z", summary: "B"))
        let ctx = try context()
        try await ctx.syncCalendars(now: now)
        dav.put("a.ics", Self.vevent("a", "20261202T150000Z", "20261202T160000Z", summary: "A moved"))
        dav.delete("b.ics")
        try await ctx.syncCalendars(now: now)
        #expect(try items(ctx).map(\.summary) == ["A moved"])
        #expect(dav.state.withLock { $0.multigets.last } == [FakeCalDAV.calendar + "a.ics"])
        // Nothing changed: no multiget at all.
        let before = dav.state.withLock { $0.multigets.count }
        try await ctx.syncCalendars(now: now)
        #expect(dav.state.withLock { $0.multigets.count } == before)
    }

    /// Review round 8: a multiget's absolute href was stored as is, so a deletion the listing named by path missed it.
    @Test func hrefsAreStoredInOneSpellingAndPropstatsAreMerged() async throws {
        dav.put("a.ics", Self.vevent("a", "20261202T150000Z", "20261202T160000Z", summary: "A"))
        dav.put("b%20c.ics", Self.vevent("bc", "20261203T150000Z", "20261203T160000Z", summary: "B"))
        dav.state.withLock { $0.absoluteHrefs = true; $0.splitPropstats = true }
        let ctx = try context()
        try await ctx.syncCalendars(now: now)
        #expect(try items(ctx).map(\.summary) == ["A", "B"])
        #expect(try ctx.mail.read { try String.fetchAll($0, sql: "SELECT href FROM event ORDER BY href") }
            == [FakeCalDAV.calendar + "a.ics", FakeCalDAV.calendar + "b%20c.ics"])
        dav.delete("a.ics")
        try await ctx.syncCalendars(now: now)
        #expect(try items(ctx).map(\.summary) == ["B"])
    }

    /// Review round 9: canonicalizing decoded `%2F` into a path separator, so the multiget asked for the wrong path.
    @Test func anEncodedSlashInANameStaysEncoded() async throws {
        #expect(CalDAVClient.canonical("/dav/cal/2026%2F12%2Fmeeting.ics") == "/dav/cal/2026%2F12%2Fmeeting.ics")
        #expect(CalDAVClient.canonical("https://x.test/dav/cal/a%2fb%20c.ics") == "/dav/cal/a%2Fb%20c.ics")
        dav.put("2026%2F12.ics", Self.vevent("slash", "20261202T150000Z", "20261202T160000Z", summary: "Slash"))
        let ctx = try context()
        try await ctx.syncCalendars(now: now)
        #expect(try items(ctx).map(\.summary) == ["Slash"])
        #expect(try ctx.mail.read { try String.fetchAll($0, sql: "SELECT href FROM event") } == [FakeCalDAV.calendar + "2026%2F12.ics"])
    }

    /// Review round 9: a listing that answered a calendar with an error dropped it and its events.
    @Test func aCalendarTheListingFailsToDescribeIsKept() async throws {
        dav.put("a.ics", Self.vevent("a", "20261202T150000Z", "20261202T160000Z", summary: "A"))
        let ctx = try context()
        try await ctx.syncCalendars(now: now)
        dav.state.withLock { $0.calendarFails = true }
        try await ctx.syncCalendars(now: now)
        #expect(try ctx.mail.read { try $0.calendars() }.map(\.href) == [FakeCalDAV.calendar])
        #expect(try items(ctx).map(\.summary) == ["A"])
    }

    @Test func anEventStoredUnderAnotherSpellingIsFetchedAgainUnderItsOwn() async throws {
        dav.put("a.ics", Self.vevent("a", "20261202T150000Z", "20261202T160000Z", summary: "A"))
        let ctx = try context()
        try await ctx.syncCalendars(now: now)
        // As an older version stored a multiget's absolute href.
        try ctx.mail.write { db in
            try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
            try db.execute(sql: "UPDATE occurrence SET event_href = 'https://x.test' || event_href")
            try db.execute(sql: "UPDATE event SET href = 'https://x.test' || href")
            try db.setMeta("calendar_hrefs", nil)
        }
        try await ctx.syncCalendars(now: now)
        #expect(try ctx.mail.read { try String.fetchAll($0, sql: "SELECT href FROM event") } == [FakeCalDAV.calendar + "a.ics"])
        #expect(try items(ctx).map(\.summary) == ["A"])
        dav.delete("a.ics")
        try await ctx.syncCalendars(now: now)
        #expect(try items(ctx).isEmpty)
    }

    /// Review round 8: all-day dates were stored at midnight where the device was when they synced, and stayed so.
    @Test func allDayAndFloatingEventsMoveWithTheDevicesTimeZone() async throws {
        dav.put("day.ics", "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:day\r\nDTSTART;VALUE=DATE:20261202\r\nSUMMARY:Holiday\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n")
        dav.put("float.ics", Self.vevent("float", "20261203T090000", "20261203T100000", summary: "Floating"))
        dav.put("daily.ics", Self.vevent("daily", "20261201T170000Z", "20261201T173000Z", summary: "Standup", extra: "RRULE:FREQ=DAILY;COUNT=2\r\n"))
        let newYork = TimeZone(identifier: "America/New_York")!, denver = TimeZone(identifier: "America/Denver")!
        let ctx = try context()
        func start(_ summary: String) throws -> Date? { try items(ctx).first { $0.summary == summary }?.start }
        try await ctx.syncCalendars(now: now, zone: newYork)
        #expect(try start("Holiday") == ICal.gregorian(newYork).date(from: DateComponents(year: 2026, month: 12, day: 2)))
        #expect(try start("Floating") == ICal.gregorian(newYork).date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 9)))
        // Nothing changed at the server, but the device moved.
        try await ctx.syncCalendars(now: now, zone: denver)
        #expect(try start("Holiday") == ICal.gregorian(denver).date(from: DateComponents(year: 2026, month: 12, day: 2)))
        #expect(try start("Floating") == ICal.gregorian(denver).date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 9)))
        #expect(dav.state.withLock { $0.expandedHrefs.count } == 2)
        // Still in Denver: nothing is fetched again.
        try await ctx.syncCalendars(now: now, zone: denver)
        #expect(dav.state.withLock { $0.expandedHrefs.count } == 2)
    }

    @Test func aRefusedTokenListsTheCalendarAgain() async throws {
        dav.put("a.ics", Self.vevent("a", "20261202T150000Z", "20261202T160000Z", summary: "A"))
        dav.put("b.ics", Self.vevent("b", "20261203T150000Z", "20261203T160000Z", summary: "B"))
        let ctx = try context()
        try await ctx.syncCalendars(now: now)
        dav.state.withLock { s in s.rejectTokens = true; s.events[FakeCalDAV.calendar + "b.ics"] = nil; s.token += 1 }
        try await ctx.syncCalendars(now: now)
        #expect(try items(ctx).map(\.summary) == ["A"])
        // A's ETag did not change, so it was not fetched again.
        #expect(dav.state.withLock { $0.multigets.count } == 1)
    }

    /// Review round 10: a listing the server truncated (507 on the collection) was taken as complete, so a first sync
    /// missed events and a full listing removed the ones past the cut.
    @Test func aTruncatedListingIsFollowedToTheEnd() async throws {
        for (i, day) in ["02", "03", "04", "05", "06"].enumerated() {
            dav.put("e\(i).ics", Self.vevent("e\(i)", "202612\(day)T150000Z", "202612\(day)T160000Z", summary: "E\(i)"))
        }
        dav.state.withLock { $0.pageSize = 2 }
        let ctx = try context()
        try await ctx.syncCalendars(now: now)
        #expect(try items(ctx).map(\.summary) == ["E0", "E1", "E2", "E3", "E4"])
        #expect(dav.state.withLock { $0.listings } == 3)
        // The token stored is the final one: nothing changed, so the next run lists nothing again.
        let stored = try ctx.mail.read { try String.fetchOne($0, sql: "SELECT sync_token FROM calendar") }
        #expect(stored?.hasPrefix("tok-") == true)
    }

    @Test func aNewMonthExpandsRecurringEventsAgain() async throws {
        dav.put("daily.ics", Self.vevent("daily", "20261201T170000Z", "20261201T173000Z", summary: "Standup", extra: "RRULE:FREQ=DAILY;COUNT=2\r\n"))
        let ctx = try context()
        try await ctx.syncCalendars(now: now)
        try await ctx.syncCalendars(now: now.addingTimeInterval(40 * 86_400))
        #expect(dav.state.withLock { $0.expandedHrefs.count } == 2)
    }

    @Test func noCalDAVLeavesMailAlone() async throws {
        dav.state.withLock { $0.noCalDAV = true }
        mail.deliver(subject: "still here", at: now)
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(await ctx.calendarUnsupported)
        #expect(try ctx.mail.read { try $0.threads(in: "mb-inbox") }.count == 1)
        #expect(await ctx.status == .idle)
    }

    @Test func aWellKnownRedirectOnTheSameOriginIsFollowedWithTheToken() async throws {
        for status in [301, 308] {
            dav.state.withLock { $0.wellKnownRedirect = (status, "/dav/"); $0.auth = [:] }
            let client = CalDAVClient(sessionURL: mail.sessionURL, credentials: Credentials(Credential(accessToken: "t"), transport: dav), transport: dav)
            _ = try await client.discover()
            #expect(dav.state.withLock { $0.auth["/dav/"] } == "Bearer t")
        }
    }

    @Test func schedulingIsReadFromOptionsWhenPropfindLacksTheDAVHeader() async throws {
        dav.state.withLock { $0.davOnOptionsOnly = true }
        let client = CalDAVClient(sessionURL: mail.sessionURL, credentials: Credentials(Credential(accessToken: "t"), transport: dav), transport: dav)
        _ = try await client.discover()
        #expect(await client.schedules)
    }

    /// Review round 6: a PROPFIND DAV header without calendar-auto-schedule skipped the OPTIONS that lists it.
    @Test func schedulingIsReadFromOptionsWhenPropfindsDAVHeaderOmitsIt() async throws {
        dav.state.withLock { $0.davWithoutScheduling = true }
        let client = CalDAVClient(sessionURL: mail.sessionURL, credentials: Credentials(Credential(accessToken: "t"), transport: dav), transport: dav)
        _ = try await client.discover()
        #expect(await client.schedules)
    }

    @Test func aWellKnownRedirectOffTheOriginIsRefused() async throws {
        dav.state.withLock { $0.wellKnownRedirect = (301, "https://evil.example.test/dav/") }
        let client = CalDAVClient(sessionURL: mail.sessionURL, credentials: Credentials(Credential(accessToken: "t"), transport: dav), transport: dav)
        await #expect(throws: JMAPError.self) { try await client.discover() }
    }

    @Test func urlSessionRedirectsKeepTheTokenAndMethodOnTheSameOriginOnly() async throws {
        var original = URLRequest(url: URL(string: "https://jmap.example.test/.well-known/caldav")!)
        original.httpMethod = "PROPFIND"
        original.httpBody = Data("<propfind/>".utf8)
        original.setValue("Bearer t", forHTTPHeaderField: "Authorization")
        original.setValue("0", forHTTPHeaderField: "Depth")
        let task = URLSession(configuration: .ephemeral).dataTask(with: original)
        let moved = HTTPURLResponse(url: original.url!, statusCode: 301, httpVersion: nil, headerFields: nil)!
        let next = await SameOriginRedirects().urlSession(.shared, task: task, willPerformHTTPRedirection: moved,
                                                          newRequest: URLRequest(url: URL(string: "https://jmap.example.test/dav/")!))
        #expect(next?.value(forHTTPHeaderField: "Authorization") == "Bearer t")
        #expect(next?.httpMethod == "PROPFIND")
        #expect(next?.httpBody == original.httpBody)
        #expect(next?.value(forHTTPHeaderField: "Depth") == "0")
        // A 303 means GET, except from a well-known path (RFC 6764 section 5).
        let seeOther = HTTPURLResponse(url: original.url!, statusCode: 303, httpVersion: nil, headerFields: nil)!
        let discovered = await SameOriginRedirects().urlSession(.shared, task: task, willPerformHTTPRedirection: seeOther,
                                                                newRequest: URLRequest(url: URL(string: "https://jmap.example.test/dav/")!))
        #expect(discovered?.httpMethod == "PROPFIND")
        var report = original
        report.url = URL(string: "https://jmap.example.test/dav/calendars/me/default/")
        report.httpMethod = "REPORT"
        let reportTask = URLSession(configuration: .ephemeral).dataTask(with: report)
        let elsewhere = await SameOriginRedirects().urlSession(.shared, task: reportTask, willPerformHTTPRedirection: seeOther,
                                                               newRequest: URLRequest(url: URL(string: "https://jmap.example.test/dav/result")!))
        #expect(elsewhere?.httpMethod == "GET")
        #expect(elsewhere?.httpBody == nil)
        #expect(elsewhere?.value(forHTTPHeaderField: "Authorization") == "Bearer t")
        let away = await SameOriginRedirects().urlSession(.shared, task: task, willPerformHTTPRedirection: moved,
                                                          newRequest: URLRequest(url: URL(string: "https://evil.example.test/dav/")!))
        #expect(away == nil)
    }

    @Test func aCalendarHomeOffTheSessionsOriginIsRefused() async throws {
        dav.state.withLock { $0.homeOffOrigin = true }
        let ctx = try context()
        await #expect(throws: JMAPError.self) { try await ctx.syncCalendars(now: now) }
    }

    @Test func anEventThatStartedYesterdayShowsToday() async throws {
        dav.put("overnight.ics", Self.vevent("o", "20261201T220000Z", "20261202T060000Z", summary: "Overnight"))
        let ctx = try context()
        try await ctx.syncCalendars(now: now)
        let day2 = Date(timeIntervalSince1970: 1_796_169_600) // 2026-12-02T00:00Z
        #expect(try ctx.mail.read { try $0.occurrences(from: day2, to: day2.addingTimeInterval(86_400)) }.map(\.summary) == ["Overnight"])
    }

    @Test func pushNoticesCalendarChanges() throws {
        let cal = try JSONDecoder.jmap.decode(JSONValue.self, from: Data(#"{"@type":"StateChange","changed":{"a":{"CalendarEvent":"5"}}}"#.utf8))
        let mailOnly = try JSONDecoder.jmap.decode(JSONValue.self, from: Data(#"{"@type":"StateChange","changed":{"a":{"Email":"5"}}}"#.utf8))
        #expect(PushConnection.mentionsCalendar(cal))
        #expect(!PushConnection.mentionsCalendar(mailOnly))
    }
}

@MainActor struct AgendaDaysTests {
    let cal = Calendar.current
    func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        cal.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }
    func item(_ s: String, _ start: Date, _ end: Date, allDay: Bool = false) -> CalendarItem {
        CalendarItem(eventHref: s, recurrenceId: "", calendarHref: "c", calendarName: "C", color: nil, uid: s, start: start, end: end,
                     allDay: allDay, summary: s, location: nil, status: nil, joinURL: nil, myPartstat: nil)
    }

    @Test func itemsGroupByLocalDayWithAllDayFirstAndANowMarker() {
        let now = at(2, 12)
        let days = AgendaView.days([
            item("lunch", at(2, 12, 30), at(2, 13)),
            item("standup", at(2, 9), at(2, 9, 15)),
            item("trip", at(2, 0), at(4, 0), allDay: true),
            item("old", at(1, 9), at(1, 10)),
            item("overnight", at(2, 22), at(3, 6)),
        ], now: now)
        #expect(days.map { cal.component(.day, from: $0.day) } == [2, 3])
        #expect(days[0].items.map(\.summary) == ["trip", "standup", "lunch", "overnight"])
        #expect(days[0].nowIndex == 2)
        #expect(days[1].items.map(\.summary) == ["trip", "overnight"])
    }

    @Test func anEventRunningForYearsFillsOnlyTheAgendasFourteenDays() {
        let far = Date(timeIntervalSince1970: 32_503_680_000) // 3000-01-01
        let days = AgendaView.days([item("forever", at(2, 9), far)], now: at(2, 12))
        #expect(days.count == 14)
    }

    @Test func colorsReadCalendarHex() {
        #expect(CalendarText.rgb("#3478F6FF") == 0x3478F6)
        #expect(CalendarText.rgb("nonsense") == Theme.S.accent.light)
    }
}

/// The editor never drops what was typed (design.md "Calendar"): unread When, alerts past the first, All day.
@Suite struct EditorStateTests {
    @Test func unreadableWhenMarksTheFieldAndKeepsTheTimes() {
        let s = Date(timeIntervalSince1970: 1_796_000_000)
        var e = EditorState(item: nil, fields: EventFields(summary: "x", start: s, end: s.addingTimeInterval(3600)), calendar: nil)
        #expect(!e.canSave)
        e.calendar = "/home/"
        e.when = "sometime soonish"
        e.readWhen(QuickAdd(now: s.addingTimeInterval(-3600)))
        #expect(e.whenProblem && !e.canSave)
        #expect(e.fields.start == s)
        e.when = EditorState.whenText(e.fields)
        e.readWhen(QuickAdd(now: s.addingTimeInterval(-3600)))
        #expect(!e.whenProblem && e.canSave)
    }

    /// Save reads When only once it was typed in, and never for someone else's meeting: a title-only edit of an event
    /// the parser would refuse (14 hours) or of one in another zone keeps its times.
    @Test func saveLeavesUntypedTimesAlone() {
        let s = Date(timeIntervalSince1970: 1_796_000_000)
        let parser = QuickAdd(now: s.addingTimeInterval(-3600))
        var long = EditorState(item: nil, fields: EventFields(summary: "Offsite", start: s, end: s.addingTimeInterval(14 * 3600)), calendar: "/home/")
        long.fields.summary = "Offsite day"
        long.readWhenForSave(parser)
        #expect(!long.whenProblem && long.canSave)
        #expect(long.fields.start == s && long.fields.end == s.addingTimeInterval(14 * 3600))

        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        var away = EditorState(item: nil, fields: EventFields(summary: "Call", start: s, end: s.addingTimeInterval(1800), timeZone: tokyo), calendar: "/home/")
        away.fields.summary = "Call with Ken"
        away.readWhenForSave(parser)
        #expect(away.fields.start == s && away.fields.timeZone == tokyo && away.canSave)

        var guest = EditorState(item: nil, fields: EventFields(summary: "Review", start: s, end: s.addingTimeInterval(3600)), calendar: nil)
        guest.guestOnly = true
        guest.when = "tomorrow 3pm"
        guest.whenEdited = true
        guest.readWhenForSave(parser)
        #expect(guest.fields.start == s)

        var picked = EditorState(item: nil, fields: EventFields(summary: "x", start: s, end: s.addingTimeInterval(3600)), calendar: nil)
        picked.when = "sometime"
        picked.readWhen(parser)
        picked.setAllDay(true)
        #expect(!picked.whenEdited)
    }

    @Test func aChangedAlertIsAChange() {
        let s = Date(timeIntervalSince1970: 1_796_000_000)
        var e = EditorState(item: nil, fields: EventFields(summary: "x", start: s, end: s.addingTimeInterval(3600), alerts: [600]), calendar: nil)
        #expect(!e.dirty)
        e.alertMinutes = 30
        #expect(e.dirty)
    }

    @Test func alertsPastTheFirstAreKept() {
        let s = Date(timeIntervalSince1970: 1_796_000_000)
        var e = EditorState(item: nil, fields: EventFields(summary: "x", start: s, end: s.addingTimeInterval(3600), alerts: [600, 86_400]), calendar: nil)
        #expect(e.saved.alerts == [600, 86_400])
        e.alertMinutes = 30
        #expect(e.saved.alerts == [1800, 86_400])
        e.alertMinutes = nil
        #expect(e.saved.alerts == [])
    }

    @Test func existingEventInheritingDefaultAlertStaysCleanAndExplicitNoneWritesSuppressionSentinel() throws {
        let s = Date(timeIntervalSince1970: 1_796_000_000)
        let existing = CalendarItem(eventHref: "/dav/e.ics", recurrenceId: "", calendarHref: "/dav/c/", calendarName: "Personal",
                                    color: nil, uid: "u1", start: s, end: s.addingTimeInterval(3600), allDay: false,
                                    summary: "Sync", location: nil, status: nil, joinURL: nil, myPartstat: nil)
        // Event with no VALARM (alerts == nil) shows the 2-min default without being dirty or rewriting VALARM.
        var inherited = EditorState(item: existing, fields: EventFields(summary: "Sync", start: s, end: s.addingTimeInterval(3600), alerts: nil),
                                    calendar: existing.calendarHref, defaultAlertMinutes: 2)
        #expect(inherited.alertMinutes == 2)
        #expect(!inherited.dirty)
        #expect(inherited.saved.alerts == nil)

        // Changing it to None explicitly writes an ACTION:NONE VALARM sentinel so the server doesn't apply the fallback.
        inherited.alertMinutes = nil
        #expect(inherited.dirty)
        #expect(inherited.saved.alerts == [])

        let rawICS = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:u1\r\nDTSTART:20261202T150000Z\r\nDTEND:20261202T160000Z\r\nSUMMARY:Sync\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        let doc = try #require(ICalDoc.parse(rawICS))
        var vevent = doc.root.children[0]
        let original = try #require(EventText.fields(vevent, zones: [:], local: .gmt))
        #expect(original.alerts == nil)

        var suppressed = original
        suppressed.alerts = []
        EventText.write(suppressed, over: original, into: &vevent, organizer: nil, isMaster: true, local: .gmt, now: s)
        let writtenNone = vevent.children.filter { $0.name == "VALARM" }
        #expect(writtenNone.count == 1 && writtenNone[0].first("ACTION")?.value == "NONE")
        let rereadNone = try #require(EventText.fields(vevent, zones: [:], local: .gmt))
        #expect(rereadNone.alerts == [])

        // Switching to a custom per-appointment alert (e.g. 15 min) replaces the sentinel with a DISPLAY VALARM.
        var custom = rereadNone
        custom.alerts = [900]
        EventText.write(custom, over: rereadNone, into: &vevent, organizer: nil, isMaster: true, local: .gmt, now: s)
        let rereadCustom = try #require(EventText.fields(vevent, zones: [:], local: .gmt))
        #expect(rereadCustom.alerts == [900])

        // Alert picker choices include 2 min and preserve custom non-preset alerts.
        #expect(CalendarText.alerts.contains { $0.1 == 2 && $0.0 == "2 min before" })
        #expect(CalendarText.alertChoices(including: 20).contains { $0.1 == 20 && $0.0 == "20 min before" })
    }

    @Test func allDayCoversTheDaysAndBackGivesAnHour() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let s = cal.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 22))!
        var e = EditorState(item: nil, fields: EventFields(summary: "x", start: s, end: s.addingTimeInterval(5 * 3600)), calendar: nil)
        e.setAllDay(true, cal)
        #expect(e.fields.allDay)
        #expect(e.fields.start == cal.date(from: DateComponents(year: 2026, month: 12, day: 3)))
        #expect(e.fields.end == cal.date(from: DateComponents(year: 2026, month: 12, day: 5)))
        e.setAllDay(false, cal)
        #expect(e.fields.end.timeIntervalSince(e.fields.start) == 3600)
        #expect(cal.component(.hour, from: e.fields.start) == 9)
    }
}
