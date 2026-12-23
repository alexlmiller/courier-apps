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

    @Test func naturalRepeatingSchedulesAndGuardrails() {
        // Exact user phrasing ("Amit from 3p-4p on Thursdays") and plural weekday forms.
        for line in [
            "Amit from 3p-4p on Thursdays",
            "Amit 3p-4p on Thursdays",
            "Amit 3-4 on Thursdays",
            "Amit 3pm to 4pm Thursdays",
            "Amit 3pm-4pm repeating Thursdays",
            "Amit 3pm-4pm repeating every Thursday",
            "Amit 3pm-4pm repeats Thursday",
            "Amit 3pm-4pm repeats on Thu",
            "Amit 3pm-4pm recurring Thursdays",
            "Amit 3pm-4pm each Thursday",
            "Amit 3pm-4pm weekly on Thursday",
            "Amit 3pm-4pm weekly Thursdays",
            "Amit 3pm-4pm once a week on Thu",
            "Amit 3pm-4pm once per week on Thursdays",
        ] {
            let r = read(line)
            #expect(r.title == "Amit", "\(line)")
            #expect(r.recurrence == "FREQ=WEEKLY;BYDAY=TH", "\(line)")
            #expect(r.start == at(cal, 2026, 12, 10, 15) && r.end == at(cal, 2026, 12, 10, 16), "\(line)")
            #expect(!r.repeatNeedsEditor && r.problem == nil, "\(line)")
        }
        // Colonless range before repeat phrase.
        let colonlessRepeat = read("Gabe 240 to 330 on Thursdays")
        #expect(colonlessRepeat.title == "Gabe" && colonlessRepeat.recurrence == "FREQ=WEEKLY;BYDAY=TH")
        #expect(colonlessRepeat.start == at(cal, 2026, 12, 10, 14, 40) && colonlessRepeat.end == at(cal, 2026, 12, 10, 15, 30))

        // Multi-day weekly schedules: lists, Oxford commas, slash bundles, compact bundles, ranges, weekends/weekdays.
        for line in [
            "Gym on Mon and Wed 7am",
            "Gym on Mondays and Wednesdays 7am",
            "Gym Mondays & Wednesdays 7am",
            "Gym Mon/Wed 7am",
            "Gym M/W 7am",
            "Gym weekly on Mon and Wed 7am",
        ] {
            let r = read(line)
            #expect(r.title == "Gym" && r.recurrence == "FREQ=WEEKLY;BYDAY=MO,WE", "\(line)")
        }
        for line in [
            "Workout Mon, Wed, Fri 7am",
            "Workout on Mon, Wed, and Fri 7am",
            "Workout Mon/Wed/Fri 7am",
            "Workout M/W/F 7am",
            "Workout MWF 7am",
            "Workout on MWF 7am",
        ] {
            let r = read(line)
            #expect(r.title == "Workout" && r.recurrence == "FREQ=WEEKLY;BYDAY=MO,WE,FR", "\(line)")
        }
        for line in ["Class TTh 10am", "Class TuTh 10am", "Class T/Th 10am", "Class Tue/Thu 10am", "Class on Tue and Thu 10am"] {
            let r = read(line)
            #expect(r.title == "Class" && r.recurrence == "FREQ=WEEKLY;BYDAY=TU,TH", "\(line)")
        }
        for line in ["Standup on weekdays 9:30", "Standup every workday 9:30", "Standup every business day 9:30",
                     "Standup every Mon-Fri 9:30", "Standup every Mon through Fri 9:30", "Standup on M-F 9:30"] {
            let r = read(line)
            #expect(r.title == "Standup" && r.recurrence == "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR", "\(line)")
        }
        for line in ["Brunch weekends 10am", "Brunch on weekends 10am", "Brunch every weekend 10am"] {
            let r = read(line)
            #expect(r.title == "Brunch" && r.recurrence == "FREQ=WEEKLY;BYDAY=SA,SU", "\(line)")
            #expect(AccountContext.repeatWords(r.recurrence!) == "every weekend")
        }
        #expect(read("Sprint every Tue-Thu 10am").recurrence == "FREQ=WEEKLY;BYDAY=TU,WE,TH")

        // Biweekly, intervals (numbers, word numbers, ordinals), quarterly, bimonthly, semiannually, once a/per.
        for line in [
            "1:1 biweekly on Thursdays 2pm",
            "1:1 bi-weekly Thursdays 2pm",
            "1:1 fortnightly Thu 2pm",
            "1:1 every other week on Thu 2pm",
            "1:1 every 2nd week on Thu 2pm",
            "1:1 every two weeks on Thursdays 2pm",
            "1:1 once every 2 weeks on Thu 2pm",
        ] {
            let r = read(line)
            #expect(r.title == "1:1" && r.recurrence == "FREQ=WEEKLY;INTERVAL=2;BYDAY=TH", "\(line)")
            #expect(r.start == at(cal, 2026, 12, 10, 14), "\(line)")
        }
        #expect(read("Water plants every other day 8am").recurrence == "FREQ=DAILY;INTERVAL=2")
        #expect(read("Water plants every 3rd day 8am").recurrence == "FREQ=DAILY;INTERVAL=3")
        #expect(read("Water plants every three days 8am").recurrence == "FREQ=DAILY;INTERVAL=3")
        #expect(read("Check-in every single day 9am").recurrence == "FREQ=DAILY")
        #expect(read("Check-in once a day 9am").recurrence == "FREQ=DAILY")
        #expect(read("Sync bimonthly 10am").recurrence == "FREQ=MONTHLY;INTERVAL=2")
        #expect(read("Sync bi-monthly on the 15th").recurrence == "FREQ=MONTHLY;INTERVAL=2;BYMONTHDAY=15")
        #expect(read("Board quarterly 10am").recurrence == "FREQ=MONTHLY;INTERVAL=3")
        #expect(read("Board every quarter on the 1st 10am").recurrence == "FREQ=MONTHLY;INTERVAL=3;BYMONTHDAY=1")
        #expect(read("Audit semiannually 10am").recurrence == "FREQ=MONTHLY;INTERVAL=6")
        #expect(read("Audit every 2 quarters 10am").recurrence == "FREQ=MONTHLY;INTERVAL=6")

        // Monthly patterns: "of every month", "every 15th", last day, nth weekday.
        for line in ["Rent on the 1st of every month", "Rent 1st of each month", "Rent every 1st", "Rent every 1st of the month", "Rent once a month on the 1st"] {
            let r = read(line)
            #expect(r.title == "Rent" && r.recurrence == "FREQ=MONTHLY;BYMONTHDAY=1" && r.start == at(cal, 2027, 1, 1), "\(line)")
        }
        for line in ["Payroll on the last day of every month", "Payroll last day of each month", "Payroll monthly on the last day", "Payroll every last day of the month"] {
            let r = read(line)
            #expect(r.title == "Payroll" && r.recurrence == "FREQ=MONTHLY;BYMONTHDAY=-1" && r.start == at(cal, 2026, 12, 31), "\(line)")
        }
        for line in ["Club 3rd Thursday of every month 7pm", "Club on the third Thu of each month 7pm", "Club every 3rd thu of the month 7pm"] {
            let r = read(line)
            #expect(r.title == "Club" && r.recurrence == "FREQ=MONTHLY;BYDAY=3TH" && r.start == at(cal, 2026, 12, 17, 19), "\(line)")
        }
        let lastFri = read("Happy hour last Friday of every month 5pm")
        #expect(lastFri.title == "Happy hour" && lastFri.recurrence == "FREQ=MONTHLY;BYDAY=-1FR" && lastFri.start == at(cal, 2026, 12, 25, 17))

        // Yearly patterns with month/day or nth weekday of month.
        let july4 = read("Fireworks every July 4")
        #expect(july4.title == "Fireworks" && july4.recurrence == "FREQ=YEARLY;BYMONTH=7;BYMONTHDAY=4" && july4.start == at(cal, 2027, 7, 4))
        let xmas = read("Party annually on Dec 25 6pm")
        #expect(xmas.title == "Party" && xmas.recurrence == "FREQ=YEARLY;BYMONTH=12;BYMONTHDAY=25" && xmas.start == at(cal, 2026, 12, 25, 18))
        let thx = read("Thanksgiving every 4th Thursday of November")
        #expect(thx.title == "Thanksgiving" && thx.recurrence == "FREQ=YEARLY;BYMONTH=11;BYDAY=4TH" && thx.start == at(cal, 2027, 11, 25))
        let memorial = read("BBQ yearly on the last Monday of May")
        #expect(memorial.title == "BBQ" && memorial.recurrence == "FREQ=YEARLY;BYMONTH=5;BYDAY=-1MO" && memorial.start == at(cal, 2027, 5, 31))

        // Start dates ("starting ..."), end conditions ("through", "ending", "until fri", "6x", "for 6 sessions").
        let starting = read("Amit from 3p-4p on Thursdays starting dec 17")
        #expect(starting.title == "Amit" && starting.recurrence == "FREQ=WEEKLY;BYDAY=TH" && starting.start == at(cal, 2026, 12, 17, 15))
        let through = read("Amit 3pm on Thursdays through dec 31")
        #expect(through.title == "Amit" && through.recurrence == "FREQ=WEEKLY;BYDAY=TH;UNTIL=20270101T075959Z")
        let untilFri = read("Sprint daily 9am until fri")
        #expect(untilFri.title == "Sprint" && untilFri.recurrence == "FREQ=DAILY;UNTIL=20261212T075959Z")
        let sessions = read("Coaching on Thursdays 2pm for 6 sessions")
        #expect(sessions.title == "Coaching" && sessions.recurrence == "FREQ=WEEKLY;BYDAY=TH;COUNT=6")
        let countX = read("Coaching on Thursdays 2pm 6x")
        #expect(countX.title == "Coaching" && countX.recurrence == "FREQ=WEEKLY;BYDAY=TH;COUNT=6")

        // Guardrails: singular weekday & standard singular abbreviations stay non-repeating; normal words stay in title.
        for singular in ["Amit 3p-4p on Thursday", "Amit 3p-4p thurs", "Amit 3p-4p tues", "Amit 3p-4p weds"] {
            let r = read(singular)
            #expect(r.recurrence == nil && !r.repeatNeedsEditor && r.title == "Amit", "\(singular)")
        }
        let repeatWordTitle = read("Repeat blood test fri 2pm")
        #expect(repeatWordTitle.title == "Repeat blood test" && repeatWordTitle.recurrence == nil && !repeatWordTitle.repeatNeedsEditor)
        let eachWordTitle = read("Each person brings snacks fri 2pm")
        #expect(eachWordTitle.title == "Each person brings snacks" && eachWordTitle.recurrence == nil && !eachWordTitle.repeatNeedsEditor)
        let startingTitle = read("Starting the rollout tomorrow 10am")
        #expect(startingTitle.title == "Starting the rollout" && startingTitle.start == at(cal, 2026, 12, 8, 10))
    }

    @Test func meetingLinksBecomeLocation() {
        // Bare Zoom / Meet / Teams / Webex / FaceTime / Whereby / Jitsi URLs become location (place) like places.
        let zoomURL = "https://us02web.zoom.us/j/81234567890?pwd=AbCdEf123_x-y"
        let r = read("Amit from 3p-4p on Thursdays \(zoomURL)")
        #expect(r.title == "Amit")
        #expect(r.recurrence == "FREQ=WEEKLY;BYDAY=TH")
        #expect(r.place == zoomURL, "preserves exact case of query passcode")
        #expect(r.videoLink == zoomURL)
        #expect(words(r, .place) == [zoomURL])
        let fields = EventFields(r)
        #expect(fields?.location == zoomURL && fields?.url == nil)
        #expect(MeetingLink.serviceKind(in: fields?.location) == .zoom)

        // Prepositions, optional service word, wrapped punctuation, and schemeless links.
        for (line, expected) in [
            ("Sync fri 2pm at https://meet.google.com/abc-defg-hij", "https://meet.google.com/abc-defg-hij"),
            ("Sync fri 2pm @ https://meet.google.com/abc-defg-hij", "https://meet.google.com/abc-defg-hij"),
            ("Sync fri 2pm on https://meet.google.com/abc-defg-hij", "https://meet.google.com/abc-defg-hij"),
            ("Sync fri 2pm via https://meet.google.com/abc-defg-hij", "https://meet.google.com/abc-defg-hij"),
            ("Sync fri 2pm on zoom https://us02web.zoom.us/j/123456789", "https://us02web.zoom.us/j/123456789"),
            ("Sync fri 2pm zoom https://us02web.zoom.us/j/123456789", "https://us02web.zoom.us/j/123456789"),
            ("Sync fri 2pm meet.google.com/abc-defg-hij", "https://meet.google.com/abc-defg-hij"),
            ("Sync fri 2pm us02web.zoom.us/j/123456789?pwd=AbC", "https://us02web.zoom.us/j/123456789?pwd=AbC"),
            ("Sync fri 2pm <https://acme.webex.com/meet/alex>,", "https://acme.webex.com/meet/alex"),
            ("Sync fri 2pm (https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc)", "https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc"),
            ("Sync fri 2pm https://facetime.apple.com/join#v=1&p=abc", "https://facetime.apple.com/join#v=1&p=abc"),
            ("Sync fri 2pm https://whereby.com/courier-room", "https://whereby.com/courier-room"),
            ("Sync fri 2pm https://meet.jit.si/CourierStandup", "https://meet.jit.si/CourierStandup"),
            ("https://meet.google.com/abc-defg-hij Sync fri 2pm", "https://meet.google.com/abc-defg-hij"),
        ] {
            let parsed = read(line)
            #expect(parsed.title == "Sync", "\(line)")
            #expect(parsed.place == expected, "\(line)")
            #expect(parsed.tokens.contains { $0.kind == .place }, "\(line)")
        }

        // Works cleanly with guests ("with Priya" stops before the URL).
        let withGuest = read("Coffee with Priya https://meet.google.com/abc-defg-hij thu 3pm")
        #expect(withGuest.title == "Coffee with Priya")
        #expect(withGuest.guests.map(\.chosen?.email) == ["priya@example.com"])
        #expect(withGuest.place == "https://meet.google.com/abc-defg-hij")

        // When BOTH a physical place and a meeting link are typed (in either order), combine them in Location for Google Calendar compatibility.
        for line in ["Review in Room 4 \(zoomURL) fri 2pm", "Review \(zoomURL) in Room 4 fri 2pm"] {
            let both = read(line)
            #expect(both.title == "Review", "\(line)")
            #expect(both.place == "Room 4 · \(zoomURL)", "\(line)")
            #expect(both.videoLink == zoomURL, "\(line)")
            let ef = EventFields(both)
            #expect(ef?.location == "Room 4 · \(zoomURL)" && ef?.url == nil, "\(line)")
            #expect(MeetingLink.serviceKind(in: ef?.location) == .zoom, "\(line)")
        }

        // Pasted meeting link overrides a saved settings.videoLink instead of attaching a second personal room.
        let pWithVideo = QuickAdd(now: now, calendar: cal, settings: QuickAdd.Settings(videoLink: "https://zoom.us/j/personal"))
        let pastedOverSettings = pWithVideo.parse("Sync fri 2pm zoom https://meet.google.com/abc-defg-hij")
        #expect(pastedOverSettings.place == "https://meet.google.com/abc-defg-hij" && pastedOverSettings.videoLink == "https://meet.google.com/abc-defg-hij")
        #expect(EventFields(pastedOverSettings)?.location == "https://meet.google.com/abc-defg-hij" && EventFields(pastedOverSettings)?.url == nil)
        #expect(MeetingLink.serviceKind(in: pastedOverSettings.place) == .meet)

        // Restoring a meeting-link token puts it back in the title.
        let p = parser()
        let parsed = p.parse("Sync fri 2pm at https://meet.google.com/abc-defg-hij")
        let tok = parsed.tokens.first { $0.kind == .place }!
        let restored = p.restoring(tok, in: parsed)
        #expect(restored.place == nil && restored.title == "Sync at https://meet.google.com/abc-defg-hij")

        // Guardrails: non-meeting URLs, insecure http://, and bare meeting domains without a room stay in the title.
        let docLink = read("Review https://example.com/spec fri 2pm")
        #expect(docLink.place == nil && docLink.title == "Review https://example.com/spec")
        let bareDomain = read("Check zoom.us pricing fri 2pm")
        #expect(bareDomain.place == nil && bareDomain.title == "Check zoom.us pricing")
        let bareRoot = read("Check https://meet.google.com/ fri 2pm")
        #expect(bareRoot.place == nil && bareRoot.title == "Check https://meet.google.com/")
        let insecure = read("Sync http://zoom.us/j/123456789 fri 2pm")
        #expect(insecure.place == nil && insecure.title == "Sync http://zoom.us/j/123456789")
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
