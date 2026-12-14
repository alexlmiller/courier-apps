import Foundation
@testable import MailCore
@testable import MailUI
import Testing

/// A conversation shows each message's own words, its quoted history folded under `•••` (design.md "Reading").
struct QuotedHistoryTests {
    // MARK: Plain text

    @Test func foldsAReplyQuoteUnderOnWrote() throws {
        let body = "Sounds good, see you then.\n\nDana\n\nOn Tue, Dec 9, 2026 at 3:00 PM Sam Lee <sam@example.com> wrote:\n> Lunch Friday?\n>\n> Sam\n"
        let split = try #require(QuotedHistory.split(body))
        #expect(split.own == "Sounds good, see you then.\n\nDana")
        #expect(split.own + split.quote == body)
    }

    @Test func foldsAWrappedAttributionAndTranslations() throws {
        let wrapped = "Yes.\n\nOn Tue, Dec 9, 2026 at 3:00 PM Sam Lee <\nsam@example.com> wrote:\n> Lunch?"
        #expect(QuotedHistory.split(wrapped)?.own == "Yes.")
        let german = "Ja.\n\nAm Di., 9. Dez. 2026 um 15:00 Uhr schrieb Sam <sam@example.com>:\n> Mittag?"
        #expect(QuotedHistory.split(german)?.own == "Ja.")
    }

    @Test func foldsOutlookHeaders() throws {
        let outlook = "Approved.\n\n________________________________\nFrom: Sam Lee <sam@example.com>\nSent: Tuesday, December 9, 2026 3:00 PM\nTo: Dana\nSubject: RE: Budget\n\nCan you approve?"
        #expect(QuotedHistory.split(outlook)?.own == "Approved.")
        let original = "Done.\n\n-----Original Message-----\nFrom: Sam\nSent: Tuesday\nSubject: Task\n\nPlease do it"
        #expect(QuotedHistory.split(original)?.own == "Done.")
    }

    @Test func aForwardIsNewContent() {
        let gmail = "FYI, see below.\n\n---------- Forwarded message ---------\nFrom: Sam <sam@example.com>\nDate: Tue, Dec 9, 2026\nSubject: Contract\n\nHere it is.\n\nOn Mon wrote:\n> old"
        #expect(QuotedHistory.split(gmail) == nil)
        #expect(QuotedHistory.split("See below\n\nBegin forwarded message:\n\nFrom: Sam\nSubject: Hi\n\nHello") == nil)
        let outlookForward = "FYI\n\nFrom: Sam <sam@example.com>\nSent: Tuesday\nTo: Dana\nSubject: FW: Contract\n\nHere it is."
        #expect(QuotedHistory.split(outlookForward) == nil)
    }

    @Test func aReplyToAForwardFoldsTheForward() throws {
        // The forward is history now: it came in an earlier message of the conversation.
        let body = "Thanks, I'll read it.\n\nOn Tue, Dec 9, 2026 Dana <d@example.com> wrote:\n> FYI\n> ---------- Forwarded message ---------\n> Here it is."
        #expect(try #require(QuotedHistory.split(body)).own == "Thanks, I'll read it.")
    }

    @Test func inlineAnswersKeepTheirQuotes() throws {
        let inline = "On Tue Sam wrote:\n> Lunch Friday?\nYes.\n> Where?\nThe usual.\n\n> Sam\n> (sent from phone)"
        let split = try #require(QuotedHistory.split(inline))
        #expect(split.own == "On Tue Sam wrote:\n> Lunch Friday?\nYes.\n> Where?\nThe usual.")
        #expect(QuotedHistory.split("On Tue Sam wrote:\n> Lunch Friday?\nYes.") == nil)
    }

    @Test func nothingFoldsWithoutOwnWords() {
        #expect(QuotedHistory.split("On Tue Sam wrote:\n> Lunch Friday?") == nil)
        #expect(QuotedHistory.split("Plain message with no quote.") == nil)
        // A sign-off that ends with "wrote:" and nothing under it is text.
        #expect(QuotedHistory.split("Hi\n\nOn reflection, here is what I wrote:") == nil)
    }

    // MARK: HTML

    private func folded(_ html: String) -> String? { QuotedHistory.fold(html) }

    @Test func foldsGmailQuote() {
        let html = "<div dir=\"ltr\">Sounds good.</div><br><div class=\"gmail_quote\"><div dir=\"ltr\" class=\"gmail_attr\">On Tue, Sam wrote:<br></div><blockquote class=\"gmail_quote\">Lunch?</blockquote></div>"
        #expect(folded(html) == "<div dir=\"ltr\">Sounds good.</div><br>")
    }

    @Test func foldsAppleMailQuote() {
        let html = "<html><body><div>Yes.</div><div><br><blockquote type=\"cite\"><div>On Dec 9, 2026, at 3:00 PM, Sam wrote:</div><br><div>Lunch?</div></blockquote></div></body></html>"
        #expect(folded(html) == "<html><body><div>Yes.</div><div><br>")
    }

    @Test func foldsOutlookFromTheRuleAboveItsHeader() {
        let web = "<div>Approved.</div><div id=\"appendonsend\"></div><hr><div id=\"divRplyFwdMsg\"><b>From:</b> Sam<br><b>Subject:</b> RE: Budget</div><div>Can you approve?</div>"
        #expect(folded(web) == "<div>Approved.</div>")
        let noAppend = "<div>Approved.</div><hr style=\"display:inline-block\"><div id=\"divRplyFwdMsg\"><b>From:</b> Sam</div><div>Can you approve?</div>"
        #expect(folded(noAppend) == "<div>Approved.</div>")
        let desktop = "<p>Done.</p><div style=\"border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in\"><p><b>From:</b> Sam</p></div><p>Please do it</p>"
        #expect(folded(desktop) == "<p>Done.</p>")
    }

    @Test func htmlForwardsAndInlineAnswersStayWhole() {
        let gmailForward = "<div>FYI</div><div class=\"gmail_quote\"><div class=\"gmail_attr\">---------- Forwarded message ---------<br>From: Sam<br>Subject: Contract</div><div>Here it is.</div></div>"
        #expect(folded(gmailForward) == nil)
        let appleForward = "<div>FYI</div><div><br><blockquote type=\"cite\"><div>Begin forwarded message:</div><div>From: Sam</div></blockquote></div>"
        #expect(folded(appleForward) == nil)
        let outlookForward = "<div>FYI</div><div id=\"divRplyFwdMsg\"><b>From:</b> Sam<br><b>Sent:</b> Tuesday<br><b>Subject:</b> FW: Contract</div><div>Here it is.</div>"
        #expect(folded(outlookForward) == nil)
        // Answers between the quotes: those quotes are context. A last quote with nothing after it still folds.
        let inline = "<blockquote type=\"cite\">Lunch?</blockquote><div>Yes.</div><blockquote type=\"cite\">Where?</blockquote><div>The usual.</div><blockquote type=\"cite\">Sam</blockquote>"
        #expect(folded(inline) == "<blockquote type=\"cite\">Lunch?</blockquote><div>Yes.</div><blockquote type=\"cite\">Where?</blockquote><div>The usual.</div>")
        // Only a quote: nothing of its own to show instead.
        #expect(folded("<div class=\"gmail_quote\">On Tue, Sam wrote: Lunch?</div>") == nil)
        #expect(folded("<p>No quote here.</p><blockquote>A plain blockquote is the sender's own.</blockquote>") == nil)
    }

    @Test func nestedQuotesEndWithTheirOuterElement() {
        let html = "<div>Yes.</div><div class=\"gmail_quote\">On Tue wrote:<div class=\"gmail_quote\">On Mon wrote:<div>Old</div></div><div>Middle</div></div>"
        #expect(folded(html) == "<div>Yes.</div>")
    }

    @Test func foldUsesTheHTMLWhenThereIsSome() throws {
        let body = MessageBody(text: "Yes.\n\nOn Tue Sam wrote:\n> Lunch?", html: "<div>Yes.</div><blockquote type=\"cite\">Lunch?</blockquote>")
        let fold = try #require(QuoteFolds.make(body))
        #expect(fold.html == "<div>Yes.</div>")
        #expect(fold.text == "Yes.")
        #expect(QuoteFolds.make(MessageBody(text: "Yes.\n\nOn Tue Sam wrote:\n> Lunch?", html: "<div>Yes.</div>")) == nil)
        #expect(QuoteFolds.make(MessageBody(text: "Yes.\n\nOn Tue Sam wrote:\n> Lunch?", html: nil))?.text == "Yes.")
    }
}
