import Foundation
import GRDB
import Synchronization
import Testing
@testable import MailCore
@testable import MailUI

/// A CalDAV server that answers each `sync-collection` with the next scripted page.
final class ScriptedDAV: HTTPTransport, Sendable {
    let pages: Mutex<[String]>
    init(_ pages: [String]) { self.pages = Mutex(pages) }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let body = pages.withLock { $0.isEmpty ? "" : $0.removeFirst() }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 207, httpVersion: nil, headerFields: nil)!)
    }

    func download(_ request: URLRequest) async throws -> (URL, HTTPURLResponse) { throw URLError(.unsupportedURL) }

    static let calendar = "/dav/calendars/me/personal/"

    static func page(_ inner: String, token: String?, truncated: Bool) -> String {
        "<?xml version=\"1.0\"?><d:multistatus xmlns:d=\"DAV:\">\(inner)"
            + (truncated ? "<d:response><d:href>\(calendar)</d:href><d:status>HTTP/1.1 507 Insufficient Storage</d:status></d:response>" : "")
            + (token.map { "<d:sync-token>\($0)</d:sync-token>" } ?? "") + "</d:multistatus>"
    }

    static func found(_ name: String) -> String {
        "<d:response><d:href>\(calendar)\(name)</d:href><d:propstat><d:prop><d:getetag>\"1\"</d:getetag></d:prop>"
            + "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
    }

    static func gone(_ name: String) -> String {
        "<d:response><d:href>\(calendar)\(name)</d:href><d:status>HTTP/1.1 404 Not Found</d:status></d:response>"
    }
}

/// Review round 11: lanes and triage learning, search, calendar paging, codes and URLs.
@Suite struct Review11UITests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-review11ui-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    func context() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    func dav(_ pages: [String]) -> CalDAVClient {
        CalDAVClient(sessionURL: URL(string: "https://jmap.example.test/session")!, credentials: Credentials(Credential(accessToken: "t"), transport: ScriptedDAV([])),
                     transport: ScriptedDAV(pages))
    }

    /// A lane whose rule wants more than the verdict, or a hidden one, can't be reached by a correction; a thread
    /// out of the inbox, which the lanes don't place, has nothing to offer.
    @Test func onlyLanesTheVerdictReachesAreOffered() async throws {
        server.with { $0.triage = true }
        let e = server.deliver(subject: "Deal", from: "deals@shop.test", at: t0, thread: "t-deal")
        let archived = server.deliver(subject: "Old", from: "old@shop.test", at: t0, thread: "t-old", mailbox: "mb-archive")
        server.with { s in
            s.emails[e]!.triage = ["importance": "normal", "category": "person"]
            s.emails[archived]!.triage = ["importance": "normal", "category": "person"]
        }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        var lanes = SampleMail.configuredLanes
        lanes.append(Lane(id: "shop", name: "Shop", rule: "category:marketing and from:@elsewhere.test"))
        lanes[lanes.firstIndex { $0.id == "receipts" }!].iPhone = .hidden
        lanes[lanes.firstIndex { $0.id == "receipts" }!].mac = .hidden
        try await ctx.setLanes(lanes)
        let options = try ctx.mail.read { db -> [String] in
            let t = try #require(try db.triageTarget(inThread: "t-deal"))
            return try db.triageOptions(for: t, inThread: "t-deal").map(\.lane.id)
        }
        #expect(options == ["important", "admin", "dev", "marketing", "pitches"])
        #expect(try ctx.mail.read { try $0.triageTarget(inThread: "t-old") } == nil)
    }

    /// Paged `sync-collection`: an event gone on one page and made again on a later one is changed, not removed; a
    /// page cut short with no way on is an error, not the whole listing.
    @Test func pagedCalendarChangesTakeEachHrefsLastAnswer() async throws {
        let a = ScriptedDAV.self
        let client = dav([
            a.page(a.gone("x.ics") + a.found("y.ics"), token: "p1", truncated: true),
            a.page(a.found("x.ics") + a.gone("y.ics"), token: "p2", truncated: false),
        ])
        let r = try await client.changes(ScriptedDAV.calendar, since: "t0")
        #expect(r.changed.map(\.href) == [ScriptedDAV.calendar + "x.ics"])
        #expect(r.removed == [ScriptedDAV.calendar + "y.ics"])
        #expect(r.token == "p2")

        let stuck = dav([a.page(a.found("x.ics"), token: "t0", truncated: true)])
        await #expect(throws: CalDAVClient.Failure.status(507)) { _ = try await stuck.changes(ScriptedDAV.calendar, since: "t0") }
        let tokenless = dav([a.page(a.found("x.ics"), token: nil, truncated: true)])
        await #expect(throws: CalDAVClient.Failure.status(507)) { _ = try await tokenless.changes(ScriptedDAV.calendar, since: nil) }
    }

    @Test func serverCodesAreNormalizedOneWayEverywhere() {
        #expect(SignInCode.normalized("48-29 13") == "482913")
        #expect(SignInCode.normalized("AB-1234") == "AB-1234")
        #expect(SignInCode.normalized(" X7K9M2 ") == "X7K9M2")
        let alert = AlertMessage(from: nil, subject: "", preview: "", keyFacts: [KeyFactDTO(kind: "code", value: "X7K9M2")])
        #expect(alert.code == "X7K9M2")
        #expect(SignInCode.fact(TriageDTO(importance: "high", keyFacts: [KeyFactDTO(kind: "code", value: "X7K9M2")])) == "X7K9M2")
    }

    @Test func aQuotedURLWithLeadingSpacesIsRemote() {
        #expect(HTMLScan.hasRemoteReference(#"<img src=" https://t.example.test/p.png">"#))
        #expect(!HTMLScan.hasRemoteReference(#"<img src=" cid:logo">"#))
    }

    @Test func urlsNeedAHostAndNoUserInfo() {
        #expect(throws: (any Error).self) { try Endpoints.checkSession(URL(string: "https://alex@jmap.example.test/session")!) }
        #expect(throws: (any Error).self) { try Endpoints.checkSession(URL(string: "https:///session")!) }
        #expect(throws: Never.self) { try Endpoints.checkSession(URL(string: "https://jmap.example.test/session")!) }
        #expect(AccountRegistry.sameServer(URL(string: "http://127.0.0.1/a")!, URL(string: "http://127.0.0.1:80/b")!))
        #expect(!AccountRegistry.sameServer(URL(string: "http://127.0.0.1/a")!, URL(string: "http://127.0.0.1:443/b")!))
    }

    /// A server hit is kept by the message it found, not by another message of its thread.
    @Test func aServerHitIsCheckedByItsOwnMessage() throws {
        let search = SearchTests()
        let s = try search.store()
        try search.put(s, "hit", thread: "t", subject: "Zebra crossing", seen: true, at: 10)
        try search.put(s, "other", thread: "t", subject: "Lunch", seen: false, at: 20)
        let q = search.query("is:unread zebra")
        let hits = [SearchHit(threadId: "t", emailId: "hit", at: search.t0)]
        #expect(try s.read { try $0.searchServerHits(hits, q) }.isEmpty)
        let elsewhere = [SearchHit(threadId: "t9", emailId: "not-here", at: search.t0)]
        #expect(try s.read { try $0.searchServerHits(elsewhere, q) }.count == 1)
    }
}
