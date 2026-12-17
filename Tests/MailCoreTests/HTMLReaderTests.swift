import Foundation
@testable import MailCore
@testable import MailUI
import Testing
import WebKit

/// The HTML reader's policy (design.md "Reading"): what a message document may load and where its links go.
struct HTMLReaderTests {
    @Test func designedMailKeepsItsColorsOnWhite() {
        let designed = "<table bgcolor=\"#0b1b2b\"><tr><td style=\"color:#fff\">Sale</td></tr></table>"
        #expect(MailDocument.isDesigned(designed))
        #expect(!MailDocument.isDesigned("<div>Thanks, see you at 3.</div><blockquote>Earlier</blockquote>"))
        // Resets a mail client writes into a plain reply aren't design.
        #expect(!MailDocument.isDesigned("<div style=\"background-color: transparent\">Sounds good</div>"))
        #expect(!MailDocument.isDesigned("<body bgcolor=\"#FFFFFF\"><p style=\"background:none\">Hi</p></body>"))
        #expect(!MailDocument.isDesigned("<span style=\"background-color:rgb(255, 255, 255)\">Hi</span>"))
        #expect(MailDocument.isDesigned("<td style=\"background-color: #f4f0ea\">Order 1234</td>"))
        let doc = MailDocument.html(designed, mode: .none, original: true)
        #expect(doc.hasPrefix(RemoteContent.cspTag(.none)))
        #expect(doc.contains("content='light only'"))
        #expect(!doc.contains("background-color:transparent"))
        #expect(MailDocument.html(designed, mode: .none).contains("background-color:transparent"))
        #expect(MailDocument.zoomed(doc, by: 1.2).contains("zoom:1.200"))
    }

    @Test func templateLayoutsStayIntactEvenOnWhite() {
        for html in [
            "<table role='Presentation'><tr><td>Order #123</td></tr></table>",
            "<table width=600><tr><td>Receipt</td></tr></table>",
            "<table style='width: 100% !important'><tr><td>Receipt</td></tr></table>",
            "<table><tr><td><table><tr><td>Total</td></tr></table></td></tr></table>",
            "<div style='max-width:640px;margin:auto'>Your order</div>",
            "<style>@media screen and (max-width:480px){.card{display:block}}</style><div class=card>Sale</div>",
            "<div class='hidden preheader'>This week</div><h1>Updates</h1>",
            "<p>Weekly news</p><a href='https://example.test/unsubscribe'>Opt out</a>",
            "<style>.offer{background-color : #fff4df}</style><p class=offer>Ends today</p>",
            "<td bgcolor = '#fff123'>Order details</td>",
            "<td background='https://example.test/bg'>Sale</td>",
        ] {
            #expect(MailDocument.isDesigned(html))
            let original = MailDocument.html(html, mode: .none, original: true)
            #expect(original == RemoteContent.cspTag(.none) + MailDocument.original + html)
            // Even explicitly changing appearance shouldn't rewrite the sender's typography.
            #expect(!MailDocument.html(html, mode: .none).contains(MailDocument.correspondence))
        }
    }

    @Test func correspondenceCanIncludeClientResetsSignaturesAndExamples() {
        for html in [
            "<!-- <table role=presentation> --><p>Try setting background: navy</p>",
            "<style>p.MsoNormal{background-color: #fff !important}</style><p class=MsoNormal>Hi</p>",
            "<div style='background:rgba(255, 255, 255, 1)'>Let's meet Friday.</div>",
            "<p>Totals</p><table><tr><th>Days</th><td>3</td></tr></table>",
            "<p>Thanks!</p><div class=gmail_signature><div><table role=presentation><tr><td bgcolor=navy>Sam</td></tr></table></div></div>",
        ] {
            #expect(!MailDocument.isDesigned(html))
        }
        #expect(MailDocument.isDesigned("<div class=gmail_signature><div>Sam</div></div><table role=presentation>"))
    }

    @Test func clientTypographyIsScopedToWrittenMailAndLeavesMarkupAlone() {
        let html = """
            <div class=WordSection1><p class=MsoNormal><span style="font-family:Aptos;font-size:11pt">
            <strong>Next steps</strong></span></p><ol><li><em>Review</em> <a href="https://example.test/">brief</a></li></ol>
            <pre><code>x &lt; y</code></pre><img src="cid:diagram"><img src="https://example.test/diagram">
            <blockquote type=cite>Earlier</blockquote></div>
            """
        #expect(!MailDocument.isDesigned(html))
        for mode in RemoteContent.Mode.allCases {
            let doc = MailDocument.html(html, mode: mode)
            #expect(doc.hasPrefix(RemoteContent.cspTag(mode)))
            #expect(doc.contains(MailDocument.correspondence))
            #expect(doc.hasSuffix(html))
            #expect(!MailDocument.html(html, mode: mode, original: true).contains(MailDocument.correspondence))
            #expect(!MailDocument.html(html, mode: mode, designed: true).contains(MailDocument.correspondence))
        }
    }

    @Test func foldedFragmentsLoseOnlyTheirBlankTail() {
        let body = "<div>First<br>Second<br><br>Last 🧭</div>"
        for suffix in ["<br><br>", "<div><br></div>", "<p class=MsoNormal><span><o:p>&nbsp;</o:p></span></p>", "<br>\n<div>&#8203;</div>"] {
            #expect(MailDocument.trimmingTrailingBlanks(body + suffix) == body)
        }
        for html in [
            body, body + "<br><img src='cid:map'>", body + "<br><hr>", body + "<pre>code<br></pre>",
            body + "<br><span>PS</span>", body + "<br><div style='broken", "<p>&nbsp;</p>",
        ] {
            #expect(MailDocument.trimmingTrailingBlanks(html) == html)
        }
    }

    @Test func everyDocumentStartsWithItsCSP() {
        let doc = MailDocument.html("<p>Hi</p>", mode: .none)
        #expect(doc.hasPrefix(RemoteContent.cspTag(.none)))
        #expect(MailDocument.text("Hi").hasPrefix(RemoteContent.cspTag(.none)))
    }

    @Test func aZoomedDocumentKeepsItsCSPFirst() {
        let doc = MailDocument.html("<p>Hi</p>", mode: .none)
        let zoomed = MailDocument.zoomed(doc, by: 1.3)
        #expect(zoomed.hasPrefix(RemoteContent.cspTag(.none)))
        #expect(zoomed.contains("html{zoom:1.300}"))
        #expect(MailDocument.zoomed(doc, by: 1) == doc)
        #expect(MailDocument.zoomed(MailDocument.text("Hi"), by: 1.3).hasPrefix(RemoteContent.cspTag(.none)))
    }

    #if os(iOS)
    @MainActor @Test func narrowReceiptInWebKit() async throws {
        let html = """
            <style>@media(prefers-color-scheme:dark){.card{background-color:#161616!important}}</style>
            <table class="card" bgcolor="#ffffff" role="presentation" width="100%" cellspacing="0" cellpadding="0">
              <tr><td style="padding:18px;color:#111">
                <table cellpadding="0" cellspacing="0" width="100%" style="font:bold 28px/1.2 -apple-system">
                  <tr><td width="100%" id="label">Total</td><td align="right" id="amount">$42.75</td></tr>
                </table>
                <table><tr><td>ID</td><td><a href="#ref">\(String(repeating: "x", count: 80))</a></td></tr></table>
              </td></tr>
            </table>
            """
        let document = MailDocument.html(html, mode: .none, original: true)
        let view = WKWebView(frame: .zero, configuration: MailWebView.configuration(.none))
        MailWebView.setAppearance(of: view, onWhite: true)
        #expect(view.overrideUserInterfaceStyle == .light)
        let check = """
            (() => {
                const amount = document.createRange();
                amount.selectNodeContents(document.querySelector('#amount'));
                const label = document.querySelector('#label').getBoundingClientRect();
                return amount.getClientRects().length === 1 && amount.getBoundingClientRect().left >= label.right - 1
                    && document.body.scrollWidth <= innerWidth + 1
                    && getComputedStyle(document.querySelector('.card')).backgroundColor === 'rgb(255, 255, 255)';
            })()
            """
        for (width, zoom) in [(232.0, 1.0), (302, 1.0), (302, 1.3), (520, 1.0)] {
            view.frame = CGRect(x: 0, y: 0, width: width, height: 600)
            view.loadHTMLString(MailDocument.zoomed(document, by: zoom), baseURL: nil)
            for _ in 0..<400 where view.isLoading { try await Task.sleep(for: .milliseconds(15)) }
            let fits: Bool? = try await withCheckedThrowingContinuation { continuation in
                view.evaluateJavaScript(check, in: nil, in: MailWebView.Coordinator.world) { result in
                    continuation.resume(with: result.map { $0 as? Bool })
                }
            }
            #expect(fits == true, "Receipt at \(width) pt and \(zoom)× text")
        }
        MailWebView.setAppearance(of: view, onWhite: false)
        #expect(view.overrideUserInterfaceStyle == .unspecified)
    }
    #endif

    @MainActor @Test func provisionalWidthDoesNotShrinkTheMessageBeforeLayout() {
        for width: CGFloat in [330, 354] {
            let provisional = MailWebView.fit(contentWidth: 980, contentHeight: 0, viewWidth: width, pageWidth: width, zoom: 1)
            #expect(provisional.zoom == 1)
            #expect(provisional.height == 0)
            let drawn = MailWebView.fit(contentWidth: width, contentHeight: 140, viewWidth: width, pageWidth: width, zoom: provisional.zoom)
            #expect(drawn.zoom == 1)
            #expect(drawn.height == 144)
        }
    }

    @MainActor @Test func aZoomedPageFitsAsFarAsAPlainOne() {
        // 600 px of table is 780 px at a text zoom of 1.3: fitted, it ends at the same scale on screen.
        let plain = MailWebView.fit(contentWidth: 600, contentHeight: 100, viewWidth: 354, pageWidth: 354, zoom: 1)
        let zoomed = MailWebView.fit(contentWidth: 780, contentHeight: 130, viewWidth: 354, pageWidth: 354, zoom: 1, textZoom: 1.3)
        #expect(abs(plain.zoom - zoomed.zoom * 1.3) < 0.01)
        // Measured before the page took its new zoom, the content is as wide as the page, which is not overflow.
        #expect(MailWebView.fit(contentWidth: 354, contentHeight: 100, viewWidth: 354, pageWidth: 354, zoom: 0.8).zoom == 0.8)
    }

    @Test func blockedModeAllowsNoRemoteLoad() {
        let csp = RemoteContent.csp(.none)
        #expect(csp.contains("default-src 'none'"))
        #expect(csp.contains("img-src data:;"))
        #expect(!csp.contains("https:"))
        #expect(!csp.contains("script-src"))
        #expect(RemoteContent.csp(.images).contains("img-src data: https:;"))
    }

    @Test func ruleListsBlockRemoteAndOnlyImagesModeLetsHTTPSImagesThrough() throws {
        func rules(_ m: RemoteContent.Mode) throws -> [[String: Any]] {
            try #require(JSONSerialization.jsonObject(with: Data(RemoteContent.ruleJSON(m).utf8)) as? [[String: Any]])
        }
        // Fail closed: everything is blocked, then only the view's own document and inline images are let through.
        let none = try rules(.none)
        #expect(none.count == 3)
        #expect((none[0]["trigger"] as? [String: Any])?["url-filter"] as? String == ".*")
        #expect((none[0]["action"] as? [String: String])?["type"] == "block")
        #expect(none.dropFirst().compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String } == ["^about:blank$", "^data:"])
        let images = try rules(.images)
        let last = try #require(images.last)
        #expect((last["action"] as? [String: String])?["type"] == "ignore-previous-rules")
        #expect(((last["trigger"] as? [String: Any])?["resource-type"] as? [String]) == ["image"])
        #expect(((last["trigger"] as? [String: Any])?["url-filter"] as? String) == "^https://")
        #expect(RemoteContent.ruleListId(.none) != RemoteContent.ruleListId(.images))
    }

    @Test func linkElementsShadowRootsAndMathAreRemoved() {
        let html = "<link rel=preconnect href=https://t.example.test><template shadowrootmode=open><b>x</b></template>" +
            "<math><mi>x</mi></math><p>keep</p>"
        let doc = MailDocument.html(html, mode: .none)
        #expect(!doc.lowercased().contains("<link"))
        // Loading images never brings back a preconnect or DNS prefetch.
        #expect(!MailDocument.html(html, mode: .images).lowercased().contains("<link"))
        #expect(!doc.contains("shadowrootmode"))
        #expect(!doc.contains("<math"))
        #expect(doc.contains("<p>keep</p>"))
    }

    @Test func plainTextIsEscaped() {
        let doc = MailDocument.text("<script>alert(1)</script> & \"q\"")
        #expect(!doc.contains("<script>"))
        #expect(doc.contains("&lt;script&gt;"))
        #expect(doc.contains("&amp;"))
    }

    @Test func oversizedHTMLIsShownAsText() {
        let big = "<p>" + String(repeating: "a", count: MailDocument.maxHTML) + "</p>"
        let doc = MailDocument.html(big, mode: .images)
        #expect(!doc.contains("<p>a"))
        #expect(doc.hasPrefix(RemoteContent.cspTag(.none)))
        // A cut through a multibyte character keeps the text before it.
        let cut = String(repeating: "a", count: MailDocument.maxHTML - 1) + "é<p>x</p>"
        #expect(MailDocument.html(cut, mode: .none).contains("aaaa"))
    }

    @Test func remoteReferencesAreDetected() {
        #expect(RemoteContent.hasRemoteImages("<img src=\"https://img.example.test/a.png\">"))
        #expect(RemoteContent.hasRemoteImages("<div style=\"background:url(http://x.example.test/b)\">"))
        #expect(!RemoteContent.hasRemoteImages("<img src=\"data:image/png;base64,AAAA\"><p>https://x.example.test is text</p>"))
        #expect(RemoteContent.hasRemoteImages("<img srcset=\"a.png 1x, https://img.example.test/b.png 2x\">"))
        #expect(RemoteContent.hasRemoteImages("<img srcset=https://img.example.test/b.png>"))
        #expect(RemoteContent.hasRemoteImages("<p style=\"background-image: url( 'https://x.example.test/b')\">"))
        #expect(RemoteContent.hasRemoteImages("<video poster=\"https://x.example.test/p.jpg\">"))
        #expect(!RemoteContent.hasRemoteImages("<img srcset=\"a.png 1x\"><p>https://x.example.test</p>"))
        #expect(RemoteContent.hasRemoteImages("<img srcset=\"a.png?w=1 1x\"><img src=\"https://img.example.test/c.png\">"))
    }

    /// Review round 6: every `=` inside a srcset value started a new scan to the value's end: 112 KB took 2.7 s.
    /// Four times the input takes about four times as long, not sixteen. A ratio, so a loaded machine running
    /// the suite in parallel does not fail it.
    @Test func aLongSrcsetIsScannedOnce() {
        func time(_ count: Int) -> Duration {
            let body = "<img srcset=\"" + String(repeating: "srcset=", count: count) + "\"><img src=\"https://img.example.test/a.png\">"
            return (0..<3).map { _ in
                let start = ContinuousClock.now
                #expect(RemoteContent.hasRemoteImages(body))
                return ContinuousClock.now - start
            }.min()!
        }
        let small = time(1_000), large = time(4_000)
        #expect(large < small * 9, "1k: \(small), 4k: \(large)")
    }

    /// Review round 6: one data store for every message let cookies, cache and HSTS tie messages and accounts
    /// together once remote images were shown.
    @Test @MainActor func eachMessageViewHasItsOwnEphemeralStore() {
        let a = MailWebView.configuration(.images).websiteDataStore, b = MailWebView.configuration(.images).websiteDataStore
        #expect(a !== b)
        #expect(!a.isPersistent && !b.isPersistent)
    }

    @Test func linksGoToTheBrowserACompositionOrNowhere() throws {
        let web = try #require(URL(string: "https://example.test/a"))
        #expect(Links.action(web) == .browser(web))
        let mail = try #require(URL(string: "mailto:sam@example.test"))
        #expect(Links.action(mail) == .compose(mail))
        for s in ["javascript:alert(1)", "file:///etc/passwd", "data:text/html,x", "ftp://example.test/f", "https:///nohost", "x-apple-helpviewer://a"] {
            let u = try #require(URL(string: s))
            guard case .refuse = Links.action(u) else { Issue.record("\(s) was not refused"); continue }
        }
        for s in ["https://bank.example.test@evil.example.test/", "https://user:pw@example.test/"] {
            guard case .refuse = Links.action(try #require(URL(string: s))) else { Issue.record("\(s) was not refused"); continue }
        }
    }

    @Test func mailtoNeverPutsALineBreakInAHeaderOrDecodesTwice() throws {
        let u = try #require(URL(string: "mailto:sam@example.test%250Abcc:x@example.test?subject=Hi%0D%0ABcc:%20x@example.test&cc=a@example.test%0Ab@example.test&body=a%250Ab"))
        let f = try #require(Links.mailto(u))
        #expect(f.to == ["sam@example.test%0Abcc:x@example.test"])
        #expect(!f.subject.contains("\n") && !f.subject.contains("\r"))
        #expect(f.cc.allSatisfy { !$0.contains("\n") })
        #expect(f.body == "a%0Ab")
    }

    @Test func mailtoTakesOnlyToCcSubjectAndBody() throws {
        let u = try #require(URL(string: "mailto:sam@example.test,pat+news@example.test?cc=lee@example.test&bcc=hidden@example.test&subject=Hi%20there&body=Line%201%0ALine%202&attach=/etc/passwd"))
        let f = try #require(Links.mailto(u))
        #expect(f.to == ["sam@example.test", "pat+news@example.test"])
        #expect(f.cc == ["lee@example.test"])
        #expect(f.subject == "Hi there")
        #expect(f.body == "Line 1\nLine 2")
        #expect(Links.mailto(try #require(URL(string: "https://example.test"))) == nil)
    }
}
