import Foundation
@testable import MailCore
import Testing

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

    @Test func wrapsAttributionsWithoutChangingTheOriginalLineEndings() throws {
        let own = "Café Friday? ☕️\r\nI can do three.\nSee you then."
        for separator in ["\r\n", "\r", "\n"] {
            let quote = ["", "", "On Fri, Dec 9,", "at 3 PM, Sam Lee", "<sam@example.org>", "wrote:", "",
                         "\t> Where?", " > How about Friday?", ">> Previous note", ""].joined(separator: separator)
            let split = try #require(QuotedHistory.split(own + quote))
            #expect(split.own == own)
            #expect(split.quote == quote)
        }
    }

    @Test func foldsLocalizedAttributionsOnlyTogetherWithTheirQuote() {
        for attribution in ["Le 9 déc., Sam a écrit\u{a0}:", "Em 9 de dez., Sam escreveu:",
                            "El vie, 9 dic, Sam escribió:", "Il giorno 9 dicembre Sam ha scritto:",
                            "Op 9 dec schreef Sam:", "2026年12月9日 Sam <sam@example.org> 写道："] {
            let reply = "OK.\n\n" + attribution
            #expect(QuotedHistory.split(reply + "\n> Lunch?")?.own == "OK.")
            #expect(QuotedHistory.split(reply + "\nUnquoted answer.") == nil)
        }
    }

    @Test func foldsOutlookHeaders() throws {
        let outlook = "Approved.\n\n________________________________\nFrom: Sam Lee <sam@example.com>\nSent: Tuesday, December 9, 2026 3:00 PM\nTo: Dana\nSubject: RE: Budget\n\nCan you approve?"
        #expect(QuotedHistory.split(outlook)?.own == "Approved.")
        let original = "Done.\n\n-----Original Message-----\nFrom: Sam\nSent: Tuesday\nSubject: Task\n\nPlease do it"
        #expect(QuotedHistory.split(original)?.own == "Done.")
    }

    @Test func requiresOutlookHeadersAndKeepsForwardedSubjects() {
        let german = "Ja.\n\n-----Ursprüngliche Nachricht-----\nVon: Sam\nGesendet: Freitag\nAn: Dana\nBetreff: AW: Mittagessen\nWo?"
        let french = "Oui.\n\nDe\u{a0}: Sam\nEnvoyé : mardi\nÀ : Dana\nObjet : RE: Déjeuner\nOù ?"
        #expect(QuotedHistory.split(german)?.own == "Ja.")
        #expect(QuotedHistory.split(french)?.own == "Oui.")
        #expect(QuotedHistory.split("FYI\n-----Original Message-----\nFROM: Sam\nDate: Monday\nSUBJECT:\tFwd: Plans\nBody") == nil)
        #expect(QuotedHistory.split("Draft\n-----Original Message-----\nHere’s my suggestion.") == nil)
        #expect(QuotedHistory.split("FYI\n-------- Mensaje reenviado --------\nDe: Sam\nFecha: Hoy\nAsunto: Reunión\n> Hola") == nil)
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

    @Test func numericComparisonsAndInlineOutlookAnswersAreContent() {
        #expect(QuotedHistory.split("Budget\n>= $500") == nil)
        #expect(QuotedHistory.split("Capacity\n> 200 seats") == nil)
        #expect(QuotedHistory.split("My notes\nFrom: Sam\nSent: Tue\nSubject: Dinner\n> When?\nAfter six.") == nil)
    }

    @Test func numericLinesNeedAnAttributionToFold() {
        let attribution = "On Dec 18, 2026 at 2:15\u{a0}PM, Sample Name wrote:"
        let address = "> 123 Example Street"
        let quoted = attribution + "\r\n" + address
        #expect(QuotedHistory.split("Thanks.\r\n\r\n" + quoted)?.own == "Thanks.")
        #expect(QuotedHistory.split(quoted + "\n> Sample Name") == nil)
        #expect(QuotedHistory.split("Capacity\n> 200 seats\n> Old footer")?.own == "Capacity\n> 200 seats")
        let inline = quoted + "\nPlease use the other address."
        #expect(QuotedHistory.split(inline + "\n> Sample Name")?.own == inline)
        #expect(QuotedHistory.split(inline) == nil)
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

    @Test func foldsTheAttributionOutsideTheQuoteIncludingLinksAndBreaks() {
        let own = "<div>Oui, à bientôt ☕️</div>"
        let apple = "<div>Le 9 déc.,<br><a href='mailto:sam@example.org'>Sam</a> a écrit&nbsp;:</div><br><blockquote type='cite'>Café ?</blockquote>"
        let gmail = "<div class='gmail_attr'>On Friday, Sam wrote:<br></div><blockquote class='gmail_quote'>Coffee?</blockquote>"
        let bare = "<p>On Friday, Sam wrote:</p><blockquote>Coffee?</blockquote>"
        for history in [apple, gmail, bare] {
            #expect(folded(own + history) == own)
            #expect(folded(history) == nil)
            #expect(folded(own + history + "<div>Another thought.</div>") == nil)
        }
    }

    @Test func foldsCommonReplyWrappers() {
        let own = "<p>Yes.</p>"
        for history in ["<div id='yahoo_quoted_123'><div>Lunch?</div></div>",
                        "<div class='moz-cite-prefix'>On Tue, Sam wrote:</div><blockquote type='cite'>Lunch?</blockquote>",
                        "<div class='protonmail_quote'>Lunch?</div>",
                        "<div id='divRplyFwdMsg'><b>Von:</b> Sam<br><b>Betreff:</b> AW: Mittagessen</div><div>Wo?</div>"] {
            #expect(folded(own + history) == own)
        }
    }

    @Test func foldsOutlookFromTheRuleAboveItsHeader() {
        let web = "<div>Approved.</div><div id=\"appendonsend\"></div><hr><div id=\"divRplyFwdMsg\"><b>From:</b> Sam<br><b>Subject:</b> RE: Budget</div><div>Can you approve?</div>"
        #expect(folded(web) == "<div>Approved.</div>")
        let noAppend = "<div>Approved.</div><hr style=\"display:inline-block\"><div id=\"divRplyFwdMsg\"><b>From:</b> Sam</div><div>Can you approve?</div>"
        #expect(folded(noAppend) == "<div>Approved.</div>")
        let desktop = "<p>Done.</p><div style=\"border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0in 0in 0in\"><p><b>From:</b> Sam<br><b>Sent:</b> Tuesday<br><b>Subject:</b> Task</p></div><p>Please do it</p>"
        #expect(folded(desktop) == "<p>Done.</p>")
        #expect(folded("<p>Quote</p><div style='border-top:solid #E1E1E1 1pt'>From: $499</div><div>Total $599</div>") == nil)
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

    @Test func keepsInlineAnswersInsideAGmailWrapper() {
        let start = "<div>My notes</div><div class='gmail_quote'><div class='gmail_attr'>On Tuesday, Sam wrote:</div>"
        let question = "<blockquote class='gmail_quote'>Lunch?</blockquote>"
        #expect(folded(start + "<p>Yes, please proceed.</p>" + question + "</div>") == nil)
        #expect(folded(start + question + "<div>Sure</div>" + question + "</div>") == nil)
        #expect(folded(start + question + "<img src='cid:answer'></div>") == nil)
        #expect(folded(start + question + "<br>&nbsp;</div>") == "<div>My notes</div>")
    }

    @Test func keepsForwardsMalformedQuotesAndUnrelatedDesignElements() {
        let lead = "<div>FYI</div>"
        for rest in ["<div>Begin forwarded message:</div><blockquote type='cite'>Please review.</blockquote>",
                     "<hr><div id='divRplyFwdMsg'><b>Von:</b> Sam<br><b>Betreff:</b> WG: Rechnung</div><p>Text</p>",
                     "<div style='border-top: solid #E1E1E1 1pt'><b>Order total</b> $9</div>",
                     "<div id='appendonsend'></div><div>My last line</div>",
                     "<blockquote type='cite'>Lunch?<div>Another thought.</div>",
                     "<blockquote type='cite'>Lunch?</blockquote><img src='cid:reply'>"] {
            #expect(folded(lead + rest) == nil)
        }
    }
}
