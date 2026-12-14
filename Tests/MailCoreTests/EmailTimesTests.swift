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
