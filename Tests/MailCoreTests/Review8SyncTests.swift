import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Review round 8: sync, the outbox, the store, lanes, accounts and the iPhone lifecycle.
@Suite struct Review8SyncTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-r8sync-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    func context(_ transport: (any HTTPTransport)? = nil) throws -> AccountContext {
        try AccountContext(id: "r8sync", directory: dir,
                           client: JMAPClient(sessionURL: server.sessionURL, token: "synthetic", transport: transport ?? server))
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    func lanes(_ ctx: AccountContext, _ thread: String) throws -> Set<String> {
        Set(try ctx.mail.read { try String.fetchAll($0, sql: "SELECT mailbox_id FROM thread_mailbox WHERE thread_id = ? AND mailbox_id LIKE 'lane:%'",
                                                    arguments: [thread]) })
    }

    // MARK: The v3 migration

    /// A store last opened by a build at v2, with mail in it, opens: placing threads in lanes waits for the columns
    /// later migrations add.
    @Test func aPopulatedV2StoreOpens() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appending(path: "mail.sqlite").path
        do {
            let old = try DatabaseQueue(path: path)
            try MailStore.migrator.migrate(old, upTo: "v2")
            try old.write { db in
                try db.execute(sql: """
                    INSERT INTO mailbox (id, name, role) VALUES ('mb-inbox', 'Inbox', 'inbox'), ('mb-sent', 'Sent', 'sent');
                    INSERT INTO email (id, thread_id, received_at, from_email, to_json, subject)
                        VALUES ('e1', 't1', 1780000000, 'dana@example.test', '[{"email":"me@example.test"}]', 'Lunch'),
                               ('e2', 't2', 1779990000, 'me@example.test', '[{"email":"dana@example.test"}]', 'Hi');
                    INSERT INTO email_mailbox (email_id, mailbox_id) VALUES ('e1', 'mb-inbox'), ('e2', 'mb-sent');
                    INSERT INTO thread_row (thread_id, latest_at, subject, preview, participants, message_count, unread_count,
                                            flagged, has_draft, has_attachment)
                        VALUES ('t1', 1780000000, 'Lunch', '', 'Dana', 1, 1, 0, 0, 0);
                    INSERT INTO thread_mailbox (mailbox_id, thread_id, latest_at) VALUES ('mb-inbox', 't1', 1780000000);
                    """)
            }
            try old.close()
        }
        let store = try MailStore(path: path)
        let placed = Set(try store.read { try String.fetchAll($0, sql: "SELECT mailbox_id FROM thread_mailbox WHERE thread_id = 't1'") })
        #expect(placed == ["mb-inbox", "lane:important"])
        #expect(try store.read { try String.fetchAll($0, sql: "SELECT email FROM known_address") } == ["dana@example.test"])
        try store.close()
    }

    // MARK: Staying current

    func category(_ ctx: AccountContext, _ id: String) throws -> String? {
        try ctx.mail.read { try String.fetchOne($0, sql: "SELECT category FROM email WHERE id = ?", arguments: [id]) }
    }

    /// The server triages a message again: its category reaches the stored message and its thread changes lanes,
    /// through `/changes` and through a full listing alike. The triage is asked for under the extension's capability.
    @Test(arguments: [false, true]) func aReTriageMovesTheThread(compacted: Bool) async throws {
        server.with { $0.triage = true }
        let id = server.deliver(subject: "Weekly", from: "news@example.test", at: t0)
        server.with { $0.emails[id]?.triage = ["importance": "low", "category": "marketing"] }
        let ctx = try context()
        // Marketing is optional. Exercise re-triage with that split enabled on this device.
        let marketing = Lane(id: "marketing", name: "Marketing", rule: "category:marketing", onlyHere: true)
        try await ctx.setLanes(Lane.defaults + [marketing], sync: false)
        await sync(ctx)
        #expect(try category(ctx, id) == "marketing")
        let thread = try #require(try ctx.mail.read { try String.fetchOne($0, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [id]) })
        #expect(try lanes(ctx, thread) == ["lane:marketing"])

        server.setTriage(id, ["importance": "normal", "category": "person"])
        if compacted { server.compactLog() }
        await sync(ctx)
        #expect(try category(ctx, id) == "person")
        #expect(try lanes(ctx, thread) == ["lane:other"])
        #expect(server.with { $0.usings }.contains { $0.contains(Capability.triage) })
    }

    /// A server that lists fewer ids than asked and gets few objects at once is read to the end, at first sync and
    /// through `/changes`.
    @Test func smallServerLimitsAreKept() async throws {
        server.with { $0.maxObjectsInGet = 3; $0.maxQueryLimit = 2 }
        for i in 0..<9 { server.deliver(subject: "Old \(i)", at: t0 - Double(i) * 3600) }
        let ctx = try context()
        await sync(ctx)
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM email") } == 9)

        for i in 0..<7 { server.deliver(subject: "New \(i)", at: t0 + Double(i + 1) * 60) }
        await sync(ctx)
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM email") } == 16)
    }

    /// A submission listing that keeps moving under its pages replaces nothing: the stored sends stay until a listing
    /// holds still.
    @Test func aMovingSubmissionListingKeepsTheStoredSends() async throws {
        server.with { $0.maxObjectsInGet = 2 }
        let ctx = try context()
        await sync(ctx)
        server.with { s in
            for i in 1...3 {
                s.submissions["s\(i)"] = ("e\(i)", "id-me")
                FakeJMAPServer.log(&s, "EmailSubmission", "s\(i)")
            }
        }
        await sync(ctx)
        let stored = { try ctx.mail.read { try String.fetchAll($0, sql: "SELECT id FROM submission ORDER BY id") } }
        #expect(try stored() == ["s1", "s2", "s3"])

        server.with { $0.submissionsMove = true }
        server.compactLog()
        await sync(ctx)
        #expect(try stored() == ["s1", "s2", "s3"])
    }

    /// A draft that moves into Sent teaches its recipients, so their inbox threads become important (`from:known`).
    @Test func aDraftMovedIntoSentTeachesItsRecipients() async throws {
        let theirs = server.deliver(subject: "Intro", from: "kim@example.test", at: t0)
        let draft = server.deliver(subject: "Re: Intro", from: "me@example.test", to: ["kim@example.test"], at: t0 + 60,
                                   mailbox: "mb-drafts")
        let ctx = try context()
        await sync(ctx)
        let thread = try #require(try ctx.mail.read { try String.fetchOne($0, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [theirs]) })
        #expect(try lanes(ctx, thread) == ["lane:other"])

        server.setMailboxes(draft, ["mb-sent"])
        await sync(ctx)
        #expect(try ctx.mail.read { try String.fetchAll($0, sql: "SELECT email FROM known_address") } == ["kim@example.test"])
        #expect(try lanes(ctx, thread) == ["lane:important"])
    }

    /// An identity change that leaves the addresses alone (a new name or signature) places no thread again.
    @Test func anIdentityChangeThatKeepsTheAddressesLeavesLanesAlone() async throws {
        server.deliver(subject: "Hello", at: t0)
        let ctx = try context()
        await sync(ctx)
        // A marker that only a full placing of every thread removes.
        try ctx.mail.write { try $0.execute(sql: "INSERT INTO thread_mailbox (mailbox_id, thread_id, latest_at) VALUES ('lane:marker', 'tx', 0)") }
        server.with { FakeJMAPServer.log(&$0, "Identity", "id-me") }
        await sync(ctx)
        #expect(try lanes(ctx, "tx") == ["lane:marker"])

        server.with { s in
            s.moreIdentities = [("id-2", "other@example.test")]
            FakeJMAPServer.log(&s, "Identity", "id-2")
        }
        await sync(ctx)
        #expect(try lanes(ctx, "tx").isEmpty)
    }

    /// A draft create whose answer was lost is looked for among the newest drafts, no more than one get takes.
    @Test func aLostDraftIsFoundAmongManyDrafts() async throws {
        server.with { $0.maxObjectsInGet = 3 }
        for i in 0..<5 { server.deliver(subject: "Old draft \(i)", from: "me@example.test", at: t0 - Double(i) * 60, mailbox: "mb-drafts") }
        let ctx = try context()
        await sync(ctx)
        let d = Draft(to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "v1")
        try await ctx.saveDraftLocally(d)
        server.with { $0.dropAfter = ["Email/set"] }
        await #expect(throws: JMAPError.self) { try await ctx.syncDraft(d.id) }
        server.with { $0.dropAfter = [] }
        let synced = try #require(try await ctx.syncDraft(d.id))
        let mine = server.with { $0.emails.values.filter { $0.mailboxIds.contains("mb-drafts") && $0.subject == "Hi" } }
        #expect(mine.map(\.id) == [synced.serverEmailId])
    }
    // MARK: Undo

    func mailboxes(_ ctx: AccountContext, _ id: String) throws -> Set<String> {
        Set(try ctx.mail.read { try String.fetchAll($0, sql: "SELECT mailbox_id FROM email_mailbox WHERE email_id = ?", arguments: [id]) })
    }

    /// Undo takes back only what the action changed: a message already in Archive stays there after undoing Done, one
    /// already in the inbox stays after undoing Move to Inbox, and a message already starred stays starred.
    @Test func undoLeavesWhatTheActionDidNotChange() async throws {
        let both = server.deliver(subject: "Filed twice", at: t0)
        server.setMailboxes(both, ["mb-inbox", "mb-archive"])
        // An older message starred already, under the newest that the star goes on.
        let starred = server.deliver(subject: "Starred", at: t0 + 60, thread: "t-star")
        server.setKeyword(starred, "$flagged", true)
        let newest = server.deliver(subject: "Re: Starred", at: t0 + 120, thread: "t-star")
        let ctx = try context()
        await sync(ctx)
        let thread = { (id: String) in try #require(try ctx.mail.read { try String.fetchOne($0, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [id]) }) }

        let done = try #require(try await ctx.archive(threadIds: [try thread(both)]))
        #expect(try mailboxes(ctx, both) == ["mb-archive"])
        try await ctx.undo(done)
        #expect(try mailboxes(ctx, both) == ["mb-inbox", "mb-archive"])

        let back = try #require(try await ctx.moveToInbox(threadIds: [try thread(both)]))
        #expect(try mailboxes(ctx, both) == ["mb-inbox"])
        try await ctx.undo(back)
        #expect(try mailboxes(ctx, both) == ["mb-inbox", "mb-archive"])

        let flagged = { (id: String) in try ctx.mail.read { try Bool.fetchOne($0, sql: "SELECT flagged FROM email WHERE id = ?", arguments: [id]) } }
        let star = try #require(try await ctx.setFlagged(threadId: try thread(starred), true))
        #expect(try flagged(newest) == true)
        try await ctx.undo(star)
        #expect(try flagged(newest) == false)
        #expect(try flagged(starred) == true)
    }
    // MARK: Transient method errors

    /// A server that answers `serverUnavailable` keeps the command: it stays applied here and goes out once the server
    /// can take it. A definitive refusal is still rolled back (`aMethodErrorOnTheOutboxDoesNotStopSync`).
    @Test(arguments: ["serverUnavailable", "serverPartialFail"]) func aTransientMethodErrorKeepsTheCommand(type: String) async throws {
        let id = server.deliver(subject: "x", at: t0)
        let ctx = try context()
        await sync(ctx)
        let thread = try #require(try ctx.mail.read { try String.fetchOne($0, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [id]) })
        server.with { $0.methodErrors["Email/set"] = type }
        try await ctx.archive(threadIds: [thread])
        await ctx.waitForSync()
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 1)
        #expect(try mailboxes(ctx, id) == ["mb-archive"])
        #expect(await ctx.status == .syncing("Waiting for the server"))

        server.with { $0.methodErrors = [:] }
        await sync(ctx)
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
        #expect(server.with { $0.emails[id]?.mailboxIds } == ["mb-archive"])
    }

    // MARK: Opening

    /// A store from before the cache/ and work/ split that can't be moved stops the account from opening, rather
    /// than opening an empty store in its place; the next open moves it.
    @Test func aFlatStoreThatCannotMoveIsNotReplacedByAnEmptyOne() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let flat = dir.appending(path: "work.sqlite")
        do { try WorkStore(path: flat.path).save(Draft(subject: "Kept", body: "Unsent")) }
        try fm.setAttributes([.immutable: true], ofItemAtPath: flat.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: flat.path) }
        #expect(throws: (any Error).self) { _ = try context() }

        try fm.setAttributes([.immutable: false], ofItemAtPath: flat.path)
        let ctx = try context()
        #expect(try ctx.work.drafts().map(\.subject) == ["Kept"])
        #expect(!fm.fileExists(atPath: flat.path))
    }

    /// The store records the server account its mail came from. A session naming another one, such as a rebuilt
    /// server's, is refused: nothing is sent to it and nothing from it is stored.
    @Test func aStoreIsNeverResumedAgainstAnotherServerAccount() async throws {
        let id = server.deliver(subject: "Mine", at: t0)
        do {
            let ctx = try context()
            #expect(try ctx.storedServerAccountId() == nil)
            await sync(ctx)
            #expect(try ctx.storedServerAccountId() == "acct")
            try await ctx.close()
        }
        server.with { $0.primaryAccount = "acct-rebuilt" }
        let later = server.deliver(subject: "Theirs", at: t0 + 60)
        let ctx = try context()
        let thread = try #require(try ctx.mail.read { try String.fetchOne($0, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [id]) })
        try await ctx.archive(threadIds: [thread])
        await ctx.waitForSync()
        guard case .failed = await ctx.status else { Issue.record("status \(await ctx.status)"); return }
        #expect(server.with { $0.emails[id]?.mailboxIds } == ["mb-inbox"])
        #expect(try ctx.mail.read { try Bool.fetchOne($0, sql: "SELECT 1 FROM email WHERE id = ?", arguments: [later]) } == nil)
        #expect(try ctx.storedServerAccountId() == "acct")
    }

    // MARK: Push

    /// Refuses every request with 401.
    struct Refusing: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// A session request refused as unauthorized means the grant is gone: push waits for a reconnect instead of
    /// retrying on its backoff.
    @Test func pushTreatsARefusedSessionAsRevoked() async throws {
        let client = JMAPClient(sessionURL: server.sessionURL, token: "synthetic", transport: Refusing())
        let push = PushConnection(client: client) { _ in }
        await push.start()
        let deadline = ContinuousClock.now + .seconds(5)
        while await push.state != .revoked, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await push.state == .revoked)
        await push.stop()
    }
}
