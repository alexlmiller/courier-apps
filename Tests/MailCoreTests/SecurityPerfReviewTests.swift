import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Regression tests for the security and performance review of 2026-12-05 (P1-10 to P2-14).
@Suite struct SecurityPerfReviewTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-secperf-\(UUID().uuidString)")
    func context(_ transport: (any HTTPTransport)? = nil) throws -> AccountContext {
        try AccountContext(id: "secperf", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "synthetic", transport: transport ?? server))
    }
    func sync(_ ctx: AccountContext) async { await ctx.requestSync(); await ctx.waitForSync() }

    // MARK: P1-10

    @Test func theTokenOnlyGoesToTheSessionsOrigin() throws {
        let session = URL(string: "https://mail.example.test/.well-known/jmap")!
        #expect(throws: (any Error).self) { try Endpoints.check("https://evil.example.test/api", session: session) }
        #expect(throws: (any Error).self) { try Endpoints.check("http://mail.example.test/api", session: session) }
        #expect(throws: (any Error).self) { try Endpoints.check("https://mail.example.test:8443/api", session: session) }
        #expect(throws: (any Error).self) { try Endpoints.check("https://user@mail.example.test/api", session: session) }
        #expect(throws: (any Error).self) { try Endpoints.check("ws://mail.example.test/ws", session: session, websocket: true) }
        #expect(try Endpoints.check("https://MAIL.example.test:443/jmap/api", session: session).path == "/jmap/api")
        #expect(try Endpoints.check("wss://mail.example.test/ws", session: session, websocket: true).scheme == "wss")
        #expect(throws: (any Error).self) { try Endpoints.checkSession(URL(string: "http://mail.example.test/.well-known/jmap")!) }
        try Endpoints.checkSession(URL(string: "http://127.0.0.1:8799/.well-known/jmap")!)
        try Endpoints.checkSession(URL(string: "http://localhost:8799/.well-known/jmap")!)
        try Endpoints.checkSession(URL(string: "http://127.8.9.10/.well-known/jmap")!)
        try Endpoints.checkSession(URL(string: "http://[::1]:8799/.well-known/jmap")!)
        for host in ["127.attacker.example", "127.0.0.1.attacker.example", "127.0.0.256", "127.1", "127..0.1", "localhost.attacker.example"] {
            #expect(throws: (any Error).self, "\(host)") { try Endpoints.checkSession(URL(string: "http://\(host)/.well-known/jmap")!) }
        }
    }

    @Test func aSessionNamingAnotherHostIsRefused() async throws {
        server.with { $0.apiUrlOverride = "https://elsewhere.example.test/api" }
        let client = JMAPClient(sessionURL: server.sessionURL, token: "synthetic", transport: server)
        await #expect(throws: (any Error).self) { try await client.fetchSession() }
        #expect(server.with { $0.requests.isEmpty })
    }

    @Test func eachTransportHasItsOwnStorageFreeSession() {
        let a = URLSessionTransport(), b = URLSessionTransport()
        #expect(a.session !== b.session)
        #expect(a.session.configuration.urlCache == nil)
        #expect(a.session.configuration.httpCookieStorage == nil)
        #expect(a.session.configuration.urlCredentialStorage == nil)
        #expect(a.session.delegate is SameOriginRedirects)
    }

    // MARK: P1-12

    @Test func storingAMessageAgainKeepsItsBody() async throws {
        let id = server.deliver(subject: "kept", at: Date(timeIntervalSince1970: 1_780_000_000), body: "Body text")
        let ctx = try context()
        await sync(ctx)
        try await ctx.fetchBody(id)
        let dto = try #require(try ctx.mail.read { db in
            try Row.fetchOne(db, sql: "SELECT id, thread_id FROM email WHERE id = ?", arguments: [id])
        })
        try ctx.mail.write { db in
            _ = try db.upsertEmail(EmailDTO(id: dto["id"], threadId: dto["thread_id"], mailboxIds: ["mb-inbox": true], keywords: [:]))
        }
        #expect(try ctx.mail.read { try $0.bodyText(id) } == "Body text")
    }

    // MARK: P1-11

    @Test func listPagingAndThreadRebuildsUseIndexes() throws {
        let ctx = try context()
        let plan = { (sql: String, args: StatementArguments) in
            try ctx.mail.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: args).map { $0["detail"] as String }.joined(separator: "\n")
            }
        }
        let page = try plan("""
            SELECT t.*, m.latest_at AS sort_at FROM thread_mailbox m JOIN thread_row t ON t.thread_id = m.thread_id
            WHERE m.mailbox_id = ? AND (m.latest_at, m.thread_id) < (?, ?)
            ORDER BY m.latest_at DESC, m.thread_id DESC LIMIT ?
            """, ["mb-inbox", 1.0, "t", 200])
        #expect(!page.contains("TEMP B-TREE"))
        #expect(page.contains("thread_mailbox_list"))
        let rebuild = try plan("DELETE FROM thread_mailbox WHERE thread_id = ?", ["t"])
        #expect(rebuild.contains("thread_mailbox_thread"))
    }

    // MARK: P1-13

    @Test func manyChangedThreadsDoNotOverflowSQLite() throws {
        let ctx = try context()
        let ids = (0..<40_000).map { "t\($0)" }
        #expect(try ctx.mail.read { try $0.threads(ids: ids, in: "mb-inbox") }.isEmpty)
    }

    @Test func deltaSyncReusesTheSession() async throws {
        let ctx = try context()
        await sync(ctx)
        let before = server.with { $0.sessionFetches }
        for _ in 0..<3 {
            server.deliver(subject: "more", at: Date())
            await sync(ctx)
        }
        #expect(server.with { $0.sessionFetches } == before)
    }

    @Test func reconcileFixesPageByPageAndKeepsBodies() async throws {
        let t0 = Date(timeIntervalSince1970: 1_780_000_000)
        var ids: [String] = []
        for i in 0..<1_200 { ids.append(server.deliver(subject: "m\(i)", at: t0.addingTimeInterval(Double(i)), body: "b\(i)")) }
        let ctx = try context()
        await sync(ctx)
        try await ctx.fetchBody(ids[0])
        server.setKeyword(ids[1], "$flagged", true)
        server.destroy(ids[2])
        let added = server.deliver(subject: "new", at: t0.addingTimeInterval(5_000))
        server.with { $0.compactedThrough = $0.seq }
        await sync(ctx)
        #expect(try ctx.mail.read { try $0.bodyText(ids[0]) } == "b0")
        #expect(try ctx.mail.read { try $0.keywords(ids[1]) }.contains("$flagged"))
        #expect(try ctx.mail.read { try Bool.fetchOne($0, sql: "SELECT 1 FROM email WHERE id = ?", arguments: [ids[2]]) } == nil)
        #expect(try ctx.mail.read { try Bool.fetchOne($0, sql: "SELECT 1 FROM email WHERE id = ?", arguments: [added]) } == true)
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM reconcile_seen") } == 0)
    }

    @Test @MainActor func identitiesAreReadOnceNotPerKeystroke() async throws {
        let ctx = try context()
        await sync(ctx)
        let model = AccountModel(record: AccountRecord(sessionURL: server.sessionURL, username: "u", name: "n"), context: ctx)
        let first = model.identities
        try ctx.mail.write { try $0.execute(sql: "DELETE FROM identity") }
        #expect(model.identities == first)
        model.handle(.identitiesChanged)
        #expect(model.identities.isEmpty)
    }

    // MARK: P2-11

    @Test @MainActor func saveThenDiscardRunInOrder() async throws {
        let ctx = try context()
        await sync(ctx)
        let model = AccountModel(record: AccountRecord(sessionURL: server.sessionURL, username: "u", name: "n"), context: ctx)
        for _ in 0..<20 {
            let d = Draft(body: "typed")
            model.save(d)
            model.discard(d.id)
            await model.settle()
            #expect(try ctx.work.draft(d.id) == nil)
            #expect(try ctx.work.isFinished(d.id))
        }
    }

    @Test func aSecondSendOfTheSameDraftIsRefused() async throws {
        let gate = FollowupGate(server)
        let ctx = try context(gate)
        await sync(ctx)
        let draft = Draft(to: [EmailAddress(email: "dana@example.test")], body: "once")
        try await ctx.saveDraftLocally(draft)
        await gate.arm("EmailSubmission/set")
        let first = Task { try await ctx.send(draftId: draft.id) }
        while !(await gate.captured) { try await Task.sleep(for: .milliseconds(5)) }
        await #expect(throws: SendError.alreadySending) { try await ctx.send(draftId: draft.id) }
        await gate.release()
        #expect(try await first.value.state == .submitted)
        #expect(server.with { $0.submissions.count } == 1)
    }

    @Test func aMethodErrorOnTheOutboxDoesNotStopSync() async throws {
        let id = server.deliver(subject: "x", at: Date(timeIntervalSince1970: 1_780_000_000))
        let ctx = try context()
        await sync(ctx)
        let thread = try #require(try ctx.mail.read { try String.fetchOne($0, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [id]) })
        server.with { $0.methodErrors["Email/set"] = "invalidArguments" }
        try await ctx.archive(threadIds: [thread])
        await ctx.waitForSync()
        server.with { $0.methodErrors = [:] }
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
        #expect(try ctx.mail.read { try $0.mailboxes(id) } == ["mb-inbox"])
        let later = server.deliver(subject: "later", at: Date(timeIntervalSince1970: 1_780_000_100))
        await sync(ctx)
        #expect(try ctx.mail.read { try Bool.fetchOne($0, sql: "SELECT 1 FROM email WHERE id = ?", arguments: [later]) } == true)
        #expect(await ctx.status == .idle)
    }

    @Test func closingEndsEventStreams() async throws {
        let ctx = try context()
        let stream = ctx.events()
        let ended = Task { for await _ in stream {}; return true }
        try await ctx.close()
        #expect(await ended.value)
    }

    // MARK: P2-12

    @Test func htmlToTextIsLinearOnHostileInput() {
        let hostile = String(repeating: "<style>", count: 50_000) + "payload"
        let clock = ContinuousClock()
        let took = clock.measure { _ = PlainText.fromHTML(hostile) }
        #expect(took < .milliseconds(500))
        #expect(PlainText.fromHTML("<p>Hi</p><style>p{}</style><script>x</script>there &amp;lt; <b>you</b>") == "Hi\nthere &lt; you")
        #expect(PlainText.fromHTML("a<br>b<STYLE>c</style>d") == "a\nbd")
        #expect(PlainText.fromHTML("unclosed <b") == "unclosed")
    }

    @Test func aCommaInAQuotedNameIsNotTwoAddresses() {
        let list = [EmailAddress(name: "Doe, Jane", email: "jane@example.test"), EmailAddress(email: "sam@example.test"),
                    EmailAddress(name: "Pat \"PJ\" Lee", email: "pat@example.test")]
        #expect(AddressList.parse(AddressList.format(list)) == list)
        #expect(AddressList.parse("\"Doe, Jane\" <jane@example.test>, sam@example.test").count == 2)
    }

    // MARK: P3-4

    @Test func htmlBodiesAreStoredAsHTML() async throws {
        let t0 = Date(timeIntervalSince1970: 1_780_000_000)
        let html = server.deliver(subject: "h", at: t0, body: "<p>Hi <b>there</b></p>")
        let plain = server.deliver(subject: "p", at: t0.addingTimeInterval(1), body: "Plain")
        let ctx = try context()
        await sync(ctx)
        try await ctx.fetchBody(html)
        try await ctx.fetchBody(plain)
        let format = { (id: String) in try ctx.mail.read { try String.fetchOne($0, sql: "SELECT format FROM body WHERE email_id = ?", arguments: [id]) } }
        #expect(try format(html) == "html")
        #expect(try ctx.mail.read { try $0.body(html)?.decode().html } == "<p>Hi <b>there</b></p>")
        #expect(try format(plain) == "text")
        #expect(try ctx.mail.read { try $0.bodyText(html) } == "Hi there")
    }

    // MARK: P2-13

    @Test func accountListIsOwnerOnlyAndIdsCannotNameOtherFolders() throws {
        let registry = AccountRegistry(root: dir, keychainService: "net.example.courier-test")
        let good = AccountRecord(sessionURL: server.sessionURL, username: "u", name: "n")
        var bad = good
        bad.id = "../../escape"
        try registry.save([good, bad])
        let mode = { (path: String) in (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue }
        #expect(mode(dir.path) == 0o700)
        #expect(mode(dir.appending(path: "accounts.json").path) == 0o600)
        #expect(registry.load().map(\.id) == [good.id])
        #expect(!AccountRegistry.isValidId("../x") && !AccountRegistry.isValidId("ABC") && AccountRegistry.isValidId(good.id))
    }

    // MARK: P2-14

    @Test @MainActor func reloadingTheOpenThreadReadsOnlyBodiesNotYetDecoded() async throws {
        let t0 = Date(timeIntervalSince1970: 1_780_000_000)
        var ids: [String] = []
        for i in 0..<50 { ids.append(server.deliver(subject: "long", at: t0.addingTimeInterval(Double(i)), thread: "long-thread", body: "b\(i)")) }
        let ctx = try context()
        await sync(ctx)
        for id in ids { try await ctx.fetchBody(id) }
        let stored = try ctx.mail.read { try $0.storedBodies(inThread: "long-thread") }
        #expect(stored.count == 50)
        #expect(try ctx.mail.read { try $0.storedBodies(inThread: "long-thread", except: Set(ids.prefix(49))) }.count == 1)
        let messages = try ctx.mail.read { try $0.messages(inThread: "long-thread") }
        #expect(messages.count == 50 && messages.allSatisfy { $0.mailboxIds == ["mb-inbox"] })
    }

    @Test @MainActor func aVeryLargeChangeReloadsTheList() async throws {
        let t0 = Date(timeIntervalSince1970: 1_780_000_000)
        for i in 0..<30 { server.deliver(subject: "m\(i)", at: t0.addingTimeInterval(Double(i))) }
        let ctx = try context()
        await sync(ctx)
        let model = AccountModel(record: AccountRecord(sessionURL: server.sessionURL, username: "u", name: "n"), context: ctx)
        model.selectedMailbox = .role("inbox")
        #expect(model.rows.count == 30)
        // A thread leaves the inbox in the store with no event of its own: only a reload of the whole list shows it.
        let gone = try #require(model.rows.first?.id)
        try ctx.mail.write { try $0.execute(sql: "DELETE FROM thread_mailbox WHERE thread_id = ?", arguments: [gone]) }
        model.handle(.threadsChanged(Set((0..<(AccountModel.patchLimit + 1)).map { "unknown-\($0)" })))
        #expect(model.rows.count == 29)
        #expect(!model.rows.contains { $0.id == gone })
    }
}
