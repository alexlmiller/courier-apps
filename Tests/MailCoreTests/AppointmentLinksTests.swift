import Foundation
@testable import MailCore
@testable import MailUI
import Testing
import WebKit

@MainActor struct AppointmentLinksTests {
    private let calendar = Calendar.current
    private var sent: Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 16))! }

    @Test func inlineTimeOpensOnlyThatAppointment() throws {
        let message = EmailTimes.Message(text: "Tuesday at 9am or 1:45 available on the 6th?", sent: sent, author: nil)
        let mentions = EmailTimes.mentions(message, now: sent)
        try #require(mentions.count == 2)
        let title = "Schedule /work with guest@example.com tomorrow"
        let (source, _) = AccountModel.appointmentSource(subject: "Re: " + title, messageId: "selected@example.test",
                                                    checked: (mentions[1].found, "free", true))
        #expect(source.found.count == 1)
        var draft = QuickAddState(text: try #require(source.literalTitle) + " " + source.found[0].phrase + " /team personal")
        draft.source = source
        draft.read(QuickAdd(now: sent, calendarNames: ["Team One", "Team - Personal"]))
        let event = try #require(draft.event)
        #expect(event.summary == title)
        #expect(event.start == calendar.date(from: DateComponents(year: 2027, month: 1, day: 6, hour: 13, minute: 45)))
        #expect(!event.allDay)
        #expect(event.guests.isEmpty)
        #expect(event.emailLink == "selected@example.test")
        #expect(draft.result?.calendar == "team personal")
    }

    private func read(_ expression: String, in view: WKWebView) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            view.evaluateJavaScript(expression, in: nil, in: MailWebView.Coordinator.world) { result in
                continuation.resume(with: result.map { $0 as? [String] ?? [] })
            }
        }
    }

    @Test func localWebKitLinksKeepTextFormattingAndExistingTargets() async throws {
        let html = """
            <p>🌊 <b>1:45</b>&nbsp;available on the 6th. Or Friday at 9am?</p>
            <a href="courier-appointment:forged">Wednesday at 2pm</a>
            <a href="https://example.invalid/">Thursday at 4pm</a>
            <blockquote>Saturday at 8am</blockquote><span hidden>Sunday at 11am</span>
            """
        let documents = [MailDocument.html(html, mode: .none, original: false),
                         MailDocument.text("🌊 1:45 available on the 6th. Or Friday at 9am?\n> Saturday at 8am")]
        for (i, doc) in documents.enumerated() {
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 310, height: 560), configuration: MailWebView.configuration(.none))
            view.loadHTMLString(doc, baseURL: nil)
            for _ in 0..<400 where view.isLoading { try await Task.sleep(for: .milliseconds(15)) }
            let before = try await read("[document.body.textContent]", in: view)
            let links = AppointmentLinks()
            links.decorate(view, sent: sent, now: sent)
            let expression = "Array.from(document.querySelectorAll('a[aria-label]'), a => a.href)"
            var hrefs: [String] = []
            for _ in 0..<200 {
                hrefs = try await read(expression, in: view)
                if !hrefs.isEmpty { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(try await read("[document.body.textContent]", in: view) == before)
            #expect(links.target(URL(string: "courier-appointment:forged")!) == nil)
            if i == 0 {
                #expect(try await read("Array.from(document.querySelectorAll('a:not([aria-label])'), a => a.href)", in: view)
                        == ["courier-appointment:forged", "https://example.invalid/"])
                #expect(try await read("Array.from(document.querySelectorAll('b a'), a => a.textContent)", in: view) == ["1:45"])
            }
            try #require(Set(hrefs).count == 2)
            let target = try #require(URL(string: hrefs[0]))
            #expect(links.target(target)?.start == calendar.date(from: DateComponents(year: 2027, month: 1, day: 6, hour: 13, minute: 45)))
            #expect(links.target(URL(string: hrefs.last!)!)?.start == calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 9)))
            #expect(AppointmentLinks().target(target) == nil)
        }
    }
}
