import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Review round 9: sync, the outbox, the store, lanes, accounts and the iPhone lifecycle.
@Suite struct Review9SyncTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-r9sync-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    func context(_ transport: (any HTTPTransport)? = nil) throws -> AccountContext {
        try AccountContext(id: "r9sync", directory: dir,
                           client: JMAPClient(sessionURL: server.sessionURL, token: "synthetic", transport: transport ?? server))
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    func thread(_ ctx: AccountContext, _ emailId: String) throws -> String {
        try #require(try ctx.mail.read { try String.fetchOne($0, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [emailId]) })
    }

    func lanes(_ ctx: AccountContext, _ thread: String) throws -> Set<String> {
        Set(try ctx.mail.read { try String.fetchAll($0, sql: "SELECT mailbox_id FROM thread_mailbox WHERE thread_id = ? AND mailbox_id LIKE 'lane:%'",
                                                    arguments: [thread]) })
    }

    // MARK: Accounts

    /// work.sqlite is backed up and mail.sqlite isn't, and only mail.sqlite recorded the server account: restored
    /// work could be replayed against whichever account the session named next.
    @Test func restoredWorkKeepsItsServerAccount() async throws {
        server.deliver(subject: "Mine", at: t0)
        do {
            let ctx = try context()
            await sync(ctx)
            #expect(try ctx.storedServerAccountId() == "acct")
            try await ctx.close()
        }
        // A restore brings back work/ but not cache/.
        try FileManager.default.removeItem(at: dir.appending(path: "cache"))
        server.with { $0.primaryAccount = "acct-other" }
        let ctx = try context()
        #expect(try ctx.storedServerAccountId() == "acct")
        #expect(await ctx.client.pinnedAccountId == "acct")
        await sync(ctx)
        guard case .failed = await ctx.status else { Issue.record("status \(await ctx.status)"); return }
        try await ctx.close()
    }

    /// A session can advertise submission because another account has it: the mail account's sync must not call
    /// submission methods on an account without them.
    @Test func firstSyncSkipsSubmissionMethodsTheMailAccountLacks() async throws {
        server.with { $0.submissionAccount = "acct-send" }
        server.deliver(subject: "Hello", at: t0)
        let ctx = try context()
        await sync(ctx)
        #expect(await ctx.status == .idle)
        let methods = server.with { $0.requests }.flatMap { $0 }
        #expect(!methods.contains { $0.hasPrefix("Identity/") || $0.hasPrefix("EmailSubmission/") })
        #expect(try ctx.mail.read { try $0.mailboxId(role: "inbox") } == "mb-inbox")
        try await ctx.close()
    }

    // MARK: Undo

    /// Undo checked only this device's copy: a move another device made since was overwritten, leaving the message in
    /// two mailboxes.
    @Test func anUndoLeavesALaterMoveFromAnotherDevice() async throws {
        server.with { $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        let id = server.deliver(subject: "Plan", at: t0)
        let ctx = try context()
        await sync(ctx)
        let record = try #require(try await ctx.archive(threadIds: [try thread(ctx, id)]))
        await ctx.waitForSync()
        #expect(server.with { $0.emails[id]?.mailboxIds } == ["mb-archive"])
        // Another device moves it from Archive to Trash; this one hasn't seen it.
        server.with { $0.emails[id]?.mailboxIds = ["mb-trash"] }
        try await ctx.undo(record)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[id]?.mailboxIds } == ["mb-trash"])
        #expect(try ctx.mail.read { try $0.mailboxes(id) } == ["mb-trash"])
        try await ctx.close()
    }

    /// An undo that still holds on the server goes out as before.
    @Test func anUndoThatStillHoldsGoesOut() async throws {
        let id = server.deliver(subject: "Plan", at: t0)
        let ctx = try context()
        await sync(ctx)
        let record = try #require(try await ctx.archive(threadIds: [try thread(ctx, id)]))
        await ctx.waitForSync()
        try await ctx.undo(record)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[id]?.mailboxIds } == ["mb-inbox"])
        try await ctx.close()
    }

    // MARK: Push

    /// Answers every request with 503.
    struct Busy: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// A refresh that failed for a reason that says nothing about the grant parked push as revoked, with no retry.
    @Test func aTransientRefreshFailureIsNotARevokedGrant() async throws {
        let c = Credential(accessToken: "old", refreshToken: "r", clientId: "c", tokenEndpoint: URL(string: "https://mail.example.test/oauth/token"))
        let creds = Credentials(c, transport: Busy())
        #expect(await PushConnection.afterRefusal(token: "old", credentials: creds, refreshedLast: false) == .none)
    }

    // MARK: Lifecycle

    /// A sync that failed while the app was suspended scheduled a retry that ran in the background.
    @Test func aSuspendedAccountSchedulesNoRetry() async throws {
        let ctx = try context()
        server.with { $0.offline = true }
        await ctx.suspend(step: 1)
        await sync(ctx)
        #expect(await ctx.retryTask == nil)
        await ctx.resume(step: 2)
        #expect(await ctx.suspended == false)
        await ctx.stop()
    }

    /// Out of background time for a suspend that a resume has overtaken: the resume's sync is left alone.
    @Test func runningOutOfTimeForAnOldSuspendLeavesTheResumesSync() async throws {
        server.deliver(subject: "Hello", at: t0)
        let ctx = try context()
        await sync(ctx)
        await ctx.suspend(step: 1)
        await ctx.resume(step: 2)
        await ctx.waitForSync()
        server.with { $0.slow["Email/changes"] = .milliseconds(300) }
        await ctx.requestSync()
        try await Task.sleep(for: .milliseconds(50))
        await ctx.outOfBackgroundTime(step: 1)
        await ctx.waitForSync()
        #expect(await ctx.status == .idle)
        await ctx.stop()
    }

    // MARK: Lanes

    /// The migration replaced "only here" along with a former default rule, dropping a user's choice.
    @Test func laneMigrationKeepsAChangedOnlyHere() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appending(path: "mail.sqlite").path
        let first = try MailStore(path: path)
        let held = [
            Lane(id: "pitches", name: "Pitches", rule: "identity:fund.example.test and not from:known", onlyHere: false),
            Lane(id: "dev", name: "Dev", rule: "from:@github.com or from:@gitlab.com or from:@sentry.io or from:@cloudflare.com"),
        ]
        try first.write { db in
            try db.setMeta(MetaKey.lanes, String(decoding: try JSONEncoder.jmap.encode(held), as: UTF8.self))
            try db.setMeta(MetaKey.laneDefaults, "2")
        }
        try first.close()
        let store = try MailStore(path: path)
        let lanes = try store.read { try $0.lanes() }
        #expect(lanes == held)
        try store.close()
    }

    /// A lane hidden on this device claimed its threads, so they showed in no list.
    @Test func aHiddenLaneClaimsNothing() {
        let facts = MessageFacts(from: "news@example.test", recipients: ["me@example.test"], cc: [], mailboxes: ["mb-inbox"], keywords: [],
                                 listId: "<news.example.test>", hasUnsubscribe: false, precedence: nil, autoSubmitted: nil, isReply: false)
        let context = RuleContext(mailboxNames: [:], mailboxRoles: [:], identities: []) { _ in false }
        let hidden = CompiledLanes([Lane(id: "news", name: "News", rule: "fact:list", onlyHere: true, mac: .hidden, iPhone: .hidden)])
        #expect(hidden.place([facts], context) == [Lane.other.id])
        let shown = CompiledLanes([Lane(id: "news", name: "News", rule: "fact:list", onlyHere: true)])
        #expect(shown.place([facts], context) == ["news"])
    }

    /// `fact:code` matches sure server-detected sign-in codes and ignores probable ones.
    @Test func aCodeLaneHoldsSignInCodes() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let s = try MailStore(path: dir.appending(path: "mail.sqlite").path)
        try s.write { db in
            try db.upsertMailbox(MailboxDTO(id: "mb-inbox", name: "Inbox", parentId: nil, role: "inbox", sortOrder: 0, totalEmails: 0, unreadEmails: 0))
            try db.setMeta(MetaKey.lanes, String(decoding: try JSONEncoder.jmap.encode([Lane(id: "codes", name: "Codes", rule: "fact:code")]), as: UTF8.self))
            let items: [(String, String, String, TriageDTO?)] = [
                ("code", "Your sign-in code", "Code 482913", TriageDTO(importance: "high", keyFacts: [KeyFactDTO(kind: "code", value: "482913")])),
                ("prob", "Maybe a code", "999888", TriageDTO(importance: "normal", keyFacts: [KeyFactDTO(kind: "code", value: "999888", confidence: "probable")])),
                ("plain", "Lunch", "See you at noon", nil),
            ]
            for (id, subject, preview, triage) in items {
                let e = EmailDTO(id: id, threadId: "t-\(id)", mailboxIds: ["mb-inbox": true], keywords: [:], receivedAt: t0,
                                 from: [EmailAddress(email: "codes@service.test")], to: [EmailAddress(email: "me@example.test")],
                                 subject: subject, preview: preview, triage: triage)
                try db.rebuildThreads([try db.upsertEmail(e)])
            }
        }
        func placed(_ t: String) throws -> Set<String> {
            Set(try s.read { try String.fetchAll($0, sql: "SELECT mailbox_id FROM thread_mailbox WHERE thread_id = ? AND mailbox_id LIKE 'lane:%'",
                                                 arguments: [t]) })
        }
        #expect(try placed("t-code") == ["lane:codes"])
        #expect(try placed("t-prob") == ["lane:other"])
        #expect(try placed("t-plain") == ["lane:other"])
        try s.close()
    }

    /// Clear all expanded its threads to whatever was in the inbox when the command ran, a reply that came after
    /// the tap included.
    @Test func clearAllArchivesOnlyTheMessagesThereWhenTapped() async throws {
        let first = server.deliver(subject: "Plan", at: t0, thread: "tp")
        let ctx = try context()
        await sync(ctx)
        let snapshot = try ctx.inboxEmailIds(threadIds: ["tp"])
        let reply = server.deliver(subject: "Re: Plan", at: t0 + 60, thread: "tp")
        await sync(ctx)
        try await ctx.archive(threadIds: ["tp"], only: snapshot)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[first]?.mailboxIds } == ["mb-archive"])
        #expect(server.with { $0.emails[reply]?.mailboxIds } == ["mb-inbox"])
        try await ctx.close()
    }

    /// Full reconciliation learned a new recipient from a Sent message but placed only that message's thread, so an
    /// inbox thread from the same person stayed out of Important.
    @Test func reconcilingAfterACompactedLogPlacesAKnownSendersThread() async throws {
        let inbound = server.deliver(subject: "Hi", from: "erin@example.test", at: t0)
        let ctx = try context()
        await sync(ctx)
        let t = try thread(ctx, inbound)
        #expect(!(try lanes(ctx, t)).contains("lane:important"))
        server.deliver(subject: "Re: Hi", from: "me@example.test", to: ["erin@example.test"], at: t0 + 60, thread: "t-sent", mailbox: "mb-sent")
        server.with { $0.compactedThrough = $0.seq }
        await sync(ctx)
        #expect(try lanes(ctx, t).contains("lane:important"))
        try await ctx.close()
    }

    // MARK: The list

    /// A list that opened empty took every thread first sync stored, re-sorting the whole mailbox on the main actor.
    @Test @MainActor func aListThatStartedEmptyGrowsNoFurtherThanAPage() async throws {
        for i in 0..<(AccountModel.pageSize + 60) { server.deliver(subject: "M\(i)", at: t0 + Double(i)) }
        let ctx = try context()
        let model = AccountModel(record: AccountRecord(id: "r9", sessionURL: server.sessionURL, username: "me@example.test", name: "n"), context: ctx)
        model.start()
        for _ in 0..<1000 where model.rows.count < AccountModel.pageSize { try await Task.sleep(for: .milliseconds(5)) }
        await ctx.waitForSync()
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.rows.count == AccountModel.pageSize)
        #expect(model.hasMore)
        model.loadMore()
        #expect(model.rows.count == AccountModel.pageSize + 60)
        await ctx.stop()
    }

    /// Undo selected the thread it brought back even when the list on screen was another mailbox.
    @Test @MainActor func undoSelectsTheThreadOnlyInTheListItReturnsTo() async throws {
        let id = server.deliver(subject: "Plan", at: t0)
        let ctx = try context()
        await sync(ctx)
        let t = try thread(ctx, id)
        let model = AccountModel(record: AccountRecord(id: "r9", sessionURL: server.sessionURL, username: "me@example.test", name: "n"), context: ctx)
        // The Mac, where selecting only moves the focus bar. On the iPhone selecting opens and reads, so Undo selects
        // nothing (review round 11).
        model.readsOnSelect = false
        model.selectedMailbox = .role("inbox")
        model.selection = t
        model.archiveSelection()
        await model.settle()
        model.selectedMailbox = .role("sent")
        model.undo()
        await model.settle()
        #expect(model.selection == nil)

        model.selectedMailbox = .role("inbox")
        model.selection = t
        model.archiveSelection()
        await model.settle()
        model.undo()
        await model.settle()
        #expect(model.selection == t)

        model.readsOnSelect = true
        model.archiveSelection()
        await model.settle()
        model.undo()
        await model.settle()
        #expect(model.selection == nil)
        await ctx.stop()
    }
}
