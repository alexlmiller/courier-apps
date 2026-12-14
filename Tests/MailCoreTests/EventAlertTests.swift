import Foundation
import Testing
@testable import MailCore

/// Event alerts (cf-mail-server `docs/extensions/calendar.md`, "Event alerts"; design.md "Event alerts"): the
/// device's `eventAlerts` switch, the push payload, and the text filled in from the event.
@Suite struct EventAlertTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-event-alert-\(UUID().uuidString)")

    func context(events: Bool?) throws -> AccountContext {
        server.with { $0.apnsCapability = true; $0.calendarEventAlerts = events }
        return try AccountContext(id: "test", directory: dir,
                                  client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    let token = PushToken(deviceToken: Data(repeating: 0xab, count: 32), bundleId: "net.alexmiller.courier", environment: "sandbox", name: "Duo")
    var devices: [[String: JSONValue]] { server.with { Array($0.pushDevices.values) } }

    @Test func eventAlertsAreSentOnlyToAServerThatOffersThem() async throws {
        let plain = try context(events: nil)
        #expect(await plain.offersEventAlerts() == false)
        let r = try #require(try await plain.registerPush(token, level: .important, eventAlerts: false))
        #expect(r.eventAlerts == nil)
        #expect(devices[0]["eventAlerts"] == nil)
    }

    @Test func aCapabilityWithEventAlertsOffIsNotOffered() async throws {
        let ctx = try context(events: false)
        #expect(await ctx.offersEventAlerts() == false)
    }

    @Test func theSwitchIsSetAtCreateAndChangedAfter() async throws {
        let ctx = try context(events: true)
        #expect(await ctx.offersEventAlerts() == true)
        let first = try #require(try await ctx.registerPush(token, level: .important))
        #expect(first.eventAlerts == true)
        #expect(devices[0]["eventAlerts"] == true)
        let before = server.with { $0.requests.count }
        _ = try await ctx.registerPush(token, level: .important, eventAlerts: true)
        #expect(server.with { $0.requests.dropFirst(before) } == [["PushDevice/get"]])
        let off = try #require(try await ctx.registerPush(token, level: .important, eventAlerts: false))
        #expect(off.id == first.id && off.eventAlerts == false)
        #expect(devices.count == 1 && devices[0]["eventAlerts"] == false)
        #expect(try ctx.pushRegistration()?.eventAlerts == false)
    }

    @Test func aDeviceWithoutTheFieldCountsAsOn() async throws {
        let ctx = try context(events: true)
        _ = try await ctx.registerPush(token, level: .important)
        server.with { s in for k in s.pushDevices.keys { s.pushDevices[k]?["eventAlerts"] = nil } }
        let before = server.with { $0.requests.count }
        _ = try await ctx.registerPush(token, level: .important, eventAlerts: true)
        #expect(server.with { $0.requests.dropFirst(before) } == [["PushDevice/get"]])
    }

    // MARK: Snooze

    @Test func snoozeSendsTheOccurrenceBackAsThePushWroteIt() async throws {
        let ctx = try context(events: true)
        var push = Self.push
        push["start"] = "2026-12-08T09:00:00.000Z"
        let payload = try #require(EventAlertPayload(userInfo: push))
        let at = try await ctx.snoozeEventAlert(payload)
        #expect(at == ISO8601DateFormatter().date(from: "2026-12-08T09:05:00Z"))
        let sent = try #require(server.with { $0.eventAlertSnoozes }.first)
        #expect(sent["start"] == "2026-12-08T09:00:00.000Z")
        #expect(sent["eventHref"]?.string == payload.eventHref)
        #expect(sent["minutes"]?.int == 5)
        #expect(server.with { $0.requests }.last == ["EventAlert/snooze"])
        // The extension's copy of the payload keeps the push's own text.
        #expect(EventAlertPayload(userInfo: payload.userInfo)?.wireStart == "2026-12-08T09:00:00.000Z")
    }

    @Test func snoozeIsNotSentToAServerWithoutEventAlerts() async throws {
        let ctx = try context(events: nil)
        let payload = try #require(EventAlertPayload(userInfo: Self.push))
        await #expect(throws: PushDeviceError.self) { try await ctx.snoozeEventAlert(payload) }
        #expect(server.with { $0.eventAlertSnoozes }.isEmpty)
    }

    @Test func anInvitationAlertHasItsOwnCategoryAndText() throws {
        let p = try #require(AlertPayload(userInfo: ["accountId": "a1", "emailId": "e1", "threadId": "t1", "kind": "invite",
                                                     "aps": ["category": "INVITATION"]]))
        #expect(p.kind == .invite && p.category == AlertCategory.invitation)
        let text = AlertText(kind: .invite, message: AlertMessage(from: EmailAddress(name: "Maya Chen", email: "maya@example.test"),
                                                                  subject: "Northwind intro", preview: "Invitation from Maya"))
        #expect(text.title == "Maya Chen" && text.subtitle == "Invitation" && text.body == "Northwind intro\nInvitation from Maya")
        #expect(AlertAction.partstat(AlertAction.yes) == "ACCEPTED")
        #expect(AlertAction.partstat(AlertAction.maybe) == "TENTATIVE")
        #expect(AlertAction.partstat(AlertAction.no) == "DECLINED")
    }

    // MARK: Payload

    static var push: [AnyHashable: Any] { [
        "aps": ["category": "EVENT"], "accountId": "a1", "eventHref": "/dav/calendars/me/default/standup.ics", "uid": "standup",
        "recurrenceId": "2026-12-08T16:00:00Z", "start": "2026-12-08T16:00:00Z", "deviceId": "pd1", "kind": "event",
    ] }

    @Test func thePushIsReadAndRoundTripsWithWhatTheExtensionAdds() throws {
        var p = try #require(EventAlertPayload(userInfo: Self.push))
        #expect(p.eventHref == "/dav/calendars/me/default/standup.ics")
        #expect(p.start == Date(timeIntervalSince1970: 1_796_745_600))
        #expect(p.recurrenceId == p.start)
        #expect(p.deviceId == "pd1")
        p.enriched = true
        p.localAccountId = "0f6d1c2e-3a4b-4c5d-8e9f-a0b1c2d3e4f5"
        p.join = URL(string: "https://meet.google.com/abc-defg-hij")
        #expect(EventAlertPayload(userInfo: p.userInfo) == p)
        // A mail alert's payload isn't an event's, and an event's isn't mail's.
        #expect(AlertPayload(userInfo: Self.push) == nil)
        #expect(EventAlertPayload(userInfo: ["kind": "other", "accountId": "a1", "emailId": "e", "threadId": "t"]) == nil)
    }

    @Test func aNullRecurrenceIdAndAPlainHttpJoinAreDropped() throws {
        var info = Self.push
        info["recurrenceId"] = NSNull()
        info["join"] = "http://meet.example.test/abc"
        let p = try #require(EventAlertPayload(userInfo: info))
        #expect(p.recurrenceId == nil && p.join == nil)
    }

    // MARK: The occurrence and its text

    static let series = """
        BEGIN:VCALENDAR\r
        BEGIN:VEVENT\r
        UID:standup\r
        DTSTART:20261201T160000Z\r
        DTEND:20261201T163000Z\r
        RRULE:FREQ=DAILY\r
        SUMMARY:Standup\r
        LOCATION:https://meet.google.com/abc-defg-hij\r
        ORGANIZER:mailto:sam@example.test\r
        ATTENDEE;CN=Alex:mailto:me@example.test\r
        ATTENDEE;CN=Dana Whitlock:mailto:dana@example.test\r
        END:VEVENT\r
        BEGIN:VEVENT\r
        UID:standup\r
        RECURRENCE-ID:20261209T160000Z\r
        DTSTART:20261209T170000Z\r
        DTEND:20261209T174500Z\r
        SUMMARY:Standup (moved)\r
        LOCATION:Room 4\r
        END:VEVENT\r
        END:VCALENDAR\r
        """

    @Test func aSeriesOccurrenceTakesTheSeriesLengthAtThePushedStart() throws {
        let p = try #require(EventAlertPayload(userInfo: Self.push))
        let e = try #require(EventAlertEvent.pick(ICal.events(Self.series), for: p, me: ["me@example.test"]))
        #expect(e.summary == "Standup")
        #expect(e.start == p.start && e.end == p.start.addingTimeInterval(1800))
        #expect(e.join?.host() == "meet.google.com")
        #expect(e.guests.map(\.email) == ["sam@example.test", "dana@example.test"])
        let text = EventAlertText(event: e, zone: TimeZone(identifier: "UTC")!)
        #expect(text.title == "Standup")
        #expect(text.subtitle.hasPrefix(EventAlertText.range(e.start, e.end, zone: TimeZone(identifier: "UTC")!)))
        // The location is the meeting link: not shown as a place.
        #expect(!text.body.contains("meet.google.com"))
        #expect(text.body.lowercased().hasPrefix("with sam"))
    }

    @Test func aMovedOccurrenceIsFoundByItsRecurrenceId() throws {
        let p = EventAlertPayload(accountId: "a1", eventHref: "/x.ics", uid: "standup",
                                  recurrenceId: Date(timeIntervalSince1970: 1_796_832_000), start: Date(timeIntervalSince1970: 1_796_835_600))
        let e = try #require(EventAlertEvent.pick(ICal.events(Self.series), for: p))
        #expect(e.summary == "Standup (moved)")
        #expect(e.end.timeIntervalSince(e.start) == 2700)
        #expect(EventAlertText(event: e, account: "Personal", zone: TimeZone(identifier: "UTC")!).body.hasPrefix("Room 4"))
    }

    @Test func anotherUidIsNotTheEvent() {
        let p = EventAlertPayload(accountId: "a1", eventHref: "/x.ics", uid: "other", start: Date())
        #expect(EventAlertEvent.pick(ICal.events(Self.series), for: p) == nil)
    }

    // MARK: The resource and the store

    @Test func theExtensionReadsTheOneResourceOverCalDAV() async throws {
        let mail = FakeJMAPServer()
        let dav = FakeCalDAV(mail: mail)
        dav.put("standup.ics", Self.series)
        let entry = PushDirectory.Entry(serverAccountId: "a1", sessionURL: mail.sessionURL, id: "acct1", name: "Personal")
        let client = entry.calDAV(credential: Credential(accessToken: "t"), transport: dav)
        let events = try #require(try await client.resource(FakeCalDAV.calendar + "standup.ics"))
        #expect(events.count == 2)
        #expect(try await client.resource(FakeCalDAV.calendar + "gone.ics") == nil)
    }

    @Test func anEventAlertFindsItsAccountLikeMail() {
        let d = PushDirectory(accounts: [
            .init(serverAccountId: "a1", sessionURL: URL(string: "https://one.example.test/jmap")!, id: "x", name: "X", deviceId: "pd1"),
            .init(serverAccountId: "a1", sessionURL: URL(string: "https://two.example.test/jmap")!, id: "y", name: "Y", deviceId: "pd9"),
        ])
        let p = EventAlertPayload(accountId: "a1", eventHref: "/x.ics", uid: "u", start: Date(), deviceId: "pd1")
        #expect(d.entries(for: p).map(\.id) == ["x"])
        var unnamed = p
        unnamed.deviceId = nil
        #expect(d.entries(for: unnamed).count == 2)
    }
}
