import Foundation
@testable import MailCore
@testable import MailUI
import Testing

struct ReadingBodyTests {
    private func text(_ value: String) -> ReadingBody {
        ReadingBody(MessageBody(text: value, html: nil), foldsQuote: true)
    }

    private func html(_ value: String) -> ReadingBody {
        ReadingBody(MessageBody(text: "Preview", html: value), foldsQuote: true)
    }

    @Test func plainSignatureAndQuotedHistoryOpenTogether() {
        let reply = "Oui, ça marche 👋\r\n\r\nMerci,\nRenée"
        let signature = "\r\n\r\n-- \r\nRenée L.\r\n+1 555 0100"
        let quote = "\r\n\r\nOn Tue, Sam wrote:\n> Lunch tomorrow?"
        let source = reply + signature + quote
        let reading = text(source)
        #expect(reading.hasFoldedContent)
        #expect(reading.visible(expanded: false) == reply)
        #expect(reading.visible(expanded: true).utf8.elementsEqual(source.utf8))
    }

    @Test func courierReplyFoldsAcrossNumericLinesAndNestedSignatures() throws {
        let reply = "Yes, sounds good 👋"
        let draft = reply + "\n\nOn Dec 18, 2026 at 2:15\u{202F}PM, Sample Name wrote:\n"
            + "> Do you have time?\n> 1:45 on the 6th works here.\n> \n> -- \n> Sample Name\n"
            + "> 123 Example Street\n> Example City\n> \n> On Dec 17, Another Person wrote:\n"
            + "> > Earlier message\n> > -- \n> > Another Person\n"
        let parts = MessageParts.make(body: draft, format: nil, links: nil, includeHTML: true)
        let rich = try #require(parts.html)
        let reading = html(rich)
        #expect(reading.visible(expanded: false) == "<div dir=\"ltr\" style=\"white-space:pre-wrap\">\(reply)</div>")
        #expect(reading.visible(expanded: true).utf8.elementsEqual(rich.utf8))
        for separator in ["\n", "\r\n", "\r"] {
            let source = parts.text.replacingOccurrences(of: "\n", with: separator)
            let reading = text(source)
            #expect(reading.visible(expanded: false) == reply)
            #expect(reading.visible(expanded: true).utf8.elementsEqual(source.utf8))
        }
    }

    @Test func htmlSignatureWithAnImageBeforeNestedGmailQuotes() {
        let reply = "<div dir=ltr>Yes 👍<br>See you then!</div>"
        let signature = "<div class='gmail_signature' data-smartmail='gmail_signature'><table role=presentation><tr><td>Sam</td><td><img src='cid:logo'></td></tr></table></div>"
        let quote = "<div class='gmail_quote'><div class='gmail_attr'>On Tue, Dana wrote:</div><blockquote class='gmail_quote'>Lunch?</blockquote></div>"
        let source = reply + "<br>" + signature + "<br>" + quote
        let reading = html(source)
        #expect(!reading.designed)
        #expect(reading.hasFoldedContent)
        #expect(reading.visible(expanded: false) == reply)
        #expect(reading.visible(expanded: true).utf8.elementsEqual(source.utf8))
    }

    @Test func oneDisclosureRestoresEitherOrBothTails() {
        let signature = "\n\nSent from my iPhone"
        let history = "\n\nOn Friday, Jo wrote:\n> See you then?"
        for tail in ["", signature, history, signature + history] {
            let source = "Yes!" + tail
            let reading = text(source)
            #expect(reading.hasFoldedContent == !tail.isEmpty)
            #expect(reading.visible(expanded: false) == "Yes!")
            #expect(reading.visible(expanded: true) == source)
            #expect(reading.visible(expanded: false) == "Yes!")
        }
    }

    @Test func htmlIsAuthoritativeAndTheFirstMessageKeepsContext() {
        let plain = "Yes.\n\nOn Tue Sam wrote:\n> Lunch?"
        let different = MessageBody(text: plain, html: "<div>Yes.</div>")
        #expect(!ReadingBody(different, foldsQuote: true).hasFoldedContent)
        #expect(text(plain).visible(expanded: false) == "Yes.")
        let both = MessageBody(text: plain, html: "<div>Yes.</div><blockquote type=cite>Lunch?</blockquote>")
        #expect(ReadingBody(both, foldsQuote: true).visible(expanded: false) == "<div>Yes.</div>")
        #expect(!ReadingBody(both, foldsQuote: false).hasFoldedContent)
    }

    @Test func signatureMarkersFromMailClients() {
        let reply = "<p>Will do.</p>"
        for block in [
            "<div id='AppleMailSignature'>Sent from my iPhone</div>",
            "<div id=Signature><div>Sam</div><div>Engineering</div></div>",
            "<div id=ms-outlook-mobile-signature>Get <a>Outlook for iOS</a></div>",
            "<pre class='moz-signature'>-- \nSam</pre>",
            "<div class='extra gmail_signature'>Sam</div>",
            "<div data-smartmail=gmail_signature>Sam</div>",
            "<div class=protonmail_signature_block>Sam</div>",
            "<div class=yahoo_signature>Sam</div>",
            "<div>Sent from my iPad</div>"
        ] {
            let source = reply + "<div><br></div>" + block + "<p>&nbsp;</p>"
            let reading = html(source)
            #expect(reading.visible(expanded: false) == reply, "\(block)")
            #expect(reading.visible(expanded: true) == source)
        }
    }

    @Test func onlyIsolatedPhoneFootersFold() {
        for line in ["Sent from my iPhone", "Get Outlook for Android<https://aka.ms/example>", "Envoyé de mon iPhone"] {
            #expect(text("OK\r\n\r\n" + line + "\n").visible(expanded: false) == "OK")
            #expect(!text(line).hasFoldedContent)
            #expect(!text("OK\n" + line + "\nOne last question").hasFoldedContent)
        }
        #expect(!html("<div>I keep seeing <span>Sent from my iPhone</span></div>").hasFoldedContent)
        #expect(!html("<div>OK</div><pre>Sent from my iPhone</pre>").hasFoldedContent)
    }

    @Test func preserveSignOffsDividersAndImportantTails() {
        for message in [
            "Can you call?\nThanks,\nDana", "In stock\n--\nCan you confirm by Friday?",
            "Draft\n--\nSam\n\nOne more point", "Draft\n--\nSam\nP.S. Please call me",
            "Details\n--\nPlease bring the invoice", "Hi\n-- \nDana\nPlease send it today.",
            "Draft\n--\n", "FYI\nBegin forwarded message:\nHi\n-- \nSam",
            "Subject\n--\nThe next paragraph is part of the message."
        ] { #expect(!text(message).hasFoldedContent, "\(message)") }
        let signature = "<div class=gmail_signature>Sam</div>"
        for source in [
            signature, "<div>Hi</div>" + signature + "<p>P.S. Please call</p>",
            "<div>Hi</div>" + signature + "<img src='cid:receipt'>",
            "Hi<div class=gmail_signature>Sam", "Hi<div class=gmail_signature_extra>Sam</div>",
            "Hi<blockquote>" + signature + "</blockquote>", "Hi<div id=Signature>&nbsp;</div>",
            "Hi<!-- " + signature + " -->", "Hi" + signature + "<!--", "Hi<script>" + signature + "</script>"
        ] { #expect(!html(source).hasFoldedContent, "\(source)") }
    }

    @Test func forwardSubjectsProtectAnUnmarkedOriginal() {
        for subject in ["FW: Quote", "Fwd: Contract", "TR : Texte", "WG: Anfrage", "RV: Hora"] {
            #expect(QuotedHistory.isForwardSubject(subject))
        }
        #expect(!QuotedHistory.isForwardSubject("Re: Fwd: Meeting"))
    }

    @Test func aReplyToAReceiptIsCorrespondenceButExpandsInColor() {
        let reply = "<div>Thanks for the update!</div>"
        let quote = "<div class=gmail_quote><table role=presentation><tr><td>Total $12</td></tr></table></div>"
        let reading = html(reply + quote)
        #expect(reading.hasFoldedContent && !reading.designed && reading.designedHistory)
        #expect(reading.visible(expanded: false) == reply)
        #expect(reading.visible(expanded: true) == reply + quote)
    }

    @Test func designedAndTruncatedMailNeverFoldEvenWithReplyMarkers() {
        let tail = "<p>Message</p><div id=Signature>Sam</div><div class=gmail_quote>Order details</div>"
        for template in ["<table role=presentation><tr><td>Order</td></tr></table>", "<style>@media(max-width:600px){.a{width:100%}}</style>"] {
            let source = template + tail
            let reading = html(source)
            #expect(reading.designed && !reading.hasFoldedContent)
            #expect(reading.visible(expanded: false) == source)
        }
        var body = MessageBody(text: "", html: tail)
        body.truncated = true
        let partial = ReadingBody(body, foldsQuote: true)
        #expect(!partial.hasFoldedContent)
    }

    @Test @MainActor func cacheFollowsBodyChangesAndThreadPosition() {
        let body = MessageBody(text: "Yes.\n> Lunch?", html: nil)
        #expect(ReadingBody.cached(id: "A", body: body, foldsQuote: true).hasFoldedContent)
        #expect(!ReadingBody.cached(id: "A", body: body, foldsQuote: false).hasFoldedContent)
        let edited = MessageBody(text: "Yes.\nSent from my iPhone", html: nil)
        #expect(ReadingBody.cached(id: "A", body: edited, foldsQuote: false).hasFoldedContent)
    }
}
