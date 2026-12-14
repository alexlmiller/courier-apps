import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Review round 12: alerts' account list, sent provenance, addresses, quotes, lanes and calendar expansion.
@Suite struct Review12UITests {
    let dir = URL.temporaryDirectory.appending(path: "courier-review12ui-\(UUID().uuidString)")

    /// A list that is there but can't be read places no push: it could be any account's.
    @Test func anUnreadableDirectoryPlacesNoPush() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "push-accounts.json")
        let payload = AlertPayload(accountId: "acc", emailId: "e1", threadId: "t1", kind: .code)
        #expect(PushDirectory.load(from: url).entries(for: payload).isEmpty)
        try Data("{not json".utf8).write(to: url)
        let broken = PushDirectory.load(from: url)
        #expect(broken.unreadable)
        #expect(broken.entries(for: payload).count > 1)
        try PushDirectory(accounts: [.init(serverAccountId: "acc", sessionURL: URL(string: "https://a.example.test/jmap")!, id: "A", name: "A")])
            .save(to: url)
        #expect(PushDirectory.load(from: url).entries(for: payload).map(\.id) == ["A"])
    }

    /// That this account sent a message outlives the server's record of its submission.
    @Test func sentProvenanceOutlivesTheSubmission() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try MailStore(path: dir.appending(path: "mail.sqlite").path)
        defer { try? store.close() }
        try store.write { db in
            try db.upsertSubmission(SubmissionDTO(id: "s1", emailId: "e-draft", threadId: "t1", sentEmailId: "e-sent"))
            try db.execute(sql: "DELETE FROM submission WHERE id = 's1'")
        }
        #expect(try store.read { try $0.sentHere("e-sent") })
        #expect(try store.read { try $0.sentHere("e-draft") })
        #expect(try !store.read { try $0.sentHere("e-other") })
    }

    /// A `>` with no `<` open makes the recipient ambiguous rather than part of the address.
    @Test func aStrayClosingBracketIsAmbiguous() {
        #expect(AddressList.ambiguous("Ada <a@x.example.test> bob>") == ["Ada <a@x.example.test> bob>"])
        #expect(AddressList.address("Ada <a@x.example.test>>")?.email == "a@x.example.test")
    }

    /// A text ending with an "On … wrote:" line and nothing quoted under it isn't collapsed as a quote.
    @Test func aSignOffWithNothingQuotedIsText() {
        let body = "See you then.\n\nOn Monday, Alice wrote:\n\n"
        #expect(ReplyQuote.split(body).quote.isEmpty)
        let reply = "Thanks\n\nOn Monday, Alice wrote:\n> hi"
        #expect(ReplyQuote.split(reply).quote == "\n\nOn Monday, Alice wrote:\n> hi")
    }

    /// An unsubscribe mailto is read like any other: RFC 6068 `?to=` works and the address is cleaned.
    @Test func unsubscribeMailtoUsesTheMailtoReader() {
        let u = Unsubscribe(header: "<mailto:?to=leave@list.example.test&subject=stop>")
        #expect(u?.mailTarget?.address == "leave@list.example.test")
        #expect(u?.mailTarget?.subject == "stop")
    }

    /// A category alone counts as triaged: a known sender's message the server filed with no level isn't Important.
    @Test func aCategoryOnlyVerdictIsNotImportant() throws {
        var f = LaneTests.facts(from: "pal@example.test")
        f.category = "person"
        #expect(try !LaneRule.parse("is:important").matches(f, LaneTests.context))
        #expect(try LaneRule.parse("is:triaged").matches(f, LaneTests.context))
    }

    /// A 403 or 507 without the `max-instances` precondition is a failure, not a refusal to expand.
    @Test func onlyMaxInstancesIsTooManyInstances() async throws {
        func client(_ body: String, status: Int) -> CalDAVClient {
            CalDAVClient(sessionURL: URL(string: "https://jmap.example.test/session")!,
                         credentials: Credentials(Credential(accessToken: "t"), transport: Answer(body, status: status)),
                         transport: Answer(body, status: status))
        }
        let window = DateInterval(start: Date(timeIntervalSince1970: 0), duration: 86_400)
        let refused = client("<d:error xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\"><c:max-instances/></d:error>", status: 403)
        await #expect(throws: CalDAVClient.Failure.tooManyInstances) {
            _ = try await refused.multiget(ScriptedDAV.calendar, hrefs: ["\(ScriptedDAV.calendar)a.ics"], expand: window)
        }
        let full = client("<d:error xmlns:d=\"DAV:\"><d:quota-not-exceeded/></d:error>", status: 507)
        await #expect(throws: CalDAVClient.Failure.status(507)) {
            _ = try await full.multiget(ScriptedDAV.calendar, hrefs: ["\(ScriptedDAV.calendar)a.ics"], expand: window)
        }
    }

    /// A transport that answers every request the same way.
    final class Answer: HTTPTransport, Sendable {
        let body: String, status: Int
        init(_ body: String, status: Int) { self.body = body; self.status = status }
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        func download(_ request: URLRequest) async throws -> (URL, HTTPURLResponse) { throw URLError(.unsupportedURL) }
    }
}

extension Review12UITests {
    /// A pasted-token account whose removal a quit cut off has no grant to revoke: its push registration is
    /// destroyed at the next launch before its files go, and the removal waits while the server can't be told.
    @Test func aCutOffRemovalDestroysItsPushRegistration() async throws {
        let server = FakeJMAPServer()
        server.with { $0.apnsCapability = true }
        let registry = AccountRegistry(root: dir, keychainService: "net.alexmiller.courier.tests")
        let record = try await registry.add(sessionURL: server.sessionURL, token: "t", transport: server)
        let ctx = try registry.makeContext(record, transport: server)
        let token = PushToken(deviceToken: Data(repeating: 0xab, count: 32), bundleId: "net.alexmiller.courier", environment: "sandbox", name: "Duo")
        try await ctx.registerPush(token, level: .all)
        try await ctx.close()
        #expect(server.with { $0.pushDevices.count } == 1)
        try registry.markRemoving(record.id)
        server.with { $0.offline = true }
        #expect(await registry.finishRemovals(transport: server) == [record.id])
        #expect(registry.load().count == 1)
        server.with { $0.offline = false }
        #expect(await registry.finishRemovals(transport: server).isEmpty)
        #expect(server.with { $0.pushDevices.isEmpty })
        #expect(registry.load().isEmpty)
    }
}

extension Review11AlertTests {
    /// Off reaches the extension's list at once, before any network, and a signed-out account says why the server
    /// wasn't told.
    @Test @MainActor func offOnASignedOutAccountUpdatesTheListAndSaysSo() async throws {
        let ctx = try AccountContext(id: "acct-a", directory: dir.appending(path: "acct-a"),
                                     client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server), signedOut: true)
        try ctx.mail.write { try $0.setMeta("server.accountId", "acct") }
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        let center = try center(app)
        center.levels[model.id] = .all
        await center.writeDirectory()
        #expect(PushDirectory.load(from: center.directoryURL).accounts.first?.alerts == true)
        await center.setLevel(.off, for: model).value
        #expect(PushDirectory.load(from: center.directoryURL).accounts.first?.alerts == false)
        #expect(center.problems[model.id] != nil)
        UserDefaults.standard.removeObject(forKey: AlertCenter.levelKey(model.id))
        await ctx.stop()
    }

    /// Done on an alert whose message hasn't synced (offline) leaves the thread's older mail alone.
    @Test @MainActor func doneWithoutTheAlertsMessageChangesNothing() async throws {
        let old = server.deliver(subject: "Earlier", at: t0, thread: "t1")
        let ctx = try context()
        try ctx.mail.write { try $0.setMeta("server.accountId", "acct") }
        await ctx.requestSync()
        await ctx.waitForSync()
        server.with { $0.offline = true }
        let app = AppState(preset: (record, ctx))
        let center = try center(app)
        let push = AlertPayload(accountId: "acct", emailId: "e-new", threadId: "t1", kind: .contact, localAccountId: "acct-a")
        await center.handle(action: AlertAction.done, payload: push)
        let boxes = try ctx.mail.read { try $0.messages(inThread: "t1") }.first { $0.id == old }?.mailboxIds
        #expect(boxes == ["mb-inbox"])
        await ctx.stop()
    }
}
