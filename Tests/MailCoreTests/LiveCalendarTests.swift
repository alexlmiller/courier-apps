import Foundation
import CryptoKit
import GRDB
import Testing
@testable import MailCore

/// The calendar against a real cf-mail-server (README "Live loop test"): sync, writes, a series and one of its
/// occurrences, answers, and the guest-message headers. Local servers only, as `LiveServerTests`; guests are at
/// `example.test`.
@Suite(.enabled(if: LiveServer.configured, "set COURIER_IT_URL and COURIER_IT_TOKEN"), .serialized)
struct LiveCalendarTests {
    let dir = URL.temporaryDirectory.appending(path: "courier-live-cal-\(UUID().uuidString)")
    let utc = TimeZone(identifier: "UTC")!

    func context() async throws -> AccountContext {
        _ = try await LiveServer.session()
        let ctx = try AccountContext(id: "live-cal", directory: dir,
                                     client: JMAPClient(sessionURL: LiveServer.url, token: LiveServer.token))
        await ctx.requestSync()
        await ctx.waitForSync()
        try await ctx.syncCalendars()
        return ctx
    }

    /// Sends what is queued and reads the server's copy back.
    func settle(_ ctx: AccountContext) async throws {
        try await ctx.flushCalendarChanges()
        try await ctx.syncCalendars()
    }

    func items(_ ctx: AccountContext, _ tag: Substring) throws -> [CalendarItem] {
        try ctx.mail.read { try $0.occurrences(from: Date().addingTimeInterval(-86_400 * 60), to: Date().addingTimeInterval(86_400 * 120)) }
            .filter { $0.summary.contains(tag) }
    }

    func serverICS(_ ctx: AccountContext, _ href: String) async throws -> String? {
        let (data, http) = try await ctx.calendarClient().request("GET", try ctx.calendarClient().url(href), contentType: "text/calendar")
        return http.statusCode == 200 ? String(decoding: data, as: UTF8.self) : nil
    }

    func day(_ days: Double, hour: Double) -> Date {
        let midnight = Calendar.current.startOfDay(for: Date())
        return midnight.addingTimeInterval(days * 86_400 + hour * 3600)
    }

    @Test func createEditDeleteRoundTrip() async throws {
        let tag = UUID().uuidString.prefix(6)
        let ctx = try await context()
        let calendars = try ctx.mail.read { try $0.calendars() }
        #expect(!calendars.isEmpty, "the server lists no calendar")

        // Create in a named zone, so the write carries a VTIMEZONE.
        let zone = TimeZone(identifier: "America/Los_Angeles")!
        let f = EventFields(summary: "live \(tag) one-off", start: day(2, hour: 10), end: day(2, hour: 11), timeZone: zone,
                            location: "Room 4", alerts: [600])
        _ = try await ctx.createEvent(f)
        try await settle(ctx)
        let made = try #require(try items(ctx, tag).first)
        #expect(made.start == f.start && made.end == f.end)
        let ics = try #require(try await serverICS(ctx, made.eventHref))
        #expect(ics.contains("BEGIN:VTIMEZONE") && ics.contains("TZID:America/Los_Angeles"), "\(ics)")
        #expect(ics.contains("DTSTART;TZID=America/Los_Angeles"), "\(ics)")
        #expect(ics.contains("BEGIN:VALARM"), "\(ics)")

        // Edit: a new title and time come back from the server.
        var g = f
        g.summary = "live \(tag) moved"
        g.start = day(3, hour: 14)
        g.end = day(3, hour: 15)
        try await ctx.updateEvent(made, to: g)
        try await settle(ctx)
        let moved = try #require(try items(ctx, tag).first)
        #expect(moved.summary == g.summary && moved.start == g.start)
        #expect(try await serverICS(ctx, moved.eventHref)?.contains("SUMMARY:live \(tag) moved") == true)

        // Delete.
        try await ctx.deleteEvent(moved)
        try await settle(ctx)
        #expect(try items(ctx, tag).isEmpty)
        #expect(try await serverICS(ctx, moved.eventHref) == nil)
        await ctx.stop()
    }

    @Test func aSeriesItsUntilAnOccurrenceAndExdate() async throws {
        let tag = UUID().uuidString.prefix(6)
        let ctx = try await context()
        let start = day(1, hour: 9)
        let until = CalDAVClient.utc(start.addingTimeInterval(86_400 * 4 + 3600))
        let f = EventFields(summary: "live \(tag) daily", start: start, end: start.addingTimeInterval(1800),
                            recurrence: "FREQ=DAILY;UNTIL=\(until)")
        _ = try await ctx.createEvent(f)
        try await settle(ctx)
        var all = try items(ctx, tag)
        #expect(all.count == 5, "UNTIL expands to five days: \(all.map(\.start))")

        // One occurrence moved by an hour: an override.
        let third = try #require(all.sorted { $0.start < $1.start }.dropFirst(2).first)
        var one = f
        one.start = third.start.addingTimeInterval(3600)
        one.end = one.start.addingTimeInterval(1800)
        one.recurrence = nil
        try await ctx.updateEvent(third, scope: .this, to: one)
        try await settle(ctx)
        all = try items(ctx, tag).sorted { $0.start < $1.start }
        #expect(all.count == 5)
        #expect(all.contains { $0.start == one.start && $0.recurrenceId != nil }, "\(all.map { ($0.start, $0.recurrenceId) })")

        // Another occurrence deleted: an EXDATE.
        let fourth = try #require(all.first { $0.start == third.start.addingTimeInterval(86_400) })
        try await ctx.deleteEvent(fourth, scope: .this)
        try await settle(ctx)
        all = try items(ctx, tag)
        #expect(all.count == 4)
        let ics = try #require(try await serverICS(ctx, fourth.eventHref))
        #expect(ics.contains("EXDATE"), "\(ics)")
        #expect(ics.contains("RECURRENCE-ID"), "\(ics)")

        // This and following: the series ends before it and a new one starts.
        let second = try #require(all.sorted { $0.start < $1.start }.dropFirst().first)
        var later = f
        later.summary = "live \(tag) daily later"
        later.start = second.start.addingTimeInterval(1800)
        later.end = later.start.addingTimeInterval(1800)
        try await ctx.updateEvent(second, scope: .following, to: later)
        try await settle(ctx)
        all = try items(ctx, tag)
        #expect(all.filter { $0.summary == f.summary }.count == 1, "\(all.map { ($0.summary, $0.start) })")
        #expect(all.contains { $0.summary == later.summary })

        for href in Set(all.map(\.eventHref)) {
            if let item = all.first(where: { $0.eventHref == href }) { try await ctx.deleteEvent(item) }
        }
        try await settle(ctx)
        #expect(try items(ctx, tag).isEmpty)
        await ctx.stop()
    }

    /// An event with a guest: the server schedules it (it may rewrite the PUT and leave the ETag out), holds the
    /// guest's message, and Undo inside the hold reaches no one. `none` sends nothing.
    @Test func aGuestEventIsHeldAndUndone() async throws {
        let tag = UUID().uuidString.prefix(6)
        let ctx = try await context()
        let f = EventFields(summary: "live \(tag) with guest", start: day(4, hour: 13), end: day(4, hour: 14),
                            guests: [.init(email: "guest-\(tag)@example.test", name: "Guest")])
        _ = try await ctx.createEvent(f)
        try await settle(ctx)
        let made = try #require(try items(ctx, tag).first)
        let ics = try #require(try await serverICS(ctx, made.eventHref)).replacingOccurrences(of: "\r\n ", with: "").replacingOccurrences(of: "\n ", with: "")
        #expect(ics.contains("ORGANIZER") && !ics.contains("CN=:"), "\(ics)")
        #expect(ics.lowercased().contains("guest-\(tag.lowercased())@example.test"), "\(ics)")

        // A second write against the ETag the cache now has: it lands, so the cache kept the right one.
        var g = f
        g.location = "Cafe"
        try await ctx.updateEvent(made, to: g)
        try await settle(ctx)
        #expect(try await serverICS(ctx, made.eventHref)?.contains("LOCATION:Cafe") == true)
        let waiting = try ctx.work.calendarChanges()
        #expect(waiting.isEmpty, "a change is still waiting: \(waiting.map(\.summary))")

        // Undo inside the hold.
        let undone = try await ctx.undoCalendarChange(within: 30)
        #expect(undone)
        try await settle(ctx)
        #expect(try await serverICS(ctx, made.eventHref)?.contains("LOCATION:Cafe") == false)

        // Quiet delete: Schedule-Send none.
        let last = try #require(try items(ctx, tag).first)
        try await ctx.deleteEvent(last, notify: false)
        try await settle(ctx)
        #expect(try items(ctx, tag).isEmpty)
        await ctx.stop()
    }

    /// An invitation where Alex is a guest, written as the server's iMIP would store it: Yes writes our PARTSTAT.
    @Test func answeringAnInvitation() async throws {
        let tag = UUID().uuidString.prefix(6)
        let ctx = try await context()
        let me = try #require(ctx.localCalendarMe().first, "no identity")
        let cal = try #require(try ctx.mail.read { try $0.calendars() }.first { !$0.readOnly })
        let uid = "live-\(tag)@example.test"
        let start = CalDAVClient.utc(day(5, hour: 16)), end = CalDAVClient.utc(day(5, hour: 17))
        let ics = """
            BEGIN:VCALENDAR\r
            VERSION:2.0\r
            PRODID:-//example.test//live//EN\r
            BEGIN:VEVENT\r
            UID:\(uid)\r
            DTSTAMP:\(start)\r
            DTSTART:\(start)\r
            DTEND:\(end)\r
            SUMMARY:live \(tag) invitation\r
            ORGANIZER;CN=Priya:mailto:priya-\(tag)@example.test\r
            ATTENDEE;CN=Priya;PARTSTAT=ACCEPTED:mailto:priya-\(tag)@example.test\r
            ATTENDEE;PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:\(me)\r
            END:VEVENT\r
            END:VCALENDAR\r

            """
        let href = cal.href.hasSuffix("/") ? "\(cal.href)\(tag).ics" : "\(cal.href)/\(tag).ics"
        let (status, _) = try await ctx.calendarClient().put(href, ics: ics, ifMatch: nil, quiet: true)
        #expect((200..<300).contains(status), "PUT of an invitation: \(status)")
        try await ctx.syncCalendars()
        let item = try #require(try items(ctx, tag).first)
        #expect(item.myPartstat == "NEEDS-ACTION")
        try await ctx.respond(item, partstat: "ACCEPTED")
        try await settle(ctx)
        #expect(try items(ctx, tag).first?.myPartstat == "ACCEPTED")
        let stored = try #require(try await serverICS(ctx, href))
        #expect(stored.replacingOccurrences(of: "\r\n ", with: "").contains("PARTSTAT=ACCEPTED"), "\(stored)")
        let last = try #require(try items(ctx, tag).first)
        try await ctx.deleteEvent(last, notify: false)
        try await settle(ctx)
        await ctx.stop()
    }

    /// An invitation by mail through `wrangler dev`'s local email handler: the server's iMIP stores the event with a
    /// `mid:` LINK and names it in `Email.calendarEvent`, and the app finds the event from the email.
    @Test(.enabled(if: LiveServer.env["COURIER_IT_INGEST"] == "1", "set COURIER_IT_INGEST=1 against wrangler dev"))
    func anInvitationByMail() async throws {
        let tag = UUID().uuidString.prefix(6)
        let ctx = try await context()
        let me = try #require(ctx.localCalendarMe().first, "no identity")
        let uid = "live-mail-\(tag)@example.test"
        let start = CalDAVClient.utc(day(6, hour: 15)), end = CalDAVClient.utc(day(6, hour: 16))
        let raw = [
            "Authentication-Results: mx.cloudflare.net; dkim=pass header.d=example.test; spf=pass smtp.mailfrom=priya@example.test; dmarc=pass header.from=example.test",
            "From: Priya <priya@example.test>", "To: \(me)", "Subject: Invitation: live \(tag) by mail", "Message-ID: <\(uid)>",
            "Date: \(Date().formatted(.iso8601))", "MIME-Version: 1.0", "Content-Type: text/calendar; method=REQUEST; charset=utf-8", "",
            "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//example.test//live//EN", "METHOD:REQUEST", "BEGIN:VEVENT", "UID:\(uid)",
            "DTSTAMP:\(start)", "DTSTART:\(start)", "DTEND:\(end)", "SUMMARY:live \(tag) by mail",
            "ORGANIZER;CN=Priya:mailto:priya@example.test", "ATTENDEE;PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:\(me)",
            "SEQUENCE:0", "END:VEVENT", "END:VCALENDAR", "",
        ].joined(separator: "\r\n")
        var c = URLComponents(url: LiveServer.url, resolvingAgainstBaseURL: false)!
        c.path = "/cdn-cgi/handler/email"
        c.queryItems = [.init(name: "from", value: "priya@example.test"), .init(name: "to", value: me)]
        var req = URLRequest(url: c.url!)
        req.httpMethod = "POST"
        req.httpBody = Data(raw.utf8)
        let transport = URLSessionTransport()
        defer { transport.invalidate() }
        let (_, resp) = try await transport.send(req)
        #expect(resp.statusCode == 200)

        // The ingest queue and iMIP job run after the handler returns.
        var invitation: Invitation?
        for _ in 0..<20 where invitation?.item == nil {
            try await Task.sleep(for: .milliseconds(500))
            await ctx.requestSync()
            await ctx.waitForSync()
            try await ctx.syncCalendars()
            if let id = try ctx.mail.read({ try $0.email(messageId: uid) })?.emailId { invitation = ctx.alertInvitation(emailId: id) }
        }
        let found = try #require(invitation)
        #expect(found.method == "REQUEST")
        let item = try #require(found.item, "the email names no stored event")
        #expect(item.uid == uid && item.myPartstat == "NEEDS-ACTION")
        let ics = try #require(try await serverICS(ctx, item.eventHref))
        #expect(ics.contains("LINK;LINKREL=related;VALUE=URI:mid:\(uid)"), "\(ics)")
        #expect(try ctx.mail.read { try $0.email(messageId: String(uid)) }?.subject == "Invitation: live \(tag) by mail")

        try await ctx.deleteEvent(item, notify: false)
        try await settle(ctx)
        await ctx.stop()
    }

    @Test func eventAlertsAndSnooze() async throws {
        let ctx = try await context()
        #expect(await ctx.offersEventAlerts() == true)
        var token = PushToken(deviceToken: Data((0..<32).map { _ in UInt8.random(in: 0...255) }), bundleId: "net.alexmiller.courier",
                              environment: "sandbox", name: "live test")
        if try await ctx.client.sessionIfNeeded().selectedAccount?.accountCapabilities[Capability.apns]?["encrypted"]?.bool == true {
            token.route = "direct"
            let publicKey = P256.KeyAgreement.PrivateKey().publicKey.x963Representation.base64EncodedString()
            token.publicKey = Data(repeating: 1, count: 16).base64EncodedString() + "." + publicKey
        }
        let r = try #require(try await ctx.registerPush(token, level: .important, eventAlerts: false))
        #expect(r.eventAlerts == false)
        let on = try #require(try await ctx.registerPush(token, level: .important, eventAlerts: true))
        #expect(on.id == r.id && on.eventAlerts == true)

        let tag = UUID().uuidString.prefix(6)
        _ = try await ctx.createEvent(EventFields(summary: "live \(tag) alert", start: day(1, hour: 12), end: day(1, hour: 13), alerts: [300]))
        try await settle(ctx)
        let item = try #require(try items(ctx, tag).first)
        let payload = EventAlertPayload(accountId: try await ctx.client.accountId(), eventHref: item.eventHref, uid: item.uid,
                                        start: item.start, deviceId: on.id)
        let at = try await ctx.snoozeEventAlert(payload, minutes: 5)
        #expect(at != nil)
        if let at { #expect(abs(at.timeIntervalSinceNow - 300) < 60, "snoozed until \(at)") }

        try await ctx.deleteEvent(item, notify: false)
        try await settle(ctx)
        _ = try await ctx.registerPush(token, level: .off)
        await ctx.stop()
    }

    /// An outside calendar (calendar.md, Type: CalendarFeed) on a server with `FEED_URL_KEY` set: add, change, its
    /// read-only collection over CalDAV, and remove. The address is a name that doesn't resolve, so the server's fetch
    /// fails (`http-0`) and nothing outside is read.
    @Test func anOutsideCalendarRoundTrip() async throws {
        let ctx = try await context()
        guard ctx.feedLimits() != nil else {
            Issue.record("the server doesn't offer feeds: set FEED_URL_KEY in .dev.vars")
            return
        }
        let tag = UUID().uuidString.prefix(6).lowercased()
        try await ctx.addCalendarFeed(url: "webcal://courier-\(tag).example.net/cal.ics", name: "live \(tag) feed", color: "#10B981", alerts: false)
        await ctx.waitForSync()
        let f = try #require(ctx.calendarFeeds().first { $0.name == "live \(tag) feed" })
        #expect(!f.id.hasPrefix("new-") && f.refused == nil, "\(f)")
        #expect(f.urlHost == "courier-\(tag).example.net" && f.color == "#10B981")
        let href = try #require(f.calendarHref)

        try await ctx.updateCalendarFeed(f.id, intervalMinutes: 60, alerts: true)
        await ctx.waitForSync()
        try await ctx.syncCalendarFeeds(force: true)
        let changed = try #require(ctx.calendarFeeds().first { $0.id == f.id })
        #expect(changed.intervalMinutes == 60 && changed.alerts == true)

        try await ctx.syncCalendars()
        let cal = try #require(try ctx.mail.read { try $0.calendars() }.first { CalDAVClient.same($0.href, href) }, "no collection at \(href)")
        #expect(cal.readOnly)
        // Give the queued fetch a moment, then read what it says.
        for _ in 0..<10 where ctx.calendarFeeds().first(where: { $0.id == f.id })?.lastError == nil {
            try await Task.sleep(for: .seconds(1))
            try await ctx.syncCalendarFeeds(force: true)
        }
        let after = try #require(ctx.calendarFeeds().first { $0.id == f.id })
        print("feed after fetch: lastError=\(after.lastError ?? "nil") status=\(after.status())")

        try await ctx.removeCalendarFeed(f.id)
        await ctx.waitForSync()
        try await ctx.syncCalendarFeeds(force: true)
        #expect(!ctx.calendarFeeds().contains { $0.id == f.id })
        try await ctx.syncCalendars()
        #expect(try ctx.mail.read { try $0.calendars() }.allSatisfy { !CalDAVClient.same($0.href, href) })
    }
}
