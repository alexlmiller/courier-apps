import Foundation
import Testing
@testable import MailCore

@Suite struct EmailTimesTests {
    let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return c
    }()

    func at(_ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        cal.date(from: DateComponents(year: 2026, month: m, day: d, hour: h, minute: min))!
    }

    /// Monday, Dec 7 2026, 5 PM.
    var now: Date { at(12, 7, 17) }

    @Test func timesFromTheMockConversation() {
        let messages = [
            EmailTimes.Message(text: "Could we catch up informally first? Any time this week after 2.", sent: at(12, 7, 14, 5), author: nil),
            EmailTimes.Message(text: "Happy to grab coffee before the formal call. Does Thursday at 3 work? Sightglass on 7th is close to my office. Otherwise Friday morning is open too.\n\nPriya",
                               sent: at(12, 7, 16, 40), author: "Priya"),
        ]
        let found = EmailTimes.find(messages, now: now, calendar: cal)
        #expect(found.map(\.start) == [at(12, 10, 15), at(12, 11, 9)])
        #expect(found[0].sentence == "Does Thursday at 3 work?")
        #expect(found[0].author == "Priya")
        #expect(found[0].part == nil)
        #expect(found[1].part == "morning")
        #expect(found[0].phrase == "dec 10 3pm")
    }

    @Test func phraseReadsBackToTheSameStart() {
        let start = at(12, 10, 15, 30)
        let phrase = EmailTimes.phrase(start, cal)
        #expect(phrase == "dec 10 3:30pm")
        let r = QuickAdd(now: now, calendar: cal).parse("Coffee \(phrase)")
        #expect(r.start == start)
    }

    @Test func anOfferedOpeningHasAClickableRangeAndRoundTripsAcrossNewYear() throws {
        let sent = at(12, 21, 16, 30)
        let text = "The studio has 1:45 available on the 6th. Want to rehearse?"
        let message = EmailTimes.Message(text: text, sent: sent, author: "Sam")
        let mentions = EmailTimes.mentions(message, now: sent, calendar: cal)
        #expect(mentions.count == 1)
        let hit = try #require(mentions.first)
        #expect((text as NSString).substring(with: hit.range) == "1:45 available on the 6th")
        #expect(hit.found.sentence == "The studio has 1:45 available on the 6th.")
        let expected = try #require(cal.date(from: DateComponents(year: 2027, month: 1, day: 6, hour: 13, minute: 45)))
        #expect(hit.found.start == expected)
        #expect(QuickAdd(now: sent, calendar: cal).parse("Appointment \(hit.found.phrase)").start == expected)
        #expect(EmailTimes.find([message], now: sent, calendar: cal) == [hit.found])
        #expect(EmailTimes.mentions(message, now: expected, calendar: cal).isEmpty)
    }

    @Test func inlineOffersKeepTheirOriginalUTF16OffsetsAndRepeatedTimes() {
        let one = "the 9th at 1:45\u{202f}AM"
        let two = "1:45 PM open on the\u{a0}9th"
        let three = "1:45 available\r\non the 9th"
        let text = "👋🏾 Here are some options.\r\n> Thursday at 3pm?\r\nHow about \(one) or \(two)? \(three).\r\n-- \r\nFriday at 3"
        let message = EmailTimes.Message(text: text, sent: now, author: nil)
        let hits = EmailTimes.mentions(message, now: now, calendar: cal)
        #expect(hits.map { (text as NSString).substring(with: $0.range) } == [one, two, three])
        #expect(hits.map(\.found.start) == [at(12, 9, 1, 45), at(12, 9, 13, 45), at(12, 9, 13, 45)])
        #expect(EmailTimes.find([message], now: now, calendar: cal).map(\.start) == [at(12, 9, 1, 45), at(12, 9, 13, 45)])
    }

    @Test func ordinalAndExplicitDatesUseTheMessageDate() {
        let sent = at(2, 27, 14)
        let message = EmailTimes.Message(text: "Tomorrow at noon or 9:30 on the 1st? March 3rd at 1 p.m. also works.",
                                         sent: sent, author: nil)
        let times = EmailTimes.find([message], now: at(2, 28, 13), calendar: cal)
        #expect(times.map(\.start) == [at(3, 1, 9, 30), at(3, 3, 13)])
    }

    @Test func aNamedDateTakesPriorityOverTheNextWeekdayOrMonth() {
        let message = EmailTimes.Message(text: "8am on Monday, January 11, 2027 or 1:45 on the 6th of February?",
                                         sent: now, author: nil)
        let hits = EmailTimes.mentions(message, now: now, calendar: cal)
        #expect(hits.map(\.found.phrase) == ["jan 11 2027 8am", "feb 6 2027 1:45pm"])
    }

    @Test func malformedOrUnrelatedNumbersAreNotAppointments() {
        for text in ["We have 3 available on the 6th.", "Available on the 9th.", "We have a 1:45.", "The 7th at 8am.",
                     "1:85 on the 9th", "25:45 on the 9th", "4pm on the 11st", "the 32nd at 3pm", "Feb 30 at noon",
                     "Thursday\n> at 2pm"] {
            let message = EmailTimes.Message(text: text, sent: now, author: nil)
            #expect(EmailTimes.mentions(message, now: now, calendar: cal).isEmpty, "\(text)")
        }
    }

    @Test func quotesSignaturesAndPastTimesAreSkipped() {
        let text = """
        Tomorrow at 10am works.

        On Mon, Dec 7, 2026 at 9:00 AM Sam wrote:
        > Friday at 4pm?
        """
        let signed = "See you then.\n-- \nSam Ortega · office hours Tuesday at 2pm"
        let old = "Does Monday at 9am work?"
        let found = EmailTimes.find([EmailTimes.Message(text: text, sent: at(12, 7, 12), author: "Sam"),
                                     EmailTimes.Message(text: signed, sent: at(12, 7, 13), author: "Sam"),
                                     EmailTimes.Message(text: old, sent: at(12, 6, 12), author: "Sam")], now: now, calendar: cal)
        #expect(found.map(\.start) == [at(12, 8, 10)])
    }

    @Test func aDayAloneIsNoTime() {
        let found = EmailTimes.find([EmailTimes.Message(text: "If tomorrow is too tight, I am also open Thursday at 3 or Friday morning.", sent: at(12, 7, 16), author: "Priya")],
                                    now: now, calendar: cal)
        #expect(found.map(\.start) == [at(12, 10, 15), at(12, 11, 9)])
    }

    @Test func timeFirstAndTonight() {
        let found = EmailTimes.find([EmailTimes.Message(text: "How about 11:30am on Wednesday? Or tonight at 7.", sent: at(12, 7, 16), author: "Lev")],
                                    now: now, calendar: cal)
        #expect(found.map(\.start) == [at(12, 9, 11, 30), at(12, 7, 19)])
    }

    @Test func aNamedZoneIsTheSameMomentHere() {
        let found = EmailTimes.find([EmailTimes.Message(text: "Works for me. Wednesday 18:00 UTC then.", sent: at(12, 7, 23), author: "Sam"),
                                     EmailTimes.Message(text: "Or 3pm ET on Thursday.", sent: at(12, 7, 22), author: "Sam")],
                                    now: now, calendar: cal)
        #expect(found.map(\.start) == [at(12, 9, 10), at(12, 10, 12)])
    }
}
