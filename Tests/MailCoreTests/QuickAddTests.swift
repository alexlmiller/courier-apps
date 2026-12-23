import Foundation
import Testing
@testable import MailCore

private func zoned(_ id: String) -> Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: id)!
    return c
}

private func at(_ cal: Calendar, _ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
    cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
}

@Suite struct QuickAddTests {
    let cal = zoned("America/Los_Angeles")
    /// Monday, Dec 7 2026, 10:00 in Los Angeles.
    var now: Date { at(cal, 2026, 12, 7, 10) }
    static let people = [QuickAdd.Contact(name: "Priya Shah", email: "priya@example.com"), QuickAdd.Contact(name: "Sam Lee", email: "sam@example.com"),
                         QuickAdd.Contact(name: "Dana Kim", email: "dana@example.com")]
    static let twoPriyas = people + [QuickAdd.Contact(name: "Priya Rao", email: "rao@example.com")]

    func parser(_ contacts: [QuickAdd.Contact] = people) -> QuickAdd {
        let settings = QuickAdd.Settings(defaultLength: 1800, wordLengths: ["lunch": 3600, "coffee": 2700, "call": 1800])
        return QuickAdd(now: now, calendar: cal, settings: settings) { text in
            let t = text.lowercased()
            return contacts.filter { c in c.email == t || (c.name ?? "").lowercased() == t || (c.name ?? "").lowercased().hasPrefix(t + " ") }
        }
    }

    func read(_ s: String, _ contacts: [QuickAdd.Contact] = people) -> QuickAdd.Result { parser(contacts).parse(s) }

    func words(_ r: QuickAdd.Result, _ kind: QuickAdd.Kind) -> [String] { r.tokens.filter { $0.kind == kind }.map { String(r.text[$0.range]) } }

    @Test func todayIsAMonday() { #expect(cal.component(.weekday, from: now) == 2) }

    /// A range dragged on the day panel opens quick add with a line that reads back as that range, title typed after.
    @Test func aDraggedRangeReadsBackWithTheTitleAfterIt() {
        for (start, end) in [(at(cal, 2026, 12, 8, 13, 15), at(cal, 2026, 12, 8, 14, 30)), (at(cal, 2026, 12, 9, 0), at(cal, 2026, 12, 9, 0, 15)),
                             (at(cal, 2026, 12, 9, 12), at(cal, 2026, 12, 9, 15))] {
            let line = QuickAdd.phrase(start: start, end: end, calendar: cal)
            let r = read(line + " Planning")
            #expect(r.title == "Planning", "\(line)")
            #expect(r.start == start && r.end == end, "\(line)")
        }
        #expect(QuickAdd.phrase(start: at(cal, 2026, 12, 8, 13, 15), end: at(cal, 2026, 12, 8, 14, 30), calendar: cal) == "dec 8 1:15pm 75m")
    }

    @Test func aDrawnSlotKeepsItsExactDatesUntilEdited() {
        let p = parser()
        for (start, minutes) in [(at(cal, 2026, 12, 5, 10), 75), (at(cal, 2027, 1, 5, 23, 45), 15),
                                 (at(cal, 2026, 12, 8, 8), 810)] {
            let end = start.addingTimeInterval(TimeInterval(minutes * 60))
            let slot = start..<end
            let words = QuickAdd.phrase(start: start, end: end, calendar: cal)
            for title in ["", "Lunch", "Call"] {
                let r = p.parse(words + " " + title, drawnRange: slot)
                #expect(r.start == start && r.end == end && r.problem == nil)
                #expect(r.title == title && !r.isAllDay)
            }
            let changed = p.parse("tomorrow 2pm 45m Planning", drawnRange: slot)
            #expect(changed.start == at(cal, 2026, 12, 8, 14))
            #expect(changed.end == at(cal, 2026, 12, 8, 14, 45))
        }
    }

    // MARK: The spec's examples

    @Test func coffeeWithPriya() {
        let r = read("Coffee with Priya thu 3pm 45m at Sightglass")
        #expect(r.title == "Coffee with Priya")
        #expect(r.start == at(cal, 2026, 12, 10, 15) && r.end == at(cal, 2026, 12, 10, 15, 45) && !r.isAllDay && r.problem == nil)
        #expect(r.place == "Sightglass" && r.guests.map(\.chosen?.email) == ["priya@example.com"])
        #expect(r.tokens.map(\.kind) == [.guest, .day, .time, .length, .place])
        #expect(words(r, .day) == ["thu"] && words(r, .time) == ["3pm"] && words(r, .length) == ["45m"] && words(r, .place) == ["at Sightglass"] && words(r, .guest) == ["Priya"])
    }

    @Test func lunchWithSam() {
        let r = read("Lunch with Sam fri 1pm")
        #expect(r.title == "Lunch with Sam" && r.start == at(cal, 2026, 12, 11, 13) && r.end == at(cal, 2026, 12, 11, 14), "lunch is an hour by its word length")
        #expect(r.guests.first?.chosen?.email == "sam@example.com")
    }

    @Test func standup() {
        let r = read("Standup every weekday 9:30 15m /work")
        #expect(r.title == "Standup" && r.calendar == "work")
        #expect(r.recurrence == "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR")
        #expect(r.start == at(cal, 2026, 12, 8, 9, 30) && r.end == at(cal, 2026, 12, 8, 9, 45), "today's 9:30 has passed: the next weekday")
        #expect(words(r, .repeat) == ["every weekday"] && words(r, .calendar) == ["/work"])
    }

    @Test func dentist() {
        let r = read("Dentist dec 14 2pm")
        #expect(r.title == "Dentist" && r.start == at(cal, 2026, 12, 14, 14) && r.end == at(cal, 2026, 12, 14, 14, 30))
        #expect(words(r, .day) == ["dec 14"])
    }

    @Test func callWithDana() {
        let r = read("call with Dana tomorrow 10 zoom")
        #expect(r.title == "call with Dana", "the first word stays the title, though it is a video word")
        #expect(r.video == "zoom" && r.start == at(cal, 2026, 12, 8, 10) && r.end == at(cal, 2026, 12, 8, 10, 30))
        #expect(r.guests.first?.chosen?.email == "dana@example.com")
    }

    @Test func pastDateIsRefused() {
        let r = read("Dentist nov 14 2pm")
        #expect(r.problem == .past(nextYear: at(cal, 2027, 11, 14, 14)) && r.start == at(cal, 2026, 11, 14, 14) && r.end == at(cal, 2026, 11, 14, 14, 30), "flagged as past with next year offered, while start/end stay populated for editors")
        #expect(EventFields(r) == nil, "QuickAdd still refuses to create a past event directly")
        #expect(read("Review today 9am").problem == .past(nextYear: nil))
        #expect(read("Review yesterday").problem == .past(nextYear: nil))
        #expect(read("Review jan 5 2026 3pm").problem == .past(nextYear: nil), "a typed year is never moved")
    }

    @Test func allDay() {
        let r = read("Offsite dec 14")
        #expect(r.isAllDay && r.start == at(cal, 2026, 12, 14) && r.end == at(cal, 2026, 12, 15) && r.title == "Offsite")
        let multi = read("Conference dec 14 3d")
        #expect(multi.isAllDay && multi.end == at(cal, 2026, 12, 17), "a length in days spans days")
        let bare = read("Read the book")
        #expect(bare.isAllDay && bare.start == at(cal, 2026, 12, 7) && bare.title == "Read the book" && bare.tokens.isEmpty, "no day, no time: today, all day")
        #expect(read("Holiday today").isAllDay && read("Holiday today").problem == nil, "today all day has not passed")
    }

    @Test func trailingYearAppliesToTheWholeDateRange() throws {
        let r = read("SF? from feb 11 to feb 14 2027")
        #expect(r.title == "SF?")
        #expect(r.isAllDay && r.timeZone == nil && r.problem == nil)
        #expect(r.start == at(cal, 2027, 2, 11))
        #expect(r.end == at(cal, 2027, 2, 15))
        #expect(words(r, .day) == ["from feb 11 to feb 14 2027"])
        let token = try #require(r.tokens.first)
        #expect(parser().restoring(token, in: r).title == r.text)
    }

    @Test func allDayRangeForms() {
        for dates in ["February 11th through 14th, 2027", "Feb 11–14 2027", "11 Feb 2027 to 14 Feb",
                      "2/11 to 2/14/2027", "2/11 to 2/14 2027", "Feb 11 2027 4d"] {
            let r = read("Offsite " + dates + " /work alert 1d")
            #expect(r.title == "Offsite" && r.calendar == "work" && r.alert == 86400, "\(dates)")
            #expect(r.isAllDay && r.problem == nil && r.start == at(cal, 2027, 2, 11) && r.end == at(cal, 2027, 2, 15), "\(dates)")
        }
        let meeting = read("Review Feb 11 2027 from 3 to 4")
        #expect(meeting.start == at(cal, 2027, 2, 11, 15) && meeting.end == at(cal, 2027, 2, 11, 16))
        #expect(meeting.title == "Review" && !meeting.isAllDay)
        let morning = read("Review Dec 8 – 9 am")
        #expect(morning.title == "Review" && morning.start == at(cal, 2026, 12, 8, 9) && !morning.isAllDay)
    }

    @Test func rangeUsesCalendarDays() {
        for dates in ["Dec 30 to Jan 2 2027", "Dec 30 2026 through Jan 2", "Dec 30 to Jan 2"] {
            let r = read("Break " + dates)
            #expect(r.start == at(cal, 2026, 12, 30) && r.end == at(cal, 2027, 1, 3))
        }
        let dst = read("Trip March 13–15 2027")
        #expect(dst.start == at(cal, 2027, 3, 13) && dst.end == at(cal, 2027, 3, 16))
        let leap = read("Trip Feb 29 to Mar 1 2028")
        #expect(leap.start == at(cal, 2028, 2, 29) && leap.end == at(cal, 2028, 3, 2))
        let one = read("Trip Feb 11 to Feb 11 2027")
        #expect(one.start == at(cal, 2027, 2, 11) && one.end == at(cal, 2027, 2, 12))
    }

    @Test func invalidRangeDoesNotCreateAPartialEvent() {
        #expect(read("Trip Feb 11 to Feb 14 2026").problem == .past(nextYear: nil))
        for dates in ["Feb 11 to Feb 29 2027", "Dec 14–32", "from Dec 14 to Dec 32"] {
            let r = read("Trip " + dates)
            #expect(r.problem == .unreadable && EventFields(r) == nil, "\(dates)")
        }
        for dates in ["Feb 14 to Feb 11 2027", "Dec 31 2027 to Jan 2 2027", "Feb 11–14 2027 3pm", "Feb 11–14 2027 2d"] {
            let r = read("Trip " + dates)
            #expect(r.problem == .badDateRange && EventFields(r) == nil, "\(dates)")
        }
    }

    // MARK: Grammar rows

    @Test func days() {
        func start(_ s: String) -> Date? { read(s).start }
        #expect(start("X today 3pm") == at(cal, 2026, 12, 7, 15) && start("X tomorrow 3pm") == at(cal, 2026, 12, 8, 15))
        #expect(start("X fri 3pm") == at(cal, 2026, 12, 11, 15) && start("X mon 3pm") == at(cal, 2026, 12, 14, 15), "a weekday is its next occurrence, never today")
        #expect(start("X next tue 3pm") == at(cal, 2026, 12, 15, 15))
        #expect(start("X 12/12 3pm") == at(cal, 2026, 12, 12, 15) && start("X on dec 12 3pm") == at(cal, 2026, 12, 12, 15) && start("X 12 dec 3pm") == at(cal, 2026, 12, 12, 15))
        #expect(start("X in 3 days 1pm") == at(cal, 2026, 12, 10, 13))
        #expect(read("X feb 30 3pm").problem == .unreadable)
    }

    @Test func times() {
        func span(_ s: String) -> (Date?, Date?) { let r = read(s); return (r.start, r.end) }
        #expect(span("X fri 15:00") == (at(cal, 2026, 12, 11, 15), at(cal, 2026, 12, 11, 15, 30)))
        #expect(span("X fri noon") == (at(cal, 2026, 12, 11, 12), at(cal, 2026, 12, 11, 12, 30)))
        #expect(span("X fri 10-10:30") == (at(cal, 2026, 12, 11, 10), at(cal, 2026, 12, 11, 10, 30)))
        #expect(span("X fri 3 to 4") == (at(cal, 2026, 12, 11, 15), at(cal, 2026, 12, 11, 16)))
        #expect(span("X fri at 2") == (at(cal, 2026, 12, 11, 14), at(cal, 2026, 12, 11, 14, 30)), "an hour without am/pm: 1–6 is the afternoon")
        #expect(span("X fri 9") == (at(cal, 2026, 12, 11, 9), at(cal, 2026, 12, 11, 9, 30)), "7–11 the morning")
        #expect(read("X 3pm").start == at(cal, 2026, 12, 7, 15) && read("X 9am").start == at(cal, 2026, 12, 8, 9), "a time alone: today, or tomorrow once passed")
        #expect(read("Read 2 docs").isAllDay && read("Read 2 docs").title == "Read 2 docs", "a bare number away from a day is title text")
        #expect(read("Call in 2 hours").start == now.addingTimeInterval(7200))
    }

    @Test func colonlessTimesAndGuards() {
        // Exact user phrasing and common range/single-time variations without colons.
        for line in ["Gabe from 240 to 330 on 12/31", "Gabe 240 to 330 on 12/31", "Gabe 240-330 on 12/31",
                     "Gabe 12/31 240 to 330", "Gabe 12/31 240-330", "Gabe 240 to 330pm on 12/31",
                     "Gabe 240pm to 330 on 12/31", "Gabe 240 pm to 330 on 12/31", "Gabe 240-330pm on 12/31",
                     "Gabe from 240 to 3:30 on 12/31"] {
            let r = read(line)
            #expect(r.title == "Gabe", "\(line)")
            #expect(r.start == at(cal, 2026, 12, 31, 14, 40) && r.end == at(cal, 2026, 12, 31, 15, 30), "\(line)")
            #expect(!r.isAllDay && r.problem == nil, "\(line)")
        }
        // Single colonless times, AM/PM crossover, 24-hour/military notation, and evening bias.
        #expect(read("Gabe 12/31 240").start == at(cal, 2026, 12, 31, 14, 40))
        #expect(read("Gabe 240pm").start == at(cal, 2026, 12, 7, 14, 40))
        #expect(read("Gabe 240 pm").start == at(cal, 2026, 12, 7, 14, 40))
        #expect(read("Gabe at 240").start == at(cal, 2026, 12, 7, 14, 40))
        let noonCross = read("Gabe 1130 to 130 on 12/31")
        #expect(noonCross.start == at(cal, 2026, 12, 31, 11, 30) && noonCross.end == at(cal, 2026, 12, 31, 13, 30))
        let morning = read("Gabe 930 to 1030 on 12/31")
        #expect(morning.start == at(cal, 2026, 12, 31, 9, 30) && morning.end == at(cal, 2026, 12, 31, 10, 30))
        let military = read("Gabe from 1430 to 1530 on 12/31")
        #expect(military.start == at(cal, 2026, 12, 31, 14, 30) && military.end == at(cal, 2026, 12, 31, 15, 30))
        let leadingZeroAM = read("Gabe from 0130 to 0230 on 12/31")
        #expect(leadingZeroAM.start == at(cal, 2026, 12, 31, 1, 30) && leadingZeroAM.end == at(cal, 2026, 12, 31, 2, 30))
        let tonight = read("Gabe tonight 830")
        #expect(tonight.start == at(cal, 2026, 12, 7, 20, 30) && tonight.title == "Gabe")

        // Guardrails: years, bare numbers in titles, street addresses, and durations must not misparse as times.
        let yearAfterSlash = read("Offsite 12/31 2026")
        #expect(yearAfterSlash.isAllDay && yearAfterSlash.start == at(cal, 2026, 12, 31) && yearAfterSlash.title == "Offsite")
        let yearRange = read("Taxes from 2025 to 2026")
        #expect(yearRange.isAllDay && yearRange.title == "Taxes from 2025 to 2026")
        let flight = read("Flight 330 fri 2pm")
        #expect(flight.title == "Flight 330" && flight.start == at(cal, 2026, 12, 11, 14))
        #expect(read("Order 1430").isAllDay && read("Order 1430").title == "Order 1430")
        #expect(read("Pages 240-330").isAllDay && read("Pages 240-330").title == "Pages 240-330")
        #expect(read("Read 2 to 3 chapters").isAllDay && read("Read 2 to 3 chapters").title == "Read 2 to 3 chapters")
        let mainSt = read("Dinner at 330 Main St fri 7pm")
        #expect(mainSt.place == "330 Main St" && mainSt.start == at(cal, 2026, 12, 11, 19) && mainSt.title == "Dinner")
        let marketAve = read("Meet at 1230 West Market Ave fri 2pm")
        #expect(marketAve.place == "1230 West Market Ave" && marketAve.start == at(cal, 2026, 12, 11, 14) && marketAve.title == "Meet")
        let broadway = read("Coffee at 420 Broadway fri 10am")
        #expect(broadway.place == "420 Broadway" && broadway.start == at(cal, 2026, 12, 11, 10) && broadway.title == "Coffee")
        let duration = read("Meeting tomorrow 120 min")
        #expect(duration.isAllDay && duration.start == at(cal, 2026, 12, 8) && duration.title == "Meeting")
    }

    @Test func lengths() {
        #expect(read("X fri 3pm 1.5h").end == at(cal, 2026, 12, 11, 16, 30))
        #expect(read("X fri 3pm for 2 hours").end == at(cal, 2026, 12, 11, 17))
        #expect(read("Coffee fri 3pm").end == at(cal, 2026, 12, 11, 15, 45), "word length")
        #expect(read("Coffee fri 3pm 20m").end == at(cal, 2026, 12, 11, 15, 20), "a typed length beats the word")
        #expect(read("X fri 3pm 13h").problem == .badLength)
    }

    @Test func zones() {
        let ny = zoned("America/New_York"), london = zoned("Europe/London")
        let et = read("Call tomorrow 3pm ET")
        #expect(et.timeZone?.identifier == "America/New_York" && et.start == at(ny, 2026, 12, 8, 15) && words(et, .zone) == ["ET"])
        let lon = read("Sync 9am london")
        #expect(lon.timeZone?.identifier == "Europe/London" && lon.start == at(london, 2026, 12, 8, 9), "9am in London has passed: tomorrow there")
        #expect(read("Sync fri 10am new york").start == at(ny, 2026, 12, 11, 10))
        #expect(read("Trip to london fri").timeZone == nil, "a city away from a time is not a zone")
    }

    @Test func places() {
        #expect(read("Lunch fri 1pm @ Tartine").place == "Tartine")
        #expect(read("Lunch fri 1pm @Tartine").place == "Tartine")
        let room = read("Review in Room 4 fri 2pm")
        #expect(room.place == "Room 4" && room.title == "Review" && room.start == at(cal, 2026, 12, 11, 14))
        let atTime = read("Review fri at 4")
        #expect(atTime.place == nil && atTime.start == at(cal, 2026, 12, 11, 16) && atTime.title == "Review", "\"at\" before a time is the time")
        #expect(read("Dinner at Nopa with Sam fri 7pm").place == "Nopa")
    }

    @Test func guests() {
        let r = read("Plan w/ Sam and Dana fri 2pm")
        #expect(r.guests.map(\.chosen?.email) == ["sam@example.com", "dana@example.com"] && r.title == "Plan w/ Sam and Dana")
        let mail = read("Plan with lee@example.com fri 2pm")
        #expect(mail.guests.map(\.chosen?.email) == ["lee@example.com"] && mail.title == "Plan", "an address is a guest and leaves the title")
        let full = read("Coffee with Priya Shah fri 2pm")
        #expect(full.guests.first?.typed == "Priya Shah" && full.title == "Coffee with Priya Shah")
        #expect(read("Meet with the team fri 2pm").guests.isEmpty, "no contact: title text")
    }

    @Test func ambiguousGuest() {
        let p = parser(Self.twoPriyas)
        let r = p.parse("Coffee with Priya thu 3pm")
        #expect(r.guests.count == 1 && r.guests[0].isAmbiguous && r.guests[0].candidates.map(\.email) == ["priya@example.com", "rao@example.com"], "Which Priya? Most written-to first")
        let guest = r.tokens.first { $0.kind == .guest }!
        let kept = p.restoring(guest, in: r)
        #expect(kept.guests.isEmpty && kept.title == "Coffee with Priya" && kept.start == r.start, "keep it in the title, invite no one")
    }

    @Test func repeats() {
        let other = read("1:1 every other thu 2pm")
        #expect(other.recurrence == "FREQ=WEEKLY;INTERVAL=2;BYDAY=TH" && other.start == at(cal, 2026, 12, 10, 14))
        let rent = read("Rent monthly on the 1st")
        #expect(rent.recurrence == "FREQ=MONTHLY;BYMONTHDAY=1" && rent.isAllDay && rent.start == at(cal, 2027, 1, 1) && rent.title == "Rent")
        let gym = read("Gym every mon and wed 7am until june")
        #expect(gym.start == at(cal, 2026, 12, 9, 7), "Monday's 7am has passed: Wednesday")
        #expect(gym.recurrence == "FREQ=WEEKLY;BYDAY=MO,WE;UNTIL=20270601T065959Z", "until june: through May 31, in UTC")
        #expect(read("Club every 3rd thu 7pm").recurrence == "FREQ=MONTHLY;BYDAY=3TH" && read("Club every 3rd thu 7pm").start == at(cal, 2026, 12, 17, 19))
        #expect(read("Pills daily 9am 10 times").recurrence == "FREQ=DAILY;COUNT=10")
        #expect(read("Review every 2 weeks fri 3pm").recurrence == "FREQ=WEEKLY;INTERVAL=2")
        let allDayUntil = read("Bins every tue until dec 22")
        #expect(allDayUntil.recurrence == "FREQ=WEEKLY;BYDAY=TU;UNTIL=20261222" && allDayUntil.start == at(cal, 2026, 12, 8))
        let odd = read("Club every fortnightish 7pm")
        #expect(odd.repeatNeedsEditor && odd.recurrence == nil && odd.title == "Club", "an unreadable repeat opens the editor's Repeat field")
    }

    @Test func videoCalendarAlert() {
        let r = read("Sync fri 2pm meet /family alert 30m")
        #expect(r.video == "meet" && r.calendar == "family" && r.alert == 1800 && r.title == "Sync")
        #expect(read("Flight sat 9am remind 1d").alert == 86400)
        #expect(read("Zoom with Priya fri 2pm").video == nil && read("Zoom with Priya fri 2pm").title == "Zoom with Priya")
    }

    @Test func restoringATokenMakesItTitleText() {
        let p = parser()
        let r = p.parse("Meet at Sightglass fri 3pm")
        let place = r.tokens.first { $0.kind == .place }!
        let back = p.restoring(place, in: r)
        #expect(back.place == nil && back.title == "Meet at Sightglass" && back.start == at(cal, 2026, 12, 11, 15) && back.keptAsTitle.count == 2)
        let day = back.tokens.first { $0.kind == .day }!
        let noDay = p.restoring(day, in: back)
        #expect(noDay.title == "Meet at Sightglass fri" && noDay.start == at(cal, 2026, 12, 7, 15), "the time alone: today")
    }

    @Test func goToAnyDate() {
        let p = parser()
        #expect(p.day("dec 25") == at(cal, 2026, 12, 25))
        #expect(p.day("next fri") == at(cal, 2026, 12, 18))
        #expect(p.day("in 3 weeks") == at(cal, 2026, 12, 28))
        #expect(p.day("mar 2027") == at(cal, 2027, 3, 1))
        #expect(p.day("march") == at(cal, 2027, 3, 1), "a month alone half a year back is the coming one")
        #expect(p.day("lorem") == nil)
    }
}

extension QuickAddTests {
    /// The work app's `TimeText` tests, ported.
    @Suite struct PortedTimeText {
        let cal = zoned("America/Los_Angeles")

        @Test func eventSlots() {
            func on(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0, year: Int = 2026) -> Date { at(cal, year, month, day, hour, minute) }
            let now = on(11, 24, 13, 53)   // Tuesday
            func slot(_ s: String) -> (Date, Date)? { try? TimeText.slot(s, now: now, calendar: cal).get() }
            func problem(_ s: String) -> TimeText.Problem? { if case let .failure(p) = TimeText.slot(s, now: now, calendar: cal) { return p }; return nil }
            func starts(_ s: String, _ d: Date, minutes: Double = 30) -> Bool { slot(s).map { $0.0 == d && $0.1.timeIntervalSince($0.0) == minutes * 60 } ?? false }
            #expect(starts("next tue 2pm", on(12, 1, 14)) && starts("next tuesday 2pm", on(12, 1, 14)) && starts("tuesday 4pm", on(12, 1, 16)) && starts("tue 2pm", on(12, 1, 14)),
                    "a weekday is its next occurrence after today, abbreviated or not, with or without \"next\"")
            #expect(starts("next fri 10am", on(12, 4, 10)) && starts("fri 10am", on(11, 27, 10)) && starts("next mon 9am", on(11, 30, 9)), "\"next friday\" said on Tuesday is next week's")
            #expect(starts("12am", on(11, 25, 0)) && starts("9am", on(11, 25, 9)) && starts("noon", on(11, 25, 12)) && starts("2pm", on(11, 24, 14)), "a time alone is today, or tomorrow once it has passed")
            #expect(problem("yesterday 3pm") == .past && problem("nov 20 2pm") == .past && problem("nov 3 2pm") == .past && problem("today 1pm") == .past, "a date that has passed is refused, not moved")
            #expect(problem("jan 5 10am") == .past, "a past date without a year is refused, never moved to next year")
            #expect(starts("jan 5 2027 10am", on(1, 5, 10, year: 2027)) && starts("12/3 9am", on(12, 3, 9)) && starts("Tuesday, December 1 at 3:00 PM", on(12, 1, 15)) && starts("3 dec 9am", on(12, 3, 9)), "dates")
            #expect(problem("tomorrow 3pm-2pm") == .badLength && problem("tomorrow 3pm for 0m") == .badLength && problem("tomorrow 3pm 13h") == .badLength, "end before start and zero length are refused")
            #expect(starts("tomorrow 3pm 1h30m", on(11, 25, 15), minutes: 90) && starts("tomorrow 3pm 45m", on(11, 25, 15), minutes: 45) && starts("dec 3 9am for 1h", on(12, 3, 9), minutes: 60)
                    && starts("tomorrow 3pm for 1 hour 15 min", on(11, 25, 15), minutes: 75), "lengths add up")
            #expect(problem("monday") == .needsTime && problem("tomorrow") == .needsTime && problem("next week") == .needsTime && problem("45m") == .needsTime, "a day without a time asks for one")
            #expect(starts("wed 2-3", on(11, 25, 14), minutes: 60) && starts("fri 10-10:30", on(11, 27, 10)) && starts("wed 2-3pm", on(11, 25, 14), minutes: 60)
                    && starts("thu 11-1", on(11, 26, 11), minutes: 120) && starts("thu 10am to 11:30am", on(11, 26, 10), minutes: 90)
                    && starts("from 240 to 330 on 12/31", on(12, 31, 14, 40), minutes: 50)
                    && starts("thu 930-1030", on(11, 26, 9, 30), minutes: 60), "time ranges")
            #expect(slot("in 2 hours").map { $0.0 == now.addingTimeInterval(7200) } == true && slot("asdf") == nil && problem("asdf") == .unreadable, "in 2 hours; nonsense is not a time")
            let ny = zoned("America/New_York")
            let tomorrowET = ny.date(bySettingHour: 15, minute: 0, second: 0, of: ny.date(byAdding: .day, value: 1, to: ny.startOfDay(for: now))!)!
            #expect(slot("tomorrow 3pm ET")?.0 == tomorrowET, "a named time zone")
            #expect(TimeText.slotProblem("nov 20 2pm", now: now, calendar: cal) == "That time has passed" && TimeText.slotProblem("tomorrow", now: now, calendar: cal) == "Add a time, like 3pm"
                    && TimeText.slotProblem("tomorrow 3pm", now: now, calendar: cal) == nil, "the reason is shown")
        }

        @Test func reminders() {
            let morning = at(cal, 2026, 11, 24, 10)
            func on(_ month: Int, _ day: Int, _ hour: Int) -> Date { at(cal, 2026, month, day, hour) }
            func remind(_ s: String) -> Date? { TimeText.reminder(s, now: morning, calendar: cal) }
            #expect(remind("nov 20") == nil && remind("nov 24") == nil && remind("0m") == nil && remind("yesterday") == nil, "never a time that has passed")
            #expect(remind("thu 9") == on(11, 26, 9) && remind("sat 10") == on(11, 28, 10) && remind("fri") == on(11, 27, 8) && remind("tue") == on(12, 1, 8), "<weekday> <n> is a time; a day alone is 8 AM")
            #expect(remind("1 hour") == morning.addingTimeInterval(3600) && remind("2 hours") == morning.addingTimeInterval(7200) && remind("1.5h") == morning.addingTimeInterval(5400)
                    && remind("in 90 min") == morning.addingTimeInterval(5400), "hours, minutes, decimals")
            #expect(remind("noon") == on(11, 24, 12) && remind("eod") == on(11, 24, 17) && remind("next week") == on(11, 30, 8) && remind("in 3 days") == on(11, 27, 8) && remind("dec 3") == on(12, 3, 8),
                    "noon, eod, next week")
            #expect(TimeText.reminder("tomorrow 3pm", now: on(12, 10, 9), calendar: cal) == on(12, 11, 15), "evaluated against the `now` it is given")
            #expect(remind("1999999999999999999w") == nil && remind("99999999999999999999999999d") == nil && remind(String(repeating: "9", count: 400) + "h") == nil, "huge numbers are refused, no crash")
        }

        @Test func editorFields() {
            let cal = zoned("America/Denver"), now = at(cal, 2026, 11, 28, 15)   // a Saturday
            func day(_ s: String) -> Date? { TimeText.day(s, now: now, calendar: cal) }
            #expect(day("tomorrow") == at(cal, 2026, 11, 29) && day("yesterday") == at(cal, 2026, 11, 27) && day("mon") == at(cal, 2026, 11, 30) && day("dec 3") == at(cal, 2026, 12, 3)
                    && day("12/3/2027") == at(cal, 2027, 12, 3) && day("Mon, Nov 30, 2026") == at(cal, 2026, 11, 30) && day("nov 2") == at(cal, 2026, 11, 2) && day("jan 5") == at(cal, 2027, 1, 5),
                    "words, a date, what the field shows; a past day as typed, January means the coming one")
            #expect(day("3pm") == nil && day("lorem") == nil, "a time or words that aren't a day are not one")
            #expect(TimeText.time("3pm").map { $0 == (15, 0) } == true && TimeText.time("15:30").map { $0 == (15, 30) } == true && TimeText.time("10:00 AM").map { $0 == (10, 0) } == true
                    && TimeText.time("9").map { $0 == (9, 0) } == true && TimeText.time("2").map { $0 == (14, 0) } == true && TimeText.time("noon").map { $0 == (12, 0) } == true
                    && TimeText.time("240").map { $0 == (14, 40) } == true && TimeText.time("330").map { $0 == (15, 30) } == true
                    && TimeText.time("930").map { $0 == (9, 30) } == true && TimeText.time("1045").map { $0 == (10, 45) } == true
                    && TimeText.time("1430").map { $0 == (14, 30) } == true && TimeText.time("0130").map { $0 == (1, 30) } == true
                    && TimeText.time("930am").map { $0 == (9, 30) } == true && TimeText.time("240pm").map { $0 == (14, 40) } == true
                    && TimeText.time("2026") == nil && TimeText.time("260") == nil && TimeText.time("045") == nil
                    && TimeText.time("2400") == nil && TimeText.time("1330pm") == nil
                    && TimeText.time("tomorrow") == nil && TimeText.time("3pm mt") == nil, "3pm, 15:30, colonless times, what the field shows, an hour alone as everywhere; no day, no zone")
        }
    }
}
