import Foundation
import GRDB
import Synchronization
import Testing
@testable import MailCore
@testable import MailUI

/// Review round 9: sending, drafts, the composer and OAuth credentials (design.md "Drafts", "Sending").
extension Review8SendingTests {
    /// Moves an Email out of Drafts as another client's send would.
    func sentElsewhere(_ id: String) {
        server.with { s in
            s.emails[id]?.mailboxIds = ["mb-sent"]
            s.emails[id]?.keywords.remove("$draft")
            s.seq += 1
            s.log.append(("Email", id, s.seq))
        }
    }

    // MARK: Drafts another client sent

    /// Another client sent the draft: a newer save here, or a discard, lets that Email go instead of destroying it.
    @Test func editingOrDiscardingADraftSentElsewhereKeepsTheSentEmail() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let first = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        sentElsewhere(first)
        var edited = d
        edited.body = "Hello again"
        try await ctx.saveDraftLocally(edited)
        let second = try #require(try await ctx.syncDraft(d.id))
        #expect(second.serverEmailId != first)
        #expect(second.staleEmailIds.isEmpty)
        #expect(server.with { $0.emails[first] } != nil, "it is the sent message")
        // Discarding it removes its own draft copy and still leaves the sent one.
        sentElsewhere(try #require(second.serverEmailId))
        try await ctx.discardDraft(d.id)
        #expect(server.with { $0.emails[first] != nil && $0.emails[second.serverEmailId!] != nil })
        #expect(try ctx.work.drafts().isEmpty)
        await ctx.stop()
    }

    /// The destroy of an older version is conditioned on the state its check read: a draft still a draft goes.
    @Test func anOlderVersionStillADraftIsDestroyedConditionally() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let first = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        var edited = d
        edited.body = "Hello again"
        // Another change lands right after the check reads the older version: the destroy conditioned on that state is
        // refused, and the check runs again before it goes. The draft pass the save starts does it.
        server.with { $0.fileAfterGet = (first, ["mb-drafts"]); $0.requests = [] }
        try await ctx.saveDraftLocally(edited)
        await ctx.waitForSync()
        #expect(try await ctx.syncDraft(d.id)?.staleEmailIds.isEmpty == true)
        #expect(server.with { $0.emails[first] } == nil)
        #expect(server.with { s in s.requests.filter { $0 == ["Email/set"] }.count } == 3)
        await ctx.stop()
    }

    /// Send Again on an unknown send, then taking the new send back and discarding: the Email the unknown send may
    /// have delivered is never destroyed, though the intent that recorded it is gone.
    @Test func sendAgainKeepsTheRecordThatTheEmailMayHaveGone() async throws {
        let ctx = try await context()
        let (d, intent) = try await unknownSend(ctx)
        // A server that has not filed it yet: still a draft in Drafts.
        server.with { s in
            s.emails[intent.emailId]?.mailboxIds = ["mb-drafts"]
            s.emails[intent.emailId]?.keywords.insert("$draft")
        }
        server.with { $0.offline = true }
        let again = try await ctx.resend(intentId: intent.id)
        #expect(again.state == .queued)
        #expect(try await ctx.withdraw(intentId: again.id))
        server.with { $0.offline = false }
        try await ctx.discardDraft(d.id)
        await sync(ctx)
        #expect(server.with { $0.emails[intent.emailId] } != nil, "it may be the sent message")
        #expect(try ctx.work.drafts().isEmpty)
        await ctx.stop()
    }

    // MARK: Waiting sends

    /// A send waiting here whose draft another client sent meanwhile is held for review at reconnect, not sent twice.
    @Test func aWaitingSendWhoseDraftWasSentElsewhereIsHeld() async throws {
        let transport = SubmissionTransport(server)
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: transport))
        await sync(ctx)
        let d = try await saved(ctx)
        let emailId = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        transport.cut.withLock { $0 = true }
        let waiting = try await ctx.send(draftId: d.id)
        #expect(waiting.state == .queued)
        sentElsewhere(emailId)
        transport.cut.withLock { $0 = false }
        await sync(ctx)
        #expect(server.with { $0.submissions.isEmpty })
        let held = try #require(try ctx.work.intents().first)
        #expect(held.state == .held && held.id == waiting.id)
        #expect(held.emailId == emailId)
        #expect(held.error?.contains("no longer a draft") == true)
        // Keep as Draft leaves the sent Email alone.
        try await ctx.dismiss(intentId: held.id)
        await sync(ctx)
        #expect(server.with { $0.emails[emailId] } != nil)
        await ctx.stop()
    }

    /// Waiting sends keep their order and ids across attempts that never left this device.
    @Test func waitingSendsKeepTheirOrderAcrossFailedAttempts() async throws {
        let transport = SubmissionTransport(server)
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: transport))
        await sync(ctx)
        let a = try await saved(ctx), b = try await saved(ctx)
        _ = try await ctx.syncDraft(a.id)
        _ = try await ctx.syncDraft(b.id)
        transport.cut.withLock { $0 = true }
        _ = try await ctx.send(draftId: a.id)
        _ = try await ctx.send(draftId: b.id)
        let before = try ctx.work.intents()
        #expect(before.map(\.draftId) == [a.id, b.id])
        await sync(ctx)
        let after = try ctx.work.intents()
        #expect(after.map(\.id) == before.map(\.id))
        #expect(after.map(\.state) == [.queued, .queued])
        await ctx.stop()
    }

    /// A sync stopped while a waiting send is starting leaves it waiting, not "Not sent".
    @Test func aCancelledSyncLeavesAWaitingSendWaiting() async throws {
        let creds = Credentials(fresh, transport: TokenEndpoint { throw CancellationError() })
        let transport = SubmissionTransport(server)
        let ctx = try AccountContext(id: "test", directory: dir,
                                     client: JMAPClient(sessionURL: server.sessionURL, credentials: creds, transport: transport))
        await sync(ctx)
        let d = try await saved(ctx)
        _ = try await ctx.syncDraft(d.id)
        transport.cut.withLock { $0 = true }
        #expect(try await ctx.send(draftId: d.id).state == .queued)
        transport.cut.withLock { $0 = false }
        try await creds.replace(with: expired)
        await #expect(throws: CancellationError.self) { try await ctx.sendQueued() }
        #expect(try ctx.work.intents().map(\.state) == [.queued])
        await ctx.stop()
    }

    // MARK: Submissions

    /// A sync that stored the server's verdict while the submission's own answer was out keeps it: the answer's
    /// `queued` does not overwrite `accepted`, so the send settles.
    @Test func aLateSubmissionAnswerDoesNotOverwriteTheVerdict() async throws {
        server.with { $0.outbound = true }
        let transport = HookTransport(server)
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: transport))
        await sync(ctx)
        let d = try await saved(ctx)
        _ = try await ctx.syncDraft(d.id)
        let server = server
        transport.afterSubmission.withLock {
            $0 = {
                server.with { s in
                    for id in s.submissions.keys {
                        s.sendStates[id] = ("accepted", nil, nil)
                        s.seq += 1
                        s.log.append(("EmailSubmission", id, s.seq))
                    }
                }
                await ctx.requestSync()
                await ctx.waitForSync()
            }
        }
        #expect(try await ctx.send(draftId: d.id).state == .submitted)
        transport.afterSubmission.withLock { $0 = nil }
        await sync(ctx)
        #expect(try ctx.work.intents().isEmpty)
        #expect(try ctx.work.drafts().isEmpty)
        await ctx.stop()
    }

    /// With `outbound` the server files a sent message itself: a filing it refused is not queued here, where it could
    /// move a message whose delivery then failed into Sent.
    @Test func withOutboundARefusedFilingIsNotRetried() async throws {
        server.with { $0.outbound = true }
        let transport = SubmissionTransport(server)
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: transport))
        await sync(ctx)
        let d = try await saved(ctx)
        transport.unfiled.withLock { $0 = true }
        #expect(try await ctx.send(draftId: d.id).state == .submitted)
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
        await ctx.stop()
    }

    /// On a server with no Sent mailbox, a send never asks to take the Email out of its only mailbox.
    @Test func withoutASentMailboxTheEmailStaysInDrafts() async throws {
        server.with { $0.mailboxes["mb-sent"] = nil }
        let ctx = try await context()
        let d = try await saved(ctx)
        let intent = try await ctx.send(draftId: d.id)
        #expect(intent.state == .submitted)
        let e = try #require(server.with { $0.emails[intent.emailId] })
        #expect(e.mailboxIds == ["mb-drafts"])
        #expect(!e.keywords.contains("$draft"))
        await ctx.stop()
    }

    /// A lost create is found though the server lists fewer drafts a page than asked for.
    @Test func aLostDraftCreateIsFoundWhenTheServerClampsPages() async throws {
        server.with { $0.maxQueryLimit = 10 }
        let ctx = try await context()
        let later = Date().addingTimeInterval(86_400)
        for i in 0..<25 { server.deliver(subject: "other-\(i)", at: later, mailbox: "mb-drafts") }
        let d = Draft(to: dana, subject: "Clamped", body: "x")
        try await ctx.saveDraftLocally(d)
        server.with { $0.dropAfter = ["Email/set"] }
        await #expect(throws: JMAPError.self) { try await ctx.syncDraft(d.id) }
        server.with { $0.dropAfter = [] }
        #expect(try await ctx.syncDraft(d.id)?.isSynced == true)
        #expect(server.with { $0.emails.values.filter { $0.subject == "Clamped" }.count } == 1)
        await ctx.stop()
    }

    /// Settling submissions not in the cache asks for them at most `maxObjectsInGet` at a time.
    @Test func settlingAsksForSubmissionsInChunks() async throws {
        server.with { $0.outbound = true; $0.maxObjectsInGet = 2 }
        let ctx = try await context()
        for _ in 0..<3 {
            let d = try await saved(ctx)
            #expect(try await ctx.send(draftId: d.id).state == .submitted)
        }
        await sync(ctx)
        #expect(try ctx.work.intents().count == 3)
        server.with { s in for id in s.submissions.keys { s.sendStates[id] = ("accepted", nil, nil) } }
        try ctx.mail.write { db in try db.execute(sql: "DELETE FROM submission") }
        try await ctx.settleSends()
        #expect(try ctx.work.intents().isEmpty)
        await ctx.stop()
    }

    // MARK: OAuth

    /// A refresh of the replaced grant that ends refused after a new sign-in does not sign the account out.
    @Test func aRefusedRefreshOfAReplacedGrantKeepsTheNewSignIn() async throws {
        let gate = Gate()
        let endpoint = TokenEndpoint {
            (400, [:])
        }
        let held = GatedTransport(endpoint, gate: gate)
        let creds = Credentials(expired, transport: held)
        let refresh = Task { try await creds.afterUnauthorized("a") }
        await gate.arrived()
        try await creds.replace(with: Credential(accessToken: "new-sign-in"))
        gate.open()
        #expect(try await refresh.value == "new-sign-in")
        #expect(await creds.current.accessToken == "new-sign-in")
    }

    /// A request refused with a token a new sign-in has since replaced retries with the new one, pasted token too.
    @Test func aRefusalOfAReplacedTokenRetriesWithTheNewOne() async throws {
        let creds = Credentials(expired, transport: TokenEndpoint { (400, [:]) })
        try await creds.replace(with: Credential(accessToken: "pasted"))
        #expect(try await creds.afterUnauthorized("a") == "pasted")
    }

    // MARK: Composing

    /// Pasted lines are separate addresses; two addresses run together are refused before Send.
    @Test func pastedLinesAreSeparateAddresses() {
        let pasted = "Ada <ada@example.test>\nBo <bo@example.test>"
        #expect(AddressList.parse(pasted).map(\.email) == ["ada@example.test", "bo@example.test"])
        #expect(AddressList.joiningLines(pasted + "\n") == "Ada <ada@example.test>, Bo <bo@example.test>")
        #expect(AddressList.ambiguous("Ada <ada@example.test> Bo <bo@example.test>").count == 1)
        #expect(AddressList.ambiguous("ada@example.test bo@example.test").count == 1)
        #expect(AddressList.ambiguous("ada@example.test Bo <bo@example.test>").count == 1)
        #expect(AddressList.ambiguous("ada@example.test <ada@example.test>, \"Doe, Jo\" <jo@example.test>").isEmpty)
        // A name that carries another address is refused: the chip would show a mailbox mail doesn't go to.
        #expect(!AddressList.ambiguous("\"a@x.test and b\" <b@example.test>").isEmpty)
    }

    @Test @MainActor func theComposerRefusesAddressesRunTogether() async throws {
        let model = try await openedModel()
        let d = model.newDraft(subject: "Hi", body: "Hello")
        let s = ComposerSession(model: model, draft: d, chips: false, foldQuote: false)
        s.toText = "Ada <ada@example.test> Bo <bo@example.test>"
        #expect(await s.send() == false)
        #expect(model.lastError?.contains("Separate") == true)
        #expect(server.with { $0.submissions.isEmpty })
        await model.context.stop()
    }

    /// A From removed from the account is not shown as another: the composer says it was removed.
    @Test @MainActor func aRemovedFromIsShownAsRemoved() async throws {
        let model = try await openedModel()
        var d = model.newDraft(to: dana, subject: "Hi", body: "Hello")
        d.identityId = "id-gone"
        let s = ComposerSession(model: model, draft: d, chips: false, foldQuote: false)
        #expect(s.identity == nil)
        #expect(s.identityRemoved)
        s.identityId = "id-me"
        #expect(!s.identityRemoved && s.identity?.id == "id-me")
        await model.context.stop()
    }

    // MARK: Identities

    /// The server's primary send-as address comes first, so new mail goes out from it.
    @Test @MainActor func newMailGoesFromThePrimaryAddress() async throws {
        server.with { s in
            s.moreIdentities = [("id-a", "a@example.test")]
            s.settingsCapability = true
            s.settings["set-1"] = (ServerSettings.sendAsKey, ["me@example.test", "a@example.test"])
        }
        let ctx = try await context()
        #expect(try ctx.mail.read { try $0.identities() }.first?.id == "id-a", "alphabetical until the primary is known")
        _ = try await ctx.serverSettings()
        #expect(try ctx.mail.read { try $0.identities() }.first?.id == "id-me")
        let model = AccountModel(record: record, context: ctx)
        model.start()
        #expect(model.newDraft().identityId == "id-me")
        await ctx.stop()
    }

    /// A reply to one's own sent message goes out from the address it was sent from.
    @Test @MainActor func aFollowUpToOwnSentMailKeepsItsFrom() async throws {
        server.with { $0.moreIdentities = [("id-z", "z@example.test")] }
        server.deliver(subject: "Proposal", from: "z@example.test", to: ["dana@example.test"],
                       at: Date(timeIntervalSince1970: 1_780_000_000), mailbox: "mb-sent")
        let model = try await openedModel()
        model.selectedMailbox = .role("sent")
        for _ in 0..<200 where !model.rows.contains(where: { $0.subject == "Proposal" }) { try await Task.sleep(for: .milliseconds(5)) }
        let row = try #require(model.rows.first { $0.subject == "Proposal" })
        model.selection = row.id
        for _ in 0..<200 where model.messages.first?.threadId != row.id { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.replyDraft()?.identityId == "id-z")
        #expect(model.forwardDraft()?.identityId == "id-z")
        await model.context.stop()
    }

    // MARK: Quick actions and forwards

    /// An image the HTML placed inline goes with a forward as a file: the forward's copy is text.
    @Test @MainActor func aForwardKeepsInlineImages() async throws {
        server.deliver(subject: "Your receipt", at: Date(timeIntervalSince1970: 1_780_000_000),
                       body: "<p>Total: $42.00</p><img src=\"cid:shot\">",
                       attachments: [.init(name: "shot.png", type: "image/png", data: Data(count: 9), cid: "shot", disposition: "inline")])
        let model = try await openedModel()
        let thread = try #require(try model.context.mail.read { try $0.threads(in: "mb-inbox") }.first?.id)
        let d = try #require(await model.forwardDraft(threadId: thread))
        #expect(d.attachments?.map(\.name) == ["shot.png"])
        await model.context.stop()
    }

    /// An unattended quick action with no one to send to saves nothing: no draft is left behind.
    @Test @MainActor func aQuickActionThatCannotSendLeavesNoDraft() async throws {
        server.deliver(subject: "Your receipt", at: Date(timeIntervalSince1970: 1_780_000_000))
        let model = try await openedModel()
        let thread = try #require(try model.context.mail.read { try $0.threads(in: "mb-inbox") }.first?.id)
        await model.send(QuickAction(name: "Expenses", to: []), on: [thread])
        await model.settle()
        #expect(model.lastError?.contains("Add a recipient") == true)
        #expect(try model.context.work.drafts().isEmpty)
        await model.context.stop()
    }

    /// The open thread's body stored by an older build is fetched again before an unattended forward, online.
    @Test @MainActor func aForwardOfTheOpenThreadFetchesAnOlderBodyFirst() async throws {
        server.deliver(subject: "Your receipt", at: Date(timeIntervalSince1970: 1_780_000_000), body: "Total: $42.00")
        let model = try await openedModel()
        let thread = try await openThread(model, subject: "Your receipt")
        for _ in 0..<200 where model.bodies.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try model.context.mail.write { db in try db.execute(sql: "UPDATE body SET parts = 1") }
        await model.send(QuickAction(name: "Expenses", to: [EmailAddress(email: "expenses@example.test")]), on: [thread])
        await model.settle()
        #expect(model.lastError == nil)
        #expect(server.with { $0.submissions.count } == 1)
        await model.context.stop()
    }
}

/// The fake server, running `afterSubmission` once an `EmailSubmission/set` was handled and before its answer
/// arrives: what another sync can do meanwhile.
final class HookTransport: HTTPTransport, Sendable {
    let server: FakeJMAPServer
    let afterSubmission = Mutex<(@Sendable () async -> Void)?>(nil)
    init(_ server: FakeJMAPServer) { self.server = server }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let answer = try await server.send(request)
        if String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("EmailSubmission/set"),
           let hook = afterSubmission.withLock({ $0 }) {
            await hook()
        }
        return answer
    }
}

/// Holds each request until the gate opens.
final class GatedTransport: HTTPTransport, Sendable {
    let inner: HTTPTransport
    let gate: Gate
    init(_ inner: HTTPTransport, gate: Gate) { self.inner = inner; self.gate = gate }
    func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
        await gate.wait()
        return try await inner.send(r)
    }
}
