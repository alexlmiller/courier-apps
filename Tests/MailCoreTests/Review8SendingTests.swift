import Foundation
import Synchronization
import Testing
@testable import MailCore
@testable import MailUI

/// Review round 8: sending, drafts, the composer and OAuth credentials (design.md "Sending", "Drafts").
@Suite struct Review8SendingTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-review8-\(UUID().uuidString)")
    let record = AccountRecord(id: "test", sessionURL: URL(string: "https://jmap.example.test/session")!, username: "test", name: "test")
    let dana = [EmailAddress(email: "dana@example.test")]

    // MARK: A send that may have gone

    /// An unknown send's Email may be the message in Sent: discarding its draft drops the draft and its intent
    /// here and leaves that Email alone.
    @Test func discardingTheDraftOfAnUnknownSendKeepsItsEmail() async throws {
        let ctx = try await context()
        let (d, intent) = try await unknownSend(ctx)
        try await ctx.discardDraft(d.id)
        await sync(ctx)
        #expect(server.with { $0.emails[intent.emailId] } != nil, "it may be the sent message")
        #expect(try ctx.work.intents().isEmpty)
        #expect(try ctx.work.drafts().isEmpty)
        await ctx.stop()
    }

    /// Keep as Draft on an unknown send: the draft goes on as a new one with no server copy, so editing and saving
    /// it never destroys the Email that may have been sent.
    @Test func keepingAnUnknownSendAsADraftLeavesItsEmailAlone() async throws {
        let ctx = try await context()
        let (d, intent) = try await unknownSend(ctx)
        let kept = try #require(try await ctx.dismiss(intentId: intent.id))
        #expect(kept.id != d.id)
        #expect(kept.serverEmailId == nil)
        var edited = kept
        edited.body = "Hello again"
        try await ctx.saveDraftLocally(edited)
        let synced = try #require(try await ctx.syncDraft(kept.id))
        #expect(synced.serverEmailId != nil && synced.serverEmailId != intent.emailId)
        await sync(ctx)
        #expect(server.with { $0.emails[intent.emailId] } != nil, "it may be the sent message")
        #expect(try ctx.work.intents().isEmpty)
        #expect(try ctx.work.drafts().map(\.id) == [kept.id])
        await ctx.stop()
    }

    /// A draft has one current intent: sending it again after a failure replaces the failed one.
    @Test func sendingAgainReplacesTheFailedIntent() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        server.with { $0.methodErrors["EmailSubmission/set"] = "invalidArguments" }
        #expect(try await ctx.send(draftId: d.id).state == .failed)
        let second = try await ctx.send(draftId: d.id)
        #expect(second.state == .failed)
        #expect(try ctx.work.intents().map(\.id) == [second.id])
        server.with { $0.methodErrors = [:] }
        #expect(try await ctx.send(draftId: d.id).state == .submitted)
        #expect(try ctx.work.intents().isEmpty)
        await ctx.stop()
    }

    /// RFC 8620 section 3.6.2: after serverFail, serverPartialFail or serverUnavailable the server's state is
    /// undefined, so the submission may exist. The send is unknown, never failed (which offers to send again).
    @Test func anIndeterminateMethodErrorIsAnUnknownSend() async throws {
        let ctx = try await context()
        for type in ["serverFail", "serverPartialFail", "serverUnavailable"] {
            let d = try await saved(ctx)
            server.with { $0.methodErrors["EmailSubmission/set"] = type }
            #expect(try await ctx.send(draftId: d.id).state == .unknown, "\(type)")
        }
        server.with { $0.methodErrors["EmailSubmission/set"] = "invalidArguments" }
        #expect(try await ctx.send(draftId: try await saved(ctx).id).state == .failed)
        await ctx.stop()
    }

    // MARK: Identities

    /// A From picked for the draft and since removed is never swapped for another: the send stops for the user.
    @Test func aRemovedFromIsNotSwappedForAnother() async throws {
        let ctx = try await context()
        var d = Draft(to: dana, subject: "Hi", body: "Hello")
        d.identityId = "id-gone"
        try await ctx.saveDraftLocally(d)
        await #expect(throws: SendError.fromRemoved) { try await ctx.send(draftId: d.id) }
        #expect(server.with { $0.submissions.isEmpty })
        #expect(server.with { $0.emails.values.filter { $0.mailboxIds.contains("mb-drafts") } }.isEmpty)
        #expect(try ctx.work.draft(d.id)?.identityId == "id-gone")
        await ctx.stop()
    }

    /// One draft the server can't take stays for the next sync; it doesn't stop the others or the rest of the sync.
    @Test func aRefusedDraftDoesNotStopTheSync() async throws {
        let ctx = try await context()
        let fine = Draft(to: dana, subject: "Fine", body: "x")
        try await ctx.saveDraftLocally(fine)
        var refused = Draft(to: dana, subject: "Refused", body: "x")
        refused.identityId = "id-gone"
        try await ctx.saveDraftLocally(refused) // newer, so tried first
        await sync(ctx)
        #expect(await ctx.status == .idle)
        #expect(try ctx.work.draft(fine.id)?.isSynced == true)
        #expect(try ctx.work.draft(refused.id)?.isSynced == false)
        await ctx.stop()
    }

    // MARK: Waiting and settling

    /// A waiting send whose submission can't connect again waits again, and the sync shows the account offline and
    /// tries again, rather than ending idle with nothing scheduled.
    @Test func aWaitingSendThatStillCannotConnectLeavesTheAccountOffline() async throws {
        let transport = SubmissionTransport(server)
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: transport))
        await sync(ctx)
        let d = try await saved(ctx)
        #expect(try await ctx.syncDraft(d.id)?.isSynced == true)
        transport.cut.withLock { $0 = true }
        #expect(try await ctx.send(draftId: d.id).state == .queued)
        await sync(ctx)
        if case .offline = await ctx.status {} else { Issue.record("expected offline, got \(await ctx.status)") }
        #expect(try ctx.work.intents().map(\.state) == [.queued])
        transport.cut.withLock { $0 = false }
        await sync(ctx)
        #expect(server.with { $0.submissions.count } == 1)
        #expect(try ctx.work.intents().isEmpty)
        await ctx.stop()
    }

    /// The submission went, but the implicit Email/set didn't file it (Sent refused it, say): the filing goes in
    /// the outbox and is applied at the next sync, so the sent message doesn't stay a draft on the server.
    @Test func aSentMessageTheServerDidNotFileIsFiledAtTheNextSync() async throws {
        let transport = SubmissionTransport(server)
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: transport))
        await sync(ctx)
        let d = try await saved(ctx)
        transport.unfiled.withLock { $0 = true }
        let intent = try await ctx.send(draftId: d.id)
        #expect(intent.state == .submitted)
        await sync(ctx)
        let e = try #require(server.with { $0.emails[intent.emailId] })
        #expect(e.mailboxIds == ["mb-sent"])
        #expect(!e.keywords.contains("$draft"))
        await ctx.stop()
    }

    /// A draft whose server copy was removed elsewhere (sent from another device, say) is refused once with that
    /// reason; Send Again saves it anew and sends it, instead of being refused for good.
    @Test func aDraftWhoseServerCopyWasRemovedIsSavedAgainBySendAgain() async throws {
        let ctx = try await context()
        let d = try await saved(ctx)
        let first = try #require(try await ctx.syncDraft(d.id)?.serverEmailId)
        server.destroy(first)
        let refused = try await ctx.send(draftId: d.id)
        #expect(refused.state == .failed)
        #expect(refused.error?.contains("removed") == true)
        #expect(try ctx.work.draft(d.id)?.serverEmailId == nil)
        #expect(try await ctx.resend(intentId: refused.id).state == .submitted)
        #expect(server.with { $0.submissions.count } == 1)
        #expect(try ctx.work.intents().isEmpty)
        await ctx.stop()
    }

    /// A create whose answer was lost is looked for in the whole Drafts mailbox, not its first 500.
    @Test func aLostDraftCreateIsFoundPastTheFirstPage() async throws {
        let ctx = try await context()
        let later = Date().addingTimeInterval(86_400)
        for i in 0..<600 { server.deliver(subject: "other-\(i)", at: later, mailbox: "mb-drafts") }
        let d = Draft(to: dana, subject: "Paged", body: "x")
        try await ctx.saveDraftLocally(d)
        server.with { $0.dropAfter = ["Email/set"] }
        await #expect(throws: JMAPError.self) { try await ctx.syncDraft(d.id) }
        server.with { $0.dropAfter = [] }
        #expect(try await ctx.syncDraft(d.id)?.isSynced == true)
        #expect(server.with { $0.emails.values.filter { $0.subject == "Paged" }.count } == 1)
        await ctx.stop()
    }

    // MARK: OAuth

    /// A refresh that can't reach the token endpoint, or that the endpoint asks to wait, is the `JMAPError` a request
    /// would get, so the account waits; only a refused grant asks to sign in again.
    @Test func aRefreshFailsWithTheErrorARequestWouldGet() async throws {
        func outcome(_ answer: @escaping @Sendable () throws -> (Int, [String: String])) async -> String {
            do {
                _ = try await Credentials(expired, transport: TokenEndpoint(answer)).afterUnauthorized("a")
                return "ok"
            } catch let e as JMAPError {
                switch e {
                case .noConnection: return "noConnection"
                case .busy(let after): return "busy \(after.map(String.init) ?? "-")"
                case .request(let status, _): return "request \(status)"
                case .unauthorized: return "unauthorized"
                default: return "\(e)"
                }
            } catch {
                return "not a JMAPError: \(error)"
            }
        }
        #expect(await outcome { throw URLError(.notConnectedToInternet) } == "noConnection")
        #expect(await outcome { throw URLError(.timedOut) } == "noConnection", "the request waiting on it never went")
        #expect(await outcome { (429, ["Retry-After": "7"]) } == "busy 7")
        #expect(await outcome { (503, [:]) } == "busy -")
        #expect(await outcome { (500, [:]) } == "request 500")
        #expect(await outcome { (400, [:]) } == "unauthorized")
    }

    /// A token refresh due at Send that the endpoint asks to wait on happens before the submission: nothing went out,
    /// so the send waits instead of becoming unknown.
    @Test func aSendWhoseTokenCannotBeRefreshedWaits() async throws {
        let creds = Credentials(fresh, transport: TokenEndpoint { (429, ["Retry-After": "30"]) })
        let ctx = try AccountContext(id: "test", directory: dir,
                                     client: JMAPClient(sessionURL: server.sessionURL, credentials: creds, transport: server))
        await sync(ctx)
        let d = try await saved(ctx)
        #expect(try await ctx.syncDraft(d.id)?.isSynced == true)
        try await creds.replace(with: expired)
        #expect(try await ctx.send(draftId: d.id).state == .queued)
        #expect(server.with { $0.submissions.isEmpty })
        await ctx.stop()
    }

    /// A removed account's credentials refresh nothing and store nothing.
    @Test func closedCredentialsNeitherRefreshNorSave() async throws {
        let endpoint = TokenEndpoint { (200, [:]) }
        let saved = Mutex<[String]>([])
        let creds = Credentials(expired, transport: endpoint) { next in saved.withLock { $0.append(next.accessToken) } }
        await creds.close()
        await #expect(throws: CancellationError.self) { try await creds.afterUnauthorized("a") }
        await #expect(throws: CancellationError.self) { try await creds.bearer() }
        #expect(saved.withLock { $0 }.isEmpty)
        #expect(endpoint.requests.withLock { $0 } == 0)
    }

    // MARK: The account model and the composer

    /// An unknown send closes the composer (the choice is the user's, in the send issues) and its draft leaves the
    /// Drafts list, so it can't be edited under the Email that may be in Sent.
    @Test @MainActor func anUnknownSendClosesTheComposerAndHidesItsDraft() async throws {
        let model = try await openedModel()
        let d = model.newDraft(to: dana, subject: "Hi", body: "Hello")
        server.with { $0.dropAfter = ["EmailSubmission/set"] }
        #expect(await model.send(d))
        #expect(model.lastError == nil)
        #expect(model.sends.map(\.state) == [.unknown])
        #expect(!model.drafts.contains { $0.id == d.id })
        await model.context.stop()
    }

    /// A send the server refused keeps the composer open with the reason.
    @Test @MainActor func aRefusedSendShowsWhyInTheComposer() async throws {
        let model = try await openedModel()
        let d = model.newDraft(to: dana, subject: "Hi", body: "Hello")
        server.with { $0.methodErrors["EmailSubmission/set"] = "invalidArguments" }
        #expect(await model.send(d) == false)
        #expect(model.lastError?.contains("Not sent") == true)
        await model.context.stop()
    }

    /// Send and Done on a send that may not have gone closes the composer and leaves the thread where it is.
    @Test @MainActor func sendAndDoneLeavesTheThreadWhenTheSendIsUnknown() async throws {
        server.deliver(subject: "Lease", at: Date(timeIntervalSince1970: 1_780_000_000))
        let model = try await openedModel()
        let thread = try await openThread(model, subject: "Lease")
        var reply = try #require(model.replyDraft())
        reply.body = "Yes." + reply.body
        server.with { $0.dropAfter = ["EmailSubmission/set"] }
        #expect(await model.sendAndDone(reply))
        await model.settle()
        #expect(try model.context.mail.read { try $0.threads(in: "mb-inbox") }.contains { $0.id == thread })
        await model.context.stop()
    }

    /// A reply made from a row belongs to its account: one that lands after the user switched accounts doesn't
    /// open in the other account's composer. Nothing was typed in it, so nothing is kept.
    @Test @MainActor func aReplyLandingAfterAnAccountSwitchDoesNotOpenThere() async throws {
        server.deliver(subject: "Lease", at: Date(timeIntervalSince1970: 1_780_000_000))
        let ctx = try await context()
        let app = AppState(preset: (record, ctx))
        let first = try #require(app.current)
        let otherServer = FakeJMAPServer()
        let otherCtx = try AccountContext(id: "other", directory: dir.appending(path: "other"),
                                          client: JMAPClient(sessionURL: otherServer.sessionURL, token: "t", transport: otherServer))
        let other = AccountModel(record: AccountRecord(id: "other", sessionURL: otherServer.sessionURL, username: "other", name: "other"),
                                 context: otherCtx)
        app.models.append(other)
        let thread = try #require(try ctx.mail.read { try $0.threads(in: "mb-inbox") }.first?.id)
        app.reply(to: thread)
        app.currentId = other.id
        try await Task.sleep(for: .milliseconds(300))
        await first.settle()
        #expect(app.composer == nil)
        #expect(try ctx.work.drafts().isEmpty)
        #expect(try otherCtx.work.drafts().isEmpty)
        // In its own account it opens.
        app.currentId = first.id
        app.reply(to: thread)
        for _ in 0..<400 where app.composer == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(app.composer?.accountId == first.id)
        await ctx.stop()
        await otherCtx.stop()
    }

    /// A mailto: draft opens with the link's fields and is stored with them from its first save, once something is
    /// typed; closed untouched, nothing is kept.
    @Test @MainActor func aMailtoDraftIsSavedWithItsFields() async throws {
        let ctx = try await context()
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        let url = try #require(URL(string: "mailto:dana@example.test?subject=Lease&body=Two%20things"))
        app.compose(mailto: url)
        let untouched = ComposerSession(model: model, draft: try #require(app.openDraft()).1, chips: false, foldQuote: true)
        untouched.close()
        await model.settle()
        #expect(try ctx.work.draft(try #require(app.composer?.id)) == nil)
        app.composer = nil
        app.compose(mailto: url)
        let id = try #require(app.composer?.id)
        let s = ComposerSession(model: model, draft: try #require(app.openDraft()).1, chips: false, foldQuote: true)
        s.text = "Two things."
        s.close()
        await model.settle()
        let stored = try #require(try ctx.work.draft(id))
        #expect(stored.to.map(\.email) == ["dana@example.test"])
        #expect(stored.subject == "Lease")
        #expect(stored.body == "Two things.")
        await ctx.stop()
    }

    /// An unattended forward goes only with the whole message: offline with only its preview, nothing is saved or
    /// sent, the error says why, and the thread isn't marked done.
    @Test @MainActor func anUnattendedForwardOfAMessageNotDownloadedSendsNothing() async throws {
        server.deliver(subject: "Your receipt", at: Date(timeIntervalSince1970: 1_780_000_000), body: "Total: $42.00",
                       attachments: [.init(name: "receipt.pdf", type: "application/pdf", data: Data(count: 9))])
        let model = try await openedModel()
        let thread = try #require(try model.context.mail.read { try $0.threads(in: "mb-inbox") }.first?.id)
        try model.context.mail.write { db in try db.execute(sql: "DELETE FROM body") }
        server.with { $0.offline = true }
        let q = QuickAction(name: "Expenses", to: [EmailAddress(email: "expenses@example.test")])
        await model.send(q, on: [thread])
        await model.settle()
        #expect(model.lastError?.contains("could not be downloaded") == true)
        #expect(try model.context.work.intents().isEmpty)
        #expect(try model.context.work.drafts().isEmpty)
        #expect(try model.context.mail.read { try $0.threads(in: "mb-inbox") }.contains { $0.id == thread })
        await model.context.stop()
    }

    /// An unattended quick action whose From was removed sends nothing rather than going from another address.
    @Test @MainActor func aQuickActionWhoseFromWasRemovedSendsNothing() async throws {
        server.deliver(subject: "Your receipt", at: Date(timeIntervalSince1970: 1_780_000_000))
        let model = try await openedModel()
        let thread = try #require(try model.context.mail.read { try $0.threads(in: "mb-inbox") }.first?.id)
        let q = QuickAction(name: "Expenses", to: [EmailAddress(email: "expenses@example.test")], identityId: "id-gone")
        await model.send(q, on: [thread])
        await model.settle()
        #expect(model.lastError?.contains("no longer on this account") == true)
        #expect(server.with { $0.submissions.isEmpty })
        #expect(try model.context.work.drafts().isEmpty)
        await model.context.stop()
    }

    /// Saving to the server waits for the saves asked for before it, so it uploads the newest text.
    @Test @MainActor func pushingADraftUploadsTheTextSavedJustBefore() async throws {
        let model = try await openedModel()
        var d = model.newDraft()
        d.subject = "Plan"
        d.body = "first"
        model.save(d)
        d.body = "second"
        model.save(d)
        model.pushDraft(d.id)
        func uploaded() -> [String] { server.with { s in s.emails.values.filter { $0.subject == "Plan" }.map(\.body) } }
        // The account's own sync may upload an earlier save first; what stays is the newest.
        for _ in 0..<600 where uploaded() != ["second"] { try await Task.sleep(for: .milliseconds(5)) }
        #expect(uploaded() == ["second"])
        await model.context.stop()
    }

    /// The iPhone's suspension saves what is typed in the open composer now, not after the pause.
    @Test @MainActor func flushSavesTheOpenComposerAtOnce() async throws {
        let model = try await openedModel()
        let d = model.newDraft()
        let s = ComposerSession(model: model, draft: d, chips: false, foldQuote: false)
        s.subject = "Typed just now"
        s.flush()
        await model.settle()
        #expect(try model.context.work.draft(d.id)?.subject == "Typed just now")
        await model.context.stop()
    }

    /// After Discard the composer takes no more edits and sends nothing.
    @Test @MainActor func aDiscardedComposerSendsNothing() async throws {
        let model = try await openedModel()
        let d = model.newDraft(to: dana, subject: "Hi", body: "Hello")
        let s = ComposerSession(model: model, draft: d, chips: false, foldQuote: false)
        s.discard()
        s.subject = "Changed"
        s.changed()
        #expect(await s.send() == false)
        await model.settle()
        #expect(model.lastError == nil)
        #expect(server.with { $0.submissions.isEmpty })
        await model.context.stop()
    }

    // MARK: Helpers

    var expired: Credential {
        Credential(accessToken: "a", refreshToken: "r", expiresAt: Date().addingTimeInterval(-10), clientId: "c",
                   tokenEndpoint: URL(string: "https://jmap.example.test/oauth/token"))
    }

    var fresh: Credential {
        Credential(accessToken: "a", refreshToken: "r", expiresAt: Date().addingTimeInterval(3600), clientId: "c",
                   tokenEndpoint: URL(string: "https://jmap.example.test/oauth/token"))
    }

    func context() async throws -> AccountContext {
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await sync(ctx)
        return ctx
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    func saved(_ ctx: AccountContext) async throws -> Draft {
        let d = Draft(to: dana, subject: "Hi", body: "Hello")
        try await ctx.saveDraftLocally(d)
        return d
    }

    /// A send whose submission reached the server but whose answer was lost.
    func unknownSend(_ ctx: AccountContext) async throws -> (Draft, SendIntent) {
        let d = try await saved(ctx)
        server.with { $0.dropAfter = ["EmailSubmission/set"] }
        let intent = try await ctx.send(draftId: d.id)
        server.with { $0.dropAfter = [] }
        #expect(intent.state == .unknown)
        #expect(server.with { $0.submissions.count } == 1)
        return (d, intent)
    }

    @MainActor func openedModel() async throws -> AccountModel {
        let model = AccountModel(record: record, context: try await context())
        model.start()
        return model
    }

    @MainActor func openThread(_ model: AccountModel, subject: String) async throws -> String {
        model.selectedMailbox = .role("inbox")
        for _ in 0..<200 where !model.rows.contains(where: { $0.subject == subject }) { try await Task.sleep(for: .milliseconds(5)) }
        let row = try #require(model.rows.first { $0.subject == subject })
        model.selection = row.id
        for _ in 0..<200 where model.messages.first?.threadId != row.id { try await Task.sleep(for: .milliseconds(5)) }
        return row.id
    }
}

/// An OAuth token endpoint that answers every request the same way.
final class TokenEndpoint: HTTPTransport, Sendable {
    let answer: @Sendable () throws -> (Int, [String: String])
    let requests = Mutex(0)
    init(_ answer: @escaping @Sendable () throws -> (Int, [String: String])) { self.answer = answer }
    func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.withLock { $0 += 1 }
        let (status, headers) = try answer()
        let body = status == 200 ? #"{"access_token":"new","refresh_token":"r2","expires_in":3600}"# : #"{"error":"temporarily_unavailable"}"#
        return (Data(body.utf8), HTTPURLResponse(url: r.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
}

/// The fake server, with two ways a submission's request can go wrong. `cut`: it never leaves this device.
/// `unfiled`: the submission is made but the implicit Email/set leaves the Email where it was.
final class SubmissionTransport: HTTPTransport, Sendable {
    let server: FakeJMAPServer
    let cut = Mutex(false)
    let unfiled = Mutex(false)
    init(_ server: FakeJMAPServer) { self.server = server }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("EmailSubmission/set") else {
            return try await server.send(request)
        }
        if cut.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
        guard unfiled.withLock({ $0 }) else { return try await server.send(request) }
        guard case .object(var top) = try JSONDecoder.jmap.decode(JSONValue.self, from: request.httpBody ?? Data()),
              case .array(let calls)? = top["methodCalls"] else { return try await server.send(request) }
        var refused: [(callId: String, emailId: String)] = []
        top["methodCalls"] = .array(calls.map { call in
            guard case .array(var a) = call, a.count == 3, a[0] == "EmailSubmission/set", case .object(var args) = a[1],
                  let callId = a[2].string, let emailId = args["create"]?["send"]?["emailId"]?.string else { return call }
            args["onSuccessUpdateEmail"] = nil
            a[1] = .object(args)
            refused.append((callId, emailId))
            return .array(a)
        })
        var stripped = request
        stripped.httpBody = try JSONEncoder.jmap.encode(JSONValue.object(top))
        let (data, http) = try await server.send(stripped)
        guard case .object(var reply) = try JSONDecoder.jmap.decode(JSONValue.self, from: data),
              case .array(var responses)? = reply["methodResponses"] else { return (data, http) }
        for r in refused {
            responses.append(["Email/set", ["accountId": "acct", "notUpdated": .object([r.emailId: ["type": "forbidden"]])], .string(r.callId)])
        }
        reply["methodResponses"] = .array(responses)
        return (try JSONEncoder.jmap.encode(JSONValue.object(reply)), http)
    }
}
