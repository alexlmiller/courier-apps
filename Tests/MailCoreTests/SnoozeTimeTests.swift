import Foundation
import MailUI
import Testing

/// Snooze's presets (design.md "Snooze").
@Suite struct SnoozeTimeTests {
    var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return c
    }

    func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int = 0) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    @Test func aWeekdayMorningOffersAllFour() {
        let now = date(2026, 12, 9, 10, 20)   // Wednesday
        #expect(SnoozeTime.shown(now: now, calendar: cal) == SnoozeTime.allCases)
        #expect(SnoozeTime.laterToday.date(after: now, calendar: cal) == date(2026, 12, 9, 13))
        #expect(SnoozeTime.tomorrow.date(after: now, calendar: cal) == date(2026, 12, 10, 8))
        #expect(SnoozeTime.weekend.date(after: now, calendar: cal) == date(2026, 12, 12, 8))
        #expect(SnoozeTime.nextWeek.date(after: now, calendar: cal) == date(2026, 12, 14, 8))
    }

    @Test func eveningsAndWeekendsDropWhatHasPassed() {
        let evening = date(2026, 12, 9, 19)
        #expect(!SnoozeTime.shown(now: evening, calendar: cal).contains(.laterToday))
        let sunday = date(2026, 12, 13, 9)
        #expect(SnoozeTime.shown(now: sunday, calendar: cal) == [.laterToday, .tomorrow, .nextWeek])
        #expect(SnoozeTime.nextWeek.date(after: sunday, calendar: cal) == date(2026, 12, 14, 8))
        // Next Week on a Monday is the Monday after.
        #expect(SnoozeTime.nextWeek.date(after: date(2026, 12, 14, 9), calendar: cal) == date(2026, 12, 21, 8))
    }
}

/// Calendar times follow the system's 12- or 24-hour clock.
@Suite struct ClockStyleTests {
    @Test func twelveAndTwentyFourHour() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let d = cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 14, minute: 30))!
        #expect(CalendarText.short(d, cal, twentyFour: false) == "2:30")
        #expect(CalendarText.short(d, cal, twentyFour: true) == "14:30")
        #expect(CalendarText.clock(d, cal, twentyFour: true) == "14:30")
        #expect(CalendarText.hour(12, twentyFour: false) == "Noon")
        #expect(CalendarText.hour(9, twentyFour: true) == "09:00")
    }
}
