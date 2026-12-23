import Foundation
import Testing
@testable import MailCore

@Suite struct CalendarSettingsTests {
    let server = FakeJMAPServer()

    @Test func aPartialCopyKeepsTheDefaultsForWhatItLacks() throws {
        let s = try JSONDecoder().decode(CalendarSettings.self, from: Data(#"{"defaultLength":45,"workingHours":{"2":{"start":8,"end":16},"9":{"start":1,"end":2}},"future":true}"#.utf8))
        #expect(s.defaultLength == 45)
        #expect(s.defaultCalendarHref == nil)
        #expect(s.defaultAlertMinutes == 2)
        #expect(s.workingHours == [2: .init(start: 8, end: 16)])
        #expect(s.lengths == CalendarSettings.standard.lengths)
        #expect(s.videoLink == nil && s.secondZone == nil)
        let back = try JSONDecoder().decode(CalendarSettings.self, from: JSONEncoder().encode(s))
        #expect(back == s)

        // Explicit null ("None") round-trips as nil instead of falling back to 2.
        var none = s
        none.defaultAlertMinutes = nil
        let decodedNone = try JSONDecoder().decode(CalendarSettings.self, from: JSONEncoder().encode(none))
        #expect(decodedNone.defaultAlertMinutes == nil)
    }

    @Test func workingHoursShadeTheGridAndPickWhereItOpens() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        let monday = cal.date(from: DateComponents(year: 2027, month: 1, day: 4))!, saturday = monday.addingTimeInterval(86_400 * 5)
        var s = CalendarSettings.standard
        s.workingHours[2] = .init(start: 7.5, end: 15)
        #expect(CalendarGrid.offHours([monday, saturday], calendar: cal, settings: s) == [[0..<7.5, 15..<24], [0..<24]])
        #expect(CalendarGrid.openingHour([monday], now: monday.addingTimeInterval(-86_400 * 7), calendar: cal, settings: s) == 7.5)
        s.workingHours[7] = .init(start: 10, end: 12)
        #expect(CalendarGrid.offHours([saturday], calendar: cal, settings: s) == [[0..<10, 12..<24]])
    }

    @Test func quickAddTakesTheLengthsAndTheVideoLink() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var s = CalendarSettings.standard
        s.defaultLength = 45
        s.lengths["standup"] = 15
        let plain = QuickAdd(now: now, settings: s.quickAdd) { _ in [] }
        let r = plain.parse("Review friday 2pm")
        #expect(r.end?.timeIntervalSince(try #require(r.start)) == 2700)
        let short = plain.parse("Standup friday 9am")
        #expect(short.end?.timeIntervalSince(try #require(short.start)) == 900)
        // No link saved: "zoom" stays in the title.
        #expect(plain.parse("Planning zoom friday 2pm").title.contains("zoom"))

        s.videoLink = CalendarSettings.link("zoom.example.test/j/123")
        #expect(s.videoLink == "https://zoom.example.test/j/123")
        let linked = QuickAdd(now: now, settings: s.quickAdd) { _ in [] }.parse("Planning zoom friday 2pm")
        #expect(linked.video == "zoom")
        #expect(EventFields(linked)?.location == "https://zoom.example.test/j/123")
        #expect(EventFields(linked)?.url == nil)
        // Timed events default to 2 minutes before start unless overridden; all-day events get no alert.
        #expect(EventFields(linked)?.alerts == [120])
        let custom = QuickAdd(now: now, settings: s.quickAdd) { _ in [] }.parse("Planning friday 2pm alert 15m")
        #expect(EventFields(custom)?.alerts == [900])
        let allDay = QuickAdd(now: now, settings: s.quickAdd) { _ in [] }.parse("Offsite friday")
        #expect(EventFields(allDay)?.allDay == true && EventFields(allDay)?.alerts == nil)
    }

    @Test func aSecondZoneOnlyWhenItDiffers() {
        var s = CalendarSettings.standard
        #expect(s.second(besides: TimeZone(identifier: "America/Denver")!) == nil)
        s.secondZone = "America/Denver"
        #expect(s.second(besides: TimeZone(identifier: "America/Denver")!) == nil)
        #expect(s.second(besides: TimeZone(identifier: "Europe/London")!)?.identifier == "America/Denver")
        s.secondZone = "Not/AZone"
        #expect(s.second(besides: .gmt) == nil)
    }

    @Test func settingsSyncThroughTheServerSetting() async throws {
        server.with { $0.settingsCapability = true }
        let a = try AccountContext(id: "a", directory: URL.temporaryDirectory.appending(path: "courier-calset-a-\(UUID().uuidString)"),
                                   client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        let b = try AccountContext(id: "b", directory: URL.temporaryDirectory.appending(path: "courier-calset-b-\(UUID().uuidString)"),
                                   client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        var s = CalendarSettings.standard
        s.defaultLength = 60
        s.defaultCalendarHref = "/dav/calendars/me/home/"
        s.secondZone = "Europe/London"
        try await a.setCalendarSettings(s, sync: false)
        // A device that has a copy and finds none on the server seeds it.
        await a.syncCalendarSettingsFromServer()
        #expect(b.calendarSettings() == .standard)
        await b.syncCalendarSettingsFromServer()
        #expect(b.calendarSettings() == s)

        s.videoLink = "https://meet.example.test/alex"
        s.defaultAlertMinutes = 5
        try await b.setCalendarSettings(s, sync: false)
        await b.pushCalendarSettings(s)
        await a.syncCalendarSettingsFromServer()
        #expect(a.calendarSettings().videoLink == "https://meet.example.test/alex")
        #expect(a.calendarSettings().defaultAlertMinutes == 5)
        #expect(a.calendarSettings().defaultCalendarHref == "/dav/calendars/me/home/")
        s.defaultCalendarHref = nil
        try await b.setCalendarSettings(s, sync: false)
        await b.pushCalendarSettings(s)
        await a.syncCalendarSettingsFromServer()
        #expect(a.calendarSettings() == s)
        let serverAlert = server.with { $0.settings.values.first { $0.key == CalendarSettings.serverAlertMinutesKey }?.value }
        #expect(serverAlert == .number(5))
    }
}
