import Foundation
import GRDB
import Testing
@testable import MailCore

/// Review round 12 findings on sending, the outbox, sync and the context's lifecycle (design.md "Drafts", "Sending",
/// "Optimistic actions", "Staying current", "Accounts").
@Suite struct Review13SendingTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-r13s-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    let dana = [EmailAddress(email: "dana@example.test")]

    func open() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    func context() async throws -> AccountContext {
        let ctx = try open()
        await sync(ctx)
        return ctx
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    func saved(_ ctx: AccountContext, body: String = "Hello") async throws -> Draft {
        let d = Draft(to: dana, subject: "Hi", body: body)
        try await ctx.saveDraftLocally(d)
        return d
    }

    /// Another device sends the server Email `id` and files it in Sent.
    func sendElsewhere(_ id: String) {
        server.with { s in
            s.submissions["s-other"] = (id, "id-me")
            FakeJMAPServer.log(&s, "EmailSubmission", "s-other")
            s.emails[id]?.mailboxIds = ["mb-sent"]
            s.emails[id]?.keywords.remove("$draft")
            FakeJMAPServer.log(&s, "Email", id)
        }
    }

    func waitFor(_ method: String) async throws {
        for _ in 0..<400 where !server.with({ $0.requests.contains { $0.contains(method) } }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(server.with { $0.requests.contains { $0.contains(method) } })
    }

    /// A draft whose create's answer was lost: the copy landed on the server. Returns the landed copy.
    func lostCreate(_ ctx: AccountContext, _ d: Draft) async throws -> String {
        server.with { $0.dropAfter = ["Email/set"] }
        await #expect(throws: (any Error).self) { try await ctx.syncDraft(d.id) }
        server.with { $0.dropAfter = [] }
        return try #require(server.with { s in s.emails.values.first { $0.subject == "Hi" }?.id })
    }

    // MARK: Codex P1 2: the lost-create lookup reads a complete listing

    /// A message deleted between the lookup's pages shifts the sent copy behind the next position: the lookup starts
    /// over when the listing's `queryState` moves, finds it, and holds.
    @Test func aDeletionBetweenLookupPagesStillFindsTheSentCopy() async throws {
        server.with { $0.maxObjectsInGet = 2 }
        let ctx = try await context()
        let d = try await saved(ctx)
        let landed = try await lostCreate(ctx, d)
        sendElsewhere(landed)
        // Newer than the landed copy, so they fill the first page.
        let newest = server.deliver(subject: "n2", at: Date().addingTimeInterval(7200))
        server.deliver(subject: "n1", at: Date().addingTimeInterval(3600))
        server.with { $0.destroyAfterFirstPage = [newest] }
        let held = try await ctx.send(draftId: d.id)
        #expect(held.state == .held)
        #expect(held.emailId == landed)
        #expect(server.with { Array($0.submissions.keys) } == ["s-other"])
        await ctx.stop()
    }

    /// A listing that keeps moving proves nothing: the send holds and the lost create stays on record.
    @Test func aLookupThatKeepsMovingHoldsAndKeepsTheRecord() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        _ = try await lostCreate(ctx, d)
        server.with { $0.afterQueriesMove = true }
        let held = try await ctx.send(draftId: d.id)
        #expect(held.state == .held)
        #expect(server.with { $0.submissions.isEmpty })
        #expect(try ctx.work.draft(d.id)?.lostCreates?.isEmpty == false)
        await ctx.stop()
    }

    // MARK: AGY P1 2: the record stays until the send is written

    /// A send cut off after the lookup but before it is recorded waits with the lost create still on record, so its
    /// retry looks again.
    @Test func aSendCutOffAfterTheLookupKeepsTheLostCreate() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        _ = try await lostCreate(ctx, d)
        server.with { $0.offlineAfterAfterQuery = true }
        let queued = try await ctx.send(draftId: d.id)
        #expect(queued.state == .queued)
        #expect(try ctx.work.draft(d.id)?.lostCreates?.isEmpty == false)
        let looked = server.with { s in s.requests.filter { $0.contains("Email/query") }.count }
        server.with { $0.offline = false }
        await sync(ctx)
        #expect(server.with { s in s.requests.filter { $0.contains("Email/query") }.count } > looked)
        #expect(server.with { $0.submissions.count } == 1)
        #expect(try ctx.work.intents().isEmpty)
        await ctx.stop()
    }

    // MARK: Codex P1 3: a held send is resolved against the server

    /// The server held a send, and another device released it since: the cache read at the last sync says `sending`,
    /// and Send Now follows that submission instead of sending again.
    @Test func sendNowOnAHeldSendReleasedElsewhereSendsNothing() async throws {
        server.with { $0.outbound = true }
        let ctx = try await context()
        let d = try await saved(ctx)
        let sub = try #require(try await ctx.send(draftId: d.id).submissionId)
        server.with { s in s.sendStates[sub] = ("held", nil, nil); FakeJMAPServer.log(&s, "EmailSubmission", sub) }
        await sync(ctx)
        let held = try #require(try ctx.work.intents().first)
        #expect(held.state == .held)
        server.with { s in s.sendStates[sub] = ("sending", nil, nil); FakeJMAPServer.log(&s, "EmailSubmission", sub) }
        await sync(ctx)
        #expect(try ctx.work.intents().first?.state == .held)
        let after = try await ctx.resend(intentId: held.id)
        #expect(after.state == .submitted)
        #expect(server.with { $0.submissions.count } == 1)
        #expect(server.with { $0.canceled.isEmpty })
        await ctx.stop()
    }

    /// Keep as Draft with no cached copy of the held submission still cancels it on the server.
    @Test func keepAsDraftOnAHeldSendWithNoCacheCancelsIt() async throws {
        server.with { $0.outbound = true }
        let ctx = try await context()
        let d = try await saved(ctx)
        let sub = try #require(try await ctx.send(draftId: d.id).submissionId)
        server.with { s in s.sendStates[sub] = ("held", nil, nil); FakeJMAPServer.log(&s, "EmailSubmission", sub) }
        await sync(ctx)
        let held = try #require(try ctx.work.intents().first)
        try ctx.mail.write { db in try db.execute(sql: "DELETE FROM submission") }
        #expect(try await ctx.dismiss(intentId: held.id) != nil)
        #expect(server.with { $0.canceled } == [sub])
        await ctx.stop()
    }

    // MARK: AGY P2 4: Send Now offline

    /// Send Now on a held send while offline waits with the user's decision: back online it goes, not held again.
    @Test func sendNowOfflineKeepsTheDecision() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let first = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        await ctx.waitForSync()
        var edited = d
        edited.body = "Hello, edited"
        try await ctx.saveDraftLocally(edited)
        server.destroy(first)
        _ = try await ctx.syncDraft(d.id)
        let held = try await ctx.send(draftId: d.id)
        #expect(held.state == .held)
        server.with { $0.offline = true }
        let queued = try await ctx.resend(intentId: held.id)
        #expect(queued.state == .queued)
        server.with { $0.offline = false }
        await sync(ctx)
        #expect(server.with { $0.submissions.count } == 1)
        #expect(try ctx.work.intents().isEmpty)
        await ctx.stop()
    }

    // MARK: Codex P2, AGY P1 1: Undo after an archive whose answer was lost

    /// The archive landed, its answer was lost, and another device trashed the message: Undo leaves it in Trash.
    @Test func undoOfALostArchiveLeavesAnotherDevicesTrash() async throws {
        server.with { $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        let ctx = try await context()
        server.with { $0.dropAfter = ["Email/set"] }
        let record = try #require(try await ctx.archive(threadIds: ["t1"]))
        await ctx.waitForSync()
        server.with { $0.dropAfter = [] }
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-archive"])
        server.setMailboxes(a, ["mb-trash"])
        try await ctx.undo(record)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-trash"])
        await ctx.stop()
    }

    /// The archive never landed: Undo still leaves the message in the Inbox, and nothing archives it later.
    @Test func undoOfAnArchiveThatNeverLandedKeepsTheInbox() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        let ctx = try await context()
        server.with { $0.failBefore = ["Email/set"] }
        let record = try #require(try await ctx.archive(threadIds: ["t1"]))
        await ctx.waitForSync()
        server.with { $0.failBefore = [] }
        try await ctx.undo(record)
        await ctx.waitForSync()
        await sync(ctx)
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox"])
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
        await ctx.stop()
    }

    // MARK: Codex P2: Undo Trash with a label deleted on the server

    /// The message's label was deleted on another device and this one still lists it: Undo Trash restores the Inbox
    /// without it.
    @Test func undoTrashWithALabelDeletedOnTheServerRestoresTheInbox() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "t1")
        server.with {
            $0.mailboxes["mb-project"] = ("Project", nil); $0.mailboxes["mb-trash"] = ("Trash", "trash")
            $0.emails[a]?.mailboxIds.insert("mb-project")
        }
        let ctx = try await context()
        let trashed = try #require(try await ctx.move(threadIds: ["t1"], toRole: "trash"))
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-trash"])
        server.with { $0.mailboxes["mb-project"] = nil }
        #expect(try ctx.mail.read { try $0.mailboxExists("mb-project") })
        try await ctx.undo(trashed)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox"])
        await ctx.stop()
    }

    // MARK: Codex P2: a per-object refusal to retry

    /// One message of a batch refused for now (`rateLimit`) keeps its archive for the retry: it is not rolled back.
    @Test func aRateLimitedMessageKeepsItsArchiveForTheRetry() async throws {
        let a = server.deliver(subject: "a", at: t0, thread: "ta")
        let b = server.deliver(subject: "b", at: t0.addingTimeInterval(60), thread: "tb")
        let ctx = try await context()
        server.with { $0.notUpdatedOnce = [b: "rateLimit"] }
        _ = try #require(try await ctx.archive(threadIds: ["ta", "tb"]))
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-archive"])
        #expect(server.with { $0.emails[b]?.mailboxIds } == ["mb-inbox"])
        #expect(try ctx.mail.read { try $0.emailIds(inThread: "tb", mailbox: "mb-inbox") }.isEmpty)
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 1)
        try await ctx.flushOutbox()
        #expect(server.with { $0.emails[b]?.mailboxIds } == ["mb-archive"])
        await ctx.stop()
    }

    // MARK: Codex P2, AGY P2 9: request limits

    /// First sync and a send keep within a low `maxCallsInRequest`.
    @Test(arguments: [1, 3]) func firstSyncAndSendKeepWithinMaxCallsInRequest(limit: Int) async throws {
        server.with { $0.maxCallsInRequest = limit }
        server.deliver(subject: "one", at: t0)
        let ctx = try await context()
        #expect(await ctx.status == .idle)
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM email") } == 1)
        let d = try await saved(ctx)
        #expect(try await ctx.send(draftId: d.id).state == .submitted)
        #expect(server.with { $0.submissions.count } == 1)
        #expect(server.with { $0.requests.allSatisfy { $0.count <= limit } })
        await ctx.stop()
    }

    /// A number no `Int` holds reads as none, and a limit below 1 as the default.
    @Test func outOfRangeNumbersAndNonPositiveLimitsAreIgnored() throws {
        #expect(JSONValue.number(1e20).int == nil)
        #expect(JSONValue.number(-1e20).int == nil)
        #expect(JSONValue.number(.infinity).int == nil)
        #expect(JSONValue.number(42).int == 42)
        var s = try server.session.decode(JMAPSession.self)
        s.capabilities[Capability.core] = ["maxCallsInRequest": -3, "maxObjectsInGet": 0, "maxObjectsInSet": .number(1e30)]
        #expect(s.maxCallsInRequest == 16)
        #expect(s.maxObjectsInGet == 500)
        #expect(s.maxObjectsInSet == 500)
    }

    /// Calls split over requests resolve their back-references from the earlier request's results.
    @Test func backReferencesResolveAcrossSplitRequests() {
        let earlier: [(name: String, args: JSONValue, id: String)] = [("Email/query", ["ids": ["a", "b"]], "c0")]
        let ref = CallRef(id: "c0", name: "Email/query")
        let args = JMAPClient.resolvingReferences(["#ids": ref.ref("/ids")], from: earlier)
        #expect(args?["ids"] == ["a", "b"])
        #expect(JMAPClient.resolvingReferences(["#ids": ref.ref("/missing")], from: earlier) == nil)
        #expect(JMAPClient.pointer("/list/*/id", in: ["list": [["id": "x"], ["id": "y"]]]) == ["x", "y"])
    }

    // MARK: Codex P2: stale-draft cleanup outlives the draft

    /// An older version the server refused to destroy is still cleaned up after the draft is sent.
    @Test func staleCleanupOutlivesTheSentDraft() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let first = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        var edited = d
        edited.body = "Hello, edited"
        try await ctx.saveDraftLocally(edited)
        server.with { $0.refuseDestroy = [first] }
        _ = try await ctx.syncDraft(d.id)
        #expect(try ctx.work.draft(d.id)?.staleEmailIds == [first])
        #expect(try await ctx.send(draftId: d.id).state == .submitted)
        #expect(try ctx.work.draft(d.id) == nil)
        #expect(try ctx.work.drafts().map(\.staleEmailIds) == [[first]])
        server.with { $0.refuseDestroy = [] }
        await sync(ctx)
        #expect(server.with { $0.emails[first] } == nil)
        #expect(try ctx.work.drafts().isEmpty)
        await ctx.stop()
    }

    // MARK: Codex P2: suspension and background time

    /// iOS runs out of background time while the suspend waits for a sync: the suspend starts no flush after it.
    @Test func outOfBackgroundTimeWhileWaitingStartsNothing() async throws {
        server.deliver(subject: "a", at: t0, thread: "t1")
        let ctx = try await context()
        // Cut off by the expiration long before it would end.
        server.with { $0.slow["Email/changes"] = .seconds(10); $0.requests = [] }
        await ctx.requestSync()
        try await waitFor("Email/changes")
        _ = try #require(try await ctx.archive(threadIds: ["t1"]))
        let suspend = Task { await ctx.suspend(step: 1) }
        while await ctx.lifecycleStep < 1 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        await ctx.outOfBackgroundTime(step: 1)
        await suspend.value
        await ctx.waitForSync()
        #expect(!server.with { $0.requests.contains { $0.contains("Email/set") } })
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 1)
        try await ctx.close()
    }

    /// The suspension's flush answered 429 records the wait and uploads no draft; the composer's timer waits too.
    @Test func aBusySuspensionFlushUploadsNoDraft() async throws {
        server.deliver(subject: "a", at: t0, thread: "t1")
        let ctx = try await context()
        server.with { $0.offline = true }
        _ = try #require(try await ctx.archive(threadIds: ["t1"]))
        let d = try await saved(ctx)
        await ctx.waitForSync()
        server.with { $0.offline = false; $0.busyRequests = 1; $0.busyRetryAfter = 60; $0.requests = [] }
        #expect(await !ctx.holdsAutomaticUploads)
        await ctx.suspend()
        #expect(try ctx.work.draft(d.id)?.serverEmailId == nil)
        #expect(server.with { $0.requests.isEmpty })
        #expect(await ctx.notBefore != nil)
        await ctx.resume()
        #expect(await ctx.holdsAutomaticUploads)
        try await ctx.close()
    }

    // MARK: AGY P3 19

    /// A suggestion made between pages doesn't list another twice.
    @Test func triageSuggestionsAreListedOnce() async throws {
        server.with { s in
            s.triage = true
            s.triagePage = 2
            for id in ["s1", "s2", "s3"] { s.triageSuggestions[id] = ["sender": .string("\(id)@example.test"), "evidence": "x"] }
            s.triageAddAfterFirstPage = ("a0", ["sender": "a0@example.test", "evidence": "x"])
        }
        let ctx = try await context()
        let ids = try await ctx.triageSuggestions().map(\.id)
        #expect(ids.count == Set(ids).count)
        #expect(Set(ids).isSuperset(of: ["s1", "s2", "s3"]))
        await ctx.stop()
    }

    /// A `Setting/query` error comes back as itself, not as the reference failure it leaves.
    @Test func aSettingQueryErrorIsReported() async throws {
        server.with { $0.settingsCapability = true; $0.methodErrors["Setting/query"] = "forbidden" }
        let ctx = try await context()
        await #expect(throws: JMAPError.method(type: "forbidden", description: nil)) { try await ctx.serverSettings() }
        await ctx.stop()
    }
}
