import Foundation
import Testing
@testable import MailCore

struct ICalImportTests {
    private func calendar(_ fields: String) -> Data {
        Data("BEGIN:VCALENDAR\nBEGIN:VEVENT\n\(fields)\nEND:VEVENT\nEND:VCALENDAR\n".utf8)
    }

    @Test func anInvitationBecomesAnInertCopy() throws {
        let input = """
            \u{FEFF}BEGIN:VCALENDAR
            VERSION:2.0
            METHOD:REQUEST
            BEGIN:VEVENT
            UID:meeting-123
            DTSTART;TZID="Eastern Standard Time":20261201T090000
            DURATION:PT1H30M
            SUMMARY:Planning\\, part 2
            LOCATION:Room 3\\; north wing
            DESCRIPTION:One\\nSecond li
             ne
            URL:https://meet.example.test/abc
            ORGANIZER:mailto:host@example.test
            ATTENDEE:mailto:guest@example.test
            LINK;LINKREL=related:mid:private@example.test
            ATTACH:file:///example.txt
            BEGIN:VALARM
            ACTION:EMAIL
            ATTENDEE:mailto:other@example.test
            TRIGGER:-PT10M
            SUMMARY:Nested
            END:VALARM
            END:VEVENT
            END:VCALENDAR
            """
        let files = try ICalImport.parse(Data(input.replacingOccurrences(of: "\n", with: "\r\n").utf8))
        let event = try #require(files.first)
        #expect(files.count == 1)
        #expect(event.summary == "Planning, part 2")
        #expect(event.location == "Room 3; north wing")
        #expect(event.notes == "One\nSecond line")
        #expect(event.url == "https://meet.example.test/abc")
        #expect(event.timeZone?.identifier == "America/New_York")
        #expect(event.start == Date(timeIntervalSince1970: 1_796_133_600))
        #expect(event.end.timeIntervalSince(event.start) == 5400)
        #expect(event.alerts == [] && event.guests.isEmpty && event.emailLink == nil)
    }

    @Test func datesUseTheDeviceZoneAndExclusiveEnds() throws {
        let input = calendar("""
            DTSTART;VALUE=DATE:20261224
            DTEND;VALUE=DATE:20261226
            END:VEVENT
            BEGIN:VEVENT
            DTSTART;VALUE=DATE:20261227
            END:VEVENT
            BEGIN:VEVENT
            DTSTART:20261201T091500
            URL:file:///private/sample
            """)
        let events = try ICalImport.parse(input)
        try #require(events.count == 3)
        #expect(events[0].allDay && events[0].timeZone == nil)
        #expect(ICalWrite.day(events[0].start, .current) == "20261224")
        #expect(ICalWrite.day(events[0].end, .current) == "20261226")
        #expect(ICalWrite.day(events[1].end, .current) == "20261228")
        #expect(ICalWrite.wall(events[2].start, .current) == "20261201T091500")
        #expect(ICalWrite.wall(events[2].end, .current) == "20261201T094500")
        #expect(events[2].url == nil)
    }

    @Test func keepsSimpleSeriesAndUsesCalendarDaysAcrossDaylightSaving() throws {
        let input = calendar("""
            DTSTART;TZID=America/New_York:20260307T090000
            DURATION:P1D
            RRULE:FREQ=WEEKLY;BYDAY=SA;COUNT=4
            """)
        let e = try #require(try ICalImport.parse(input).first)
        #expect(e.end.timeIntervalSince(e.start) == 23 * 3600)
        #expect(e.recurrence == "FREQ=WEEKLY;BYDAY=SA;COUNT=4")
    }

    @Test func customZonesCanRepresentOneInstantButCannotBeLostOnARepeatingEvent() throws {
        let input = """
            BEGIN:VCALENDAR
            BEGIN:VTIMEZONE
            TZID:Office Clock
            BEGIN:STANDARD
            DTSTART:19700101T000000
            TZOFFSETFROM:+0500
            TZOFFSETTO:+0500
            END:STANDARD
            END:VTIMEZONE
            BEGIN:VEVENT
            DTSTART;TZID=Office Clock:20261201T190000
            END:VEVENT
            END:VCALENDAR
            """
        let event = try #require(try ICalImport.parse(Data(input.utf8)).first)
        #expect(event.start == Date(timeIntervalSince1970: 1_796_133_600))
        #expect(event.timeZone?.secondsFromGMT() == 0)
        let repeating = input.replacingOccurrences(of: "END:VEVENT", with: "RRULE:FREQ=WEEKLY\nEND:VEVENT")
        #expect(throws: ICalImport.Failure.recurrence) { try ICalImport.parse(Data(repeating.utf8)) }
    }

    @Test func rejectsPartialFilesAndSchedulingMessages() {
        let file = calendar("UID:one\nDTSTART:20261201T090000Z")
        for input in [
            Data(), Data([0xFF]), file + file, Data("BEGIN:VCALENDAR\nEND:VCALENDAR\n".utf8),
            Data("BEGIN:VCALENDAR\nMETHOD:CANCEL\nBEGIN:VEVENT\nDTSTART:20261201T090000Z\nEND:VEVENT\nEND:VCALENDAR".utf8),
            calendar("DTSTART:20261201T090000Z\nSTATUS:CANCELLED"),
            calendar("DTSTART:20261201T090000Z\nEND:VEVENT\nBEGIN:VEVENT\nSUMMARY:No start"),
            calendar("DTSTART:20261201T090000Z\nBEGIN:VALARM"),
            calendar("DTSTART:20261201T090000Z\nSUMMARY:Hi\rATTENDEE:mailto:other@example.test"),
            calendar("DTSTART:20261201T090000Z\nEXDATE:20261202T090000Z"),
            calendar("DTSTART:20261201T090000Z\nRECURRENCE-ID:20261202T090000Z"),
            calendar("DTSTART:20261201T090000Z\nRRULE:FREQ=SECONDLY"),
            calendar("DTSTART:20261201T090000Z\nRRULE:FREQ=DAILY;COUNT=3;COUNT=4"),
            calendar("DTSTART:20261201T090000Z\nRRULE:FREQ=WEEKLY;BYDAY=1MO"),
            calendar("DTSTART:20261201T090000Z\nRRULE:FREQ=YEARLY;BYMONTH=2;BYMONTHDAY=30"),
            calendar("DTSTART;VALUE=DATE:20261201\nRRULE:FREQ=DAILY;UNTIL=20270230"),
        ] {
            #expect(throws: ICalImport.Failure.self) { try ICalImport.parse(input) }
        }
    }

    @Test func invalidDatesNeverTurnIntoDifferentEvents() {
        for bad in [
            "DTSTART:20260230", "DTSTART:20261201T250000Z", "DTSTART;TZID=Nowhere/Test:20260101T100000",
            "DTSTART:20260101T100000Z\nDTEND:garbage", "DTSTART:20260101T100000Z\nDTEND:20260101T090000Z",
            "DTSTART:20260101\nDTEND:20260101T120000Z", "DTSTART:20260101\nDURATION:PT2H",
            "DTSTART:20260101\nDURATION:P999999999999D", "DTSTART:20260101\nDTSTART:20260102",
            "DTSTART:20260101\nDTEND:20260102\nDURATION:P1D",
        ] {
            #expect(throws: ICalImport.Failure.self) { try ICalImport.parse(calendar(bad)) }
        }
    }

    @Test func fileAndBatchLimits() {
        let events = String(repeating: "BEGIN:VEVENT\nDTSTART:20261201\nEND:VEVENT\n", count: ICalImport.maxEvents + 1)
        let input = Data("BEGIN:VCALENDAR\n\(events)END:VCALENDAR".utf8)
        #expect(throws: ICalImport.Failure.tooMany) { try ICalImport.parse(input) }
        #expect(throws: ICalImport.Failure.tooLarge) { try ICalImport.parse(Data(count: ICalImport.maxBytes + 1)) }
    }
}
