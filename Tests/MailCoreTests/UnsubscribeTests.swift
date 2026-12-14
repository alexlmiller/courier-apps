import Foundation
import Testing
@testable import MailCore

@Suite struct UnsubscribeTests {
    let header = "<https://subscriptions.example.org/one-click/opaque>, <mailto:leave@news.example>"
    let link = "https://click.example.org/ls/click?upn=a-2B" + String(repeating: "b", count: 850) + "&id=2%2B3"
    let dir = URL.temporaryDirectory.appending(path: "courier-unsubscribe-\(UUID().uuidString)")

    @Test func senderSeparatesOneClickAndFooter() throws {
        let action = try #require(Unsubscribe(header: header))
        let href = link.replacingOccurrences(of: "&", with: "&amp;")
        let body = MessageBody(text: "", html: """
            <head><title>Unsubscribe</title></head><body>
            <a href="https://other.example.org">Book now</a>
            <a href="\(href)"><span>Unsub</span>scribe&nbsp;</a></body>
            """)
        #expect(action.fallback(after: .accepted, body: body) == nil)
        for status: UnsubscribeResult in [.unavailable, .rejected, .unknown] {
            let fallback = try #require(action.fallback(after: status, body: body))
            #expect(fallback.web?.absoluteString == link)
            #expect(fallback.mailTarget?.address == "leave@news.example")
            #expect(action.fallback(after: status, body: nil)?.web == nil)
        }
        #expect(action.fallback(after: .manual, body: nil)?.web == action.web)
        #expect(action.fallback(after: .manual, body: body)?.web?.absoluteString == link)
    }

    @Test func noAutomaticGetOrGuessing() throws {
        let action = try #require(Unsubscribe(header: "<https://post.example.org/>"))
        let anchor = "<a href='\(link)'>Unsubscribe</a>"
        for html in [
            "<a href='https://post.example.org/'>Unsubscribe</a>",
            "<!-- \(anchor) -->", "<script>\(anchor)</script>", "<blockquote>\(anchor)</blockquote>",
            "<div class='gmail_quote'>\(anchor)</div>", "<div hidden>\(anchor)</div>",
            "<div style='display: none'>\(anchor)</div>", "<a href='javascript:bad()'>unsubscribe</a>",
            "<a href='https://example.org@bad.example'>unsubscribe</a>", "<a href='http://other.example.org/'>unsubscribe</a>",
            "<a href='https://example.org'>Do not unsubscribe</a>", anchor + "<a href='https://other.example.org'>Unsubscribe</a>"
        ] {
            #expect(action.fallback(after: .unknown, body: MessageBody(text: "", html: html)) == nil)
        }
        var clipped = MessageBody(text: "", html: anchor)
        clipped.truncated = true
        #expect(action.fallback(after: .rejected, body: clipped) == nil)
    }

    @Test func signedRequestUsesJustTheEmailID() async throws {
        let server = FakeJMAPServer()
        server.with { $0.unsubscribeStatus = "accepted" }
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        #expect(server.with { $0.unsubscribeCalls.isEmpty })
        #expect(await ctx.unsubscribe(emailId: "m1") == .accepted)
        await ctx.waitForSync()
        #expect(server.with { $0.unsubscribeCalls } == [["accountId": "acct", "emailId": "m1"]])
        server.with { $0.unsubscribeStatus = "rejected" }
        #expect(await ctx.unsubscribe(emailId: "m2") == .rejected)
        server.with { $0.unsubscribeStatus = "unexpected" }
        #expect(await ctx.unsubscribe(emailId: "m3") == .unknown)
        #expect(server.with { $0.unsubscribeCalls.count } == 3)
    }

    @Test func legacyServerGetsNoUnsubscribeAction() async throws {
        let server = FakeJMAPServer()
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        #expect(await ctx.unsubscribe(emailId: "missing") == .unavailable)
        #expect(server.with { $0.unsubscribeCalls.isEmpty })
        #expect(server.with { $0.requests.flatMap { $0 } } == ["Email/get"])
    }
}
