import Foundation
import Testing
@testable import MailCore
@testable import MailUI

/// The Mac's floating composer: the folded quote, recipient chips, Send and done, and `R` on a thread that
/// already has a reply started.
@Suite struct InlineComposerTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-composer-\(UUID().uuidString)")
    let record = AccountRecord(id: "test", sessionURL: URL(string: "https://jmap.example.test/session")!, username: "test", name: "test")

    @Test func theQuoteFoldsAndComesBackUnchanged() {
        let body = "\n\nOn Dec 6, 2026 at 7:45 AM, Dana wrote:\n> Two things.\n>\n> Dana\n"
        let fresh = ComposerSession.splitQuote(body)
        #expect(fresh.text == "")
        #expect(fresh.quote == body)
        let typed = "Yes to both.\n\nAlex" + fresh.quote
        let split = ComposerSession.splitQuote(typed)
        #expect(split.text == "Yes to both.\n\nAlex")
        #expect(split.text + split.quote == typed)
        // A line that only looks like the quote's first line, with unquoted text after it, stays text.
        let plain = "On Monday, she wrote:\nnot a quote"
        #expect(ComposerSession.splitQuote(plain).text == plain)
        #expect(ComposerSession.splitQuote(plain).quote == "")
    }

    @Test func theCursorStartsAboveTheQuoteOrTheForwardedCopy() {
        #expect(ComposerSession.cursor(in: "") == 0)
        #expect(ComposerSession.cursor(in: "\n\n") == 0)
        #expect(ComposerSession.cursor(in: "Yes to both.\n\n") == 12)
        let forward = "\n\n\(AccountModel.forwardHeader)\nFrom: Dana\n\nTwo things.\n"
        #expect(ComposerSession.cursor(in: forward) == 0)
        #expect(ComposerSession.cursor(in: "FYI 👀\n\n" + forward) == ("FYI 👀" as NSString).length)
    }

    @Test func aSeparatorInsideQuotesOrBracketsDoesNotFinishTheAddress() {
        #expect(AddressList.endsAddress("dana@example.test,"))
        #expect(AddressList.endsAddress("Dana <dana@example.test>;"))
        #expect(!AddressList.endsAddress("\"Doe,"))
        #expect(!AddressList.endsAddress("Dana <dana,"))
        #expect(!AddressList.endsAddress("dana@example.test"))
    }

    @Test @MainActor func chipsAndTheTextBeingTypedAreBothRecipients() async throws {
        let model = try await openedModel()
        let draft = Draft(to: [EmailAddress(name: "Dana", email: "dana@example.test")], body: "Hi")
        let s = ComposerSession(model: model, draft: draft, chips: true, foldQuote: true)
        #expect(s.toChips.map(\.email) == ["dana@example.test"])
        #expect(s.toText.isEmpty)
        s.toText = "sam@example.test"
        s.collect()
        #expect(s.draft.to.map(\.email) == ["dana@example.test", "sam@example.test"])
        s.commit(.to)
        #expect(s.toChips.count == 2)
        #expect(s.toText.isEmpty)
        s.bccText = "expenses@example.test, "
        s.commit(.bcc)
        #expect(s.bccChips.map(\.email) == ["expenses@example.test"] && s.bccText.isEmpty && s.hasBcc)
        #expect(s.draft.bcc?.map(\.email) == ["expenses@example.test"], "blind copies are saved with the draft")
        #expect(ComposerSession(model: model, draft: s.draft, chips: false, foldQuote: true).bccText == "expenses@example.test",
                "and come back when it is opened again")
    }

    @Test @MainActor func sendAndDoneSendsThenMarksTheThreadDone() async throws {
        let model = try await openedModel()
        let thread = try await openThread(model, subject: "Lease")
        var reply = try #require(model.replyDraft())
        reply.body = "Yes to both." + reply.body
        #expect(model.repliedThread(reply) == thread)
        #expect(await model.sendAndDone(reply))
        await model.settle()
        #expect(try model.context.mail.read { try $0.threads(in: "mb-inbox") }.allSatisfy { $0.id != thread })
        await model.context.waitForSync()
        #expect(server.with { $0.submissions.count } == 1)
        let inbox = server.with { s in s.emails.values.filter { $0.threadId == thread && $0.mailboxIds.contains("mb-inbox") } }
        #expect(inbox.isEmpty)
        await model.context.stop()
    }

    @Test(arguments: [SendState.held, .unknown]) @MainActor func keepingDraftReleasesArchive(_ state: SendState) async throws {
        server.with { $0.outbound = true; $0.maxDelayedSend = 30 }
        let model = try await openedModel()
        let thread = try await openThread(model, subject: "Lease")
        let ctx = model.context
        var reply = try #require(model.replyDraft())
        reply.body = "See you then." + reply.body
        #expect(await model.sendAndDone(reply))
        await model.settle()
        await ctx.waitForSync()
        let intent = try #require(try ctx.work.intents().first)
        let sub = try #require(intent.submissionId)
        #expect(try ctx.mail.read { try $0.meta("sendDone." + intent.id) } != nil)
        server.finishSend(sub, state.rawValue)
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(try ctx.work.intents().first?.state == state)
        #expect(try await ctx.dismiss(intentId: intent.id) != nil)
        #expect(try ctx.mail.read { try $0.meta("sendDone." + intent.id) } == nil)
        #expect(try ctx.mail.read { try $0.threads(in: "mb-inbox") }.contains { $0.id == thread })
        await ctx.stop()
    }

    @Test @MainActor func withdrawnQuickReplyCannotArchiveLater() async throws {
        let model = try await openedModel()
        let thread = try await openThread(model, subject: "Lease")
        let ctx = model.context
        await ctx.waitForServer(300)
        await ctx.waitForSync()
        let draft = try #require(model.replyDraft())
        try await ctx.saveDraftLocally(draft)
        let intent = SendIntent(id: "offline", draftId: draft.id, emailId: "", state: .queued, createdAt: Date())
        try ctx.work.insert(intent)
        #expect(try await ctx.withdraw(intentId: intent.id))
        let skipped = try await ctx.archive(threadIds: [thread], afterSending: [thread: intent])
        #expect(skipped == nil)
        #expect(try ctx.mail.read { try $0.threads(in: "mb-inbox") }.contains { $0.id == thread })
        try ctx.work.finish(draft.id, reason: "sent")
        let done = try await ctx.archive(threadIds: [thread], afterSending: [thread: intent])
        #expect(done != nil)
        #expect(try ctx.mail.read { try $0.meta("sendDone." + intent.id) } == nil)
        await ctx.stop()
    }

    @Test @MainActor func undoSendRestoresArchivedConversation() async throws {
        server.with { $0.outbound = true; $0.maxDelayedSend = 30 }
        let model = try await openedModel()
        let thread = try await openThread(model, subject: "Lease")
        var reply = try #require(model.replyDraft())
        reply.body = "Yes to both." + reply.body
        #expect(model.repliedThread(reply) == thread)
        #expect(await model.sendAndDone(reply))
        await model.settle()
        #expect(try model.context.mail.read { try $0.threads(in: "mb-inbox") }.allSatisfy { $0.id != thread })
        await model.context.waitForSync()
        #expect(server.with { $0.submissions.count } == 1)
        let inbox = server.with { s in s.emails.values.filter { $0.threadId == thread && $0.mailboxIds.contains("mb-inbox") } }
        #expect(inbox.isEmpty)
        let pending = try #require(model.undoSend)
        var reopened = false
        model.undoPendingSend { _ in reopened = true }
        for _ in 0..<100 { if reopened { break }; try await Task.sleep(for: .milliseconds(10)) }
        #expect(reopened)
        #expect(try model.context.work.intents().isEmpty)
        #expect(model.sends.isEmpty)
        #expect(server.with { $0.canceled.contains(pending.submissionId) })
        await model.settle()
        await model.context.waitForSync()
        #expect(server.with { s in s.emails.values.contains { $0.threadId == thread && $0.mailboxIds.contains("mb-inbox") } })
        await model.context.stop()
    }

    @Test @MainActor func replyOnAThreadWithAReplyStartedOpensThatDraft() async throws {
        server.deliver(subject: "Lease", at: Date(timeIntervalSince1970: 1_780_000_000))
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.requestSync()
        await ctx.waitForSync()
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        _ = try await openThread(model, subject: "Lease")
        app.compose(reply: true)
        let first = try #require(app.composer?.id)
        // `R` again while it is open brings it back.
        app.compose(reply: true)
        #expect(app.composer?.id == first)
        #expect(app.composerFocus == 1)
        // Typed in, closed and saved, `R` opens the same draft rather than a second reply.
        let s = ComposerSession(model: model, draft: try #require(app.openDraft()).1, chips: true, foldQuote: true)
        s.text = "Yes. " + s.text
        s.close()
        app.composer = nil
        await model.settle()
        for _ in 0..<200 where !model.drafts.contains(where: { $0.id == first }) { try await Task.sleep(for: .milliseconds(5)) }
        app.compose(reply: true)
        #expect(app.composer?.id == first)
        #expect(model.drafts.count == 1)
        await ctx.stop()
    }

    @Test @MainActor func aForwardSendsTheFilesByReferenceFromTheAddressItWasSentTo() async throws {
        server.deliver(subject: "Cabin photos", at: Date(timeIntervalSince1970: 1_780_000_000), body: "A few from last winter.",
                       attachments: [.init(name: "Dock.jpg", type: "image/jpeg", data: Data(count: 12))])
        let model = try await openedModel()
        _ = try await openThread(model, subject: "Cabin photos")
        let original = try #require(model.messages.last)
        for _ in 0..<200 where model.bodies[original.id]?.attachments.isEmpty != false { try await Task.sleep(for: .milliseconds(5)) }
        var d = try #require(model.forwardDraft())
        #expect(d.subject == "Fwd: Cabin photos")
        #expect(d.identityId == "id-me")
        #expect(d.forwardOf == original.id)
        #expect(d.attachments == [DraftAttachment(blobId: "att-\(original.id)-0", name: "Dock.jpg", type: "image/jpeg", size: 12)])
        #expect(ComposerSession.cursor(in: d.body) == 0)
        #expect(d.body.contains("A few from last winter."))

        d.to = [EmailAddress(email: "sam@example.test")]
        d.body = "FYI" + d.body
        model.save(d)
        await model.settle()
        let intent = try await model.context.send(draftId: d.id)
        let sent = try #require(server.with { $0.createArgs[intent.emailId] })
        #expect(sent["attachments"] == [["blobId": .string("att-\(original.id)-0"), "type": "image/jpeg", "name": "Dock.jpg",
                                         "disposition": "attachment"]])
        await model.context.stop()
    }

    @Test @MainActor func resumingThreadWithServerDraftAdoptsAndUpdatesIt() async throws {
        let t0 = Date(timeIntervalSince1970: 1_780_000_000)
        server.deliver(subject: "Pod", from: "dana@example.test", to: ["me@example.test"], at: t0, thread: "t-pod", body: "Let's record.")
        let serverDraftId = server.deliver(subject: "Re: Pod", from: "me@example.test", to: ["dana@example.test"],
                                           at: t0.addingTimeInterval(60), thread: "t-pod", mailbox: "mb-drafts",
                                           body: "Started on Mac\n")
        server.setKeyword(serverDraftId, "$draft", true)
        server.setKeyword(serverDraftId, "$seen", true)
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.requestSync()
        await ctx.waitForSync()
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        let thread = try await openThread(model, subject: "Pod")
        for _ in 0..<200 where model.messages.count < 2 { try await Task.sleep(for: .milliseconds(5)) }

        #expect(model.drafts.isEmpty)
        #expect(model.hasThreadDraft)
        let serverMsg = try #require(model.serverDraftMessage())
        #expect(serverMsg.id == serverDraftId)

        app.compose(reply: true, resume: true)
        for _ in 0..<200 where app.composer == nil { try await Task.sleep(for: .milliseconds(5)) }
        let adopted = try #require(app.composer?.draft)
        #expect(adopted.serverEmailId == serverDraftId)
        #expect(adopted.isSynced)
        #expect(adopted.to.map(\.email) == ["dana@example.test"])
        #expect(adopted.body == "Started on Mac\n")
        #expect(model.repliedThread(adopted) == thread)

        // Opening the same server draft again reuses the adopted local draft instead of duplicating it.
        app.edit(serverDraft: serverMsg, in: model)
        #expect(app.composer?.id == adopted.id)
        #expect(model.drafts.count == 1)

        // Editing and pushing uploads a new version and destroys the original server draft.
        var edited = adopted
        edited.body = "Finished on iPhone\n"
        model.save(edited)
        await model.settle()
        _ = try await ctx.syncDraft(edited.id)
        let synced = try #require(try ctx.work.draft(edited.id))
        #expect(synced.serverEmailId != serverDraftId)
        #expect(server.with { $0.emails[serverDraftId] } == nil)
        #expect(server.with { $0.emails[synced.serverEmailId ?? ""]?.body } == "Finished on iPhone\n")
        await ctx.stop()
    }

    @Test @MainActor func discardingAdoptedServerDraftRemovesItFromServer() async throws {
        let t0 = Date(timeIntervalSince1970: 1_780_000_000)
        server.deliver(subject: "Podcast", from: "dana@example.test", to: ["me@example.test"], at: t0, thread: "t-discard", body: "Ping")
        let serverDraftId = server.deliver(subject: "Re: Podcast", from: "me@example.test", to: ["dana@example.test"],
                                           at: t0.addingTimeInterval(60), thread: "t-discard", mailbox: "mb-drafts",
                                           body: "Unfinished draft")
        server.setKeyword(serverDraftId, "$draft", true)
        server.setKeyword(serverDraftId, "$seen", true)
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.requestSync()
        await ctx.waitForSync()
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        _ = try await openThread(model, subject: "Podcast")
        for _ in 0..<200 where model.messages.count < 2 { try await Task.sleep(for: .milliseconds(5)) }

        app.compose(reply: true, resume: true)
        for _ in 0..<200 where app.composer == nil { try await Task.sleep(for: .milliseconds(5)) }
        let adopted = try #require(app.composer?.draft)
        model.discard(adopted.id)
        #expect(!model.hasThreadDraft)
        await model.settle()
        for _ in 0..<200 where server.with({ $0.emails[serverDraftId] }) != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(server.with { $0.emails[serverDraftId] } == nil)
        await ctx.stop()
    }

    @Test @MainActor func sendingAdoptedServerDraftUneditedSubmitsExistingEmail() async throws {
        let t0 = Date(timeIntervalSince1970: 1_780_000_000)
        server.deliver(subject: "Sync", from: "dana@example.test", to: ["me@example.test"], at: t0, thread: "t-send", body: "Ready?")
        let serverDraftId = server.deliver(subject: "Re: Sync", from: "me@example.test", to: ["dana@example.test"],
                                           at: t0.addingTimeInterval(60), thread: "t-send", mailbox: "mb-drafts",
                                           body: "Yes, ready to go.")
        server.setKeyword(serverDraftId, "$draft", true)
        server.setKeyword(serverDraftId, "$seen", true)
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.requestSync()
        await ctx.waitForSync()
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        _ = try await openThread(model, subject: "Sync")
        for _ in 0..<200 where model.messages.count < 2 { try await Task.sleep(for: .milliseconds(5)) }

        app.compose(reply: true, resume: true)
        for _ in 0..<200 where app.composer == nil { try await Task.sleep(for: .milliseconds(5)) }
        let adopted = try #require(app.composer?.draft)
        #expect(await model.send(adopted))
        #expect(server.with { $0.submissions.values.contains { $0.emailId == serverDraftId } })
        await ctx.stop()
    }

    // MARK: Helpers

    /// A new message is first written when something is in it: closed untouched it leaves nothing here or on the
    /// server, and typed then erased, the copy saved meanwhile goes too.
    @Test @MainActor func anUntouchedNewMessageKeepsNothing() async throws {
        let model = try await openedModel()
        let d = model.newDraft()
        let s = ComposerSession(model: model, draft: d, chips: true, foldQuote: true)
        #expect(!s.edited)
        s.close()
        await model.settle()
        #expect(model.drafts.isEmpty)
        #expect(try model.context.work.draft(d.id) == nil)

        let again = ComposerSession(model: model, draft: model.newDraft(), chips: true, foldQuote: true)
        again.subject = "Hi"
        again.changed()
        #expect(again.edited)
        again.subject = ""
        again.changed()
        again.close()
        await model.settle()
        await model.context.waitForSync()
        #expect(model.drafts.isEmpty)
        #expect(!server.with { $0.emails.values.contains { $0.mailboxIds.contains("mb-drafts") } })
        await model.context.stop()
    }

    /// Deleting a draft offers Undo, which brings its content back as a draft.
    @Test @MainActor func aDeletedDraftComesBackWithUndo() async throws {
        let model = try await openedModel()
        let s = ComposerSession(model: model, draft: model.newDraft(), chips: true, foldQuote: true)
        s.subject = "Lease"
        s.text = "Two things."
        s.changed()
        s.discard()
        await model.settle()
        #expect(model.drafts.isEmpty)
        #expect(model.discardedDraft?.subject == "Lease")
        let back = try #require(model.restoreDiscardedDraft())
        #expect(back.subject == "Lease" && back.body == "Two things.")
        #expect(model.discardedDraft == nil)
        await model.settle()
        // The list reloads from the store's change event, which can come a moment later under load.
        for _ in 0..<400 where model.drafts.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.drafts.map(\.subject) == ["Lease"])
        await model.context.stop()
    }

    @MainActor private func openedApp() async throws -> AppState {
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.requestSync()
        await ctx.waitForSync()
        return AppState(preset: (record, ctx))
    }

    @MainActor private func openedModel() async throws -> AccountModel {
        try #require(await openedApp().current)
    }

    enum Composition: CaseIterable { case new, reply, forward, plainReply, plainForward }

    /// Hold the server before it can accept anything. Both the Mac card and iPhone sheet should already
    /// be gone, and the subject should never reappear as a second progress banner.
    @Test(arguments: Composition.allCases, [false, true]) @MainActor
    func sendClearsTheEditorBeforeTheServerAnswers(_ action: Composition, chips: Bool) async throws {
        server.with { $0.outbound = true; $0.maxDelayedSend = 30 }
        let app = try await openedApp()
        let model = try #require(app.current)
        let thread = try await openThread(model, subject: "Lease")
        switch action {
        case .new: app.compose(reply: false)
        case .reply, .plainReply: app.compose(reply: true)
        case .forward, .plainForward: app.forward()
        }
        let draft = try #require(app.composer?.draft)
        let session = ComposerSession(model: model, draft: draft, chips: chips, foldQuote: chips)
        app.composerSession = session
        if !draft.hasRecipients { session.toText = "dana@example.test" }
        session.text = "Final edit." + session.text
        session.changed()
        server.with { $0.holdMethod = "EmailSubmission/set" }
        #expect(session.primarySendLabel == (action == .new ? "Send" : "Send and Done"))
        let plain = action == .plainReply || action == .plainForward
        if plain { app.send(session, done: false) } else { app.send(session) }
        app.send(session)
        await server.methodGate.arrived()
        #expect(app.composer == nil && app.composerSession == nil)
        #expect(model.selection == (action == .new ? thread : nil))
        #expect(model.drafts.isEmpty && model.sendIssues.isEmpty)
        #expect(model.sendingFromComposer)
        let done = action == .reply || action == .forward
        #expect(model.rows.contains { $0.id == thread } == !done)
        model.selectedMailbox = .role("archive")
        #expect(model.rows.contains { $0.id == thread } == done)
        model.selectedMailbox = .role("inbox")
        #expect(model.rows.contains { $0.id == thread } == !done)
        #expect(server.with { s in s.emails.values.contains { $0.threadId == thread && $0.mailboxIds.contains("mb-inbox") } })
        #expect(try model.context.work.draft(draft.id)?.body.hasPrefix("Final edit.") == true)
        session.close() // onDisappear
        app.edit(draft)
        #expect(app.composer == nil)
        server.methodGate.open()
        for _ in 0..<400 where session.sending { try await Task.sleep(for: .milliseconds(5)) }
        await model.settle()
        #expect(session.finished && !session.sending)
        #expect(model.sendIssues.isEmpty)
        #expect(server.with { $0.submissions.count } == 1)
        let inInbox = try model.context.mail.read { try $0.threads(in: "mb-inbox").contains { $0.id == thread } }
        #expect(inInbox == (action == .new || plain))
        let pending = try #require(model.undoSend)
        #expect(pending.draft.body == session.draft.body)
        #expect(server.with { $0.submissionCreates.last?["envelope"]?["mailFrom"]?["parameters"]?["HOLDFOR"]?.string } == "10")
        app.undoSend(pending, in: model)
        for _ in 0..<400 where app.composer == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(app.composer?.draft.body == session.draft.body)
        #expect(server.with { $0.canceled.contains(pending.submissionId) })
        #expect(try model.context.mail.read { try $0.threads(in: "mb-inbox").contains { $0.id == thread } })
        await model.context.stop()
    }

    @Test @MainActor func incomingReplyDuringSendStaysInItsSplit() async throws {
        let model = try await openedModel()
        let ctx = model.context
        let thread = try await openThread(model, subject: "Lease")
        let original = try #require(model.messages.first?.id)
        let split = try #require(try ctx.mail.read { db in
            try db.laneSummaries().first { $0.count > 0 }?.id
        })
        model.selectedMailbox = .lane(split)
        var draft = try #require(model.replyDraft())
        draft.body = "Yes."
        server.with { $0.holdMethod = "EmailSubmission/set" }
        let send = Task {
            await model.sendComposed(draft, done: true) {
                #expect(model.rows.isEmpty, "The split must already be clear when the editor closes")
            }
        }
        await server.methodGate.arrived()
        defer { server.methodGate.open() }
        #expect(try ctx.mail.read { try $0.laneSummaries().allSatisfy { $0.count == 0 } })
        let late = server.deliver(subject: "Re: Lease", at: Date(timeIntervalSince1970: 1_780_000_060), thread: thread)
        await ctx.requestSync()
        await ctx.waitForSync()
        model.selectedMailbox = .lane(split)
        #expect(model.rows.map(\.id) == [thread])
        #expect(try ctx.mail.read { try $0.threads(in: "mb-archive").map(\.id) } == [thread])
        #expect(server.with { $0.emails[original]?.mailboxIds } == ["mb-inbox"])
        server.methodGate.open()
        #expect(await send.value)
        await model.settle()
        await ctx.waitForSync()
        #expect(server.with { $0.emails[original]?.mailboxIds } == ["mb-archive"])
        #expect(server.with { $0.emails[late]?.mailboxIds } == ["mb-inbox"])
        await ctx.stop()
    }

    @Test @MainActor func movingBackToInboxWhileSendingWins() async throws {
        let model = try await openedModel()
        let thread = try await openThread(model, subject: "Lease")
        let draft = try #require(model.replyDraft())
        server.with { $0.holdMethod = "EmailSubmission/set" }
        let send = Task { await model.sendComposed(draft, done: true, onSaved: {}) }
        await server.methodGate.arrived()
        defer { server.methodGate.open() }
        model.selectedMailbox = .role("archive")
        #expect(model.rows.map(\.id) == [thread])
        try await model.context.moveToInbox(threadIds: [thread])
        server.methodGate.open()
        #expect(await send.value)
        await model.settle()
        await model.context.waitForSync()
        model.selectedMailbox = .role("inbox")
        #expect(model.rows.map(\.id) == [thread])
        #expect(server.with { $0.submissions.count } == 1)
        await model.context.stop()
    }

    @Test func reopeningAfterAnInterruptedSendDropsOnlyThePreview() async throws {
        let id = server.deliver(subject: "Lease", at: Date(), thread: "lease")
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.requestSync()
        await ctx.waitForSync()
        try await ctx.previewDone(draftId: "reply", thread: "lease", inbox: [id])
        #expect(try ctx.mail.read { try $0.threads(in: "mb-inbox").isEmpty })
        try await ctx.close()
        let reopened = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        #expect(try reopened.mail.read { try $0.threads(in: "mb-inbox").map(\.id) } == ["lease"])
        #expect(try reopened.mail.read { try $0.threads(in: "mb-archive").isEmpty })
        #expect(try reopened.mail.read { try $0.pendingPatches().isEmpty })
        try await reopened.close()
    }

    @Test(arguments: [SendState.failed, .unknown, .queued]) @MainActor
    func sendProblemsStayActionable(_ state: SendState) async throws {
        let app = try await openedApp()
        let model = try #require(app.current)
        let thread = try await openThread(model, subject: "Lease")
        app.compose(reply: true)
        let draft = try #require(app.composer?.draft)
        let session = ComposerSession(model: model, draft: draft, chips: true, foldQuote: true)
        session.text = "An important edit."
        server.with {
            if state == .failed { $0.methodErrors["EmailSubmission/set"] = "invalidArguments" }
            if state == .unknown { $0.dropAfter = ["EmailSubmission/set"] }
            if state == .queued { $0.offline = true }
        }
        app.send(session)
        for _ in 0..<400 where model.sendIssues.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        await model.settle()
        #expect(app.composer == nil && session.finished)
        #expect(model.sendIssues.map(\.state) == [state])
        #expect(try model.context.work.draft(draft.id)?.body == session.draft.body)
        #expect(model.undoSend == nil)
        #expect(model.rows.contains { $0.id == thread } == (state != .queued))
        if state == .queued {
            let queued = try #require(model.sendIssues.first)
            app.edit(waiting: queued, in: model)
            for _ in 0..<400 where app.composer == nil { try await Task.sleep(for: .milliseconds(5)) }
            #expect(app.composer?.draft.body == session.draft.body)
            #expect(server.with { $0.submissions.isEmpty })
            #expect(try model.context.inboxEmailIds(threadIds: [thread]).isEmpty == false)
        } else {
            #expect(try model.context.mail.read { try $0.threads(in: "mb-inbox").contains { $0.id == thread } })
            #expect(model.drafts.contains { $0.id == draft.id } == (state == .failed))
            #expect(server.with { $0.requests.filter { $0.contains("EmailSubmission/set") }.count } == 1)
        }
        await model.context.stop()
    }

    @Test @MainActor func undoTargetsTheLatestPressAndLeavesNewerWorkAlone() async throws {
        server.with { $0.outbound = true; $0.maxDelayedSend = 30 }
        let app = try await openedApp()
        let model = try #require(app.current)
        let to = [EmailAddress(email: "dana@example.test")]
        let first = model.newDraft(to: to, subject: "First")
        let second = model.newDraft(to: to, subject: "Second")
        server.with { $0.holdMethod = "EmailSubmission/set" }
        let slow = Task { await model.send(first) }
        await server.methodGate.arrived()
        #expect(await model.send(second))
        server.methodGate.open()
        #expect(await slow.value)
        let latest = try #require(model.undoSend)
        #expect(latest.draft.id == second.id)
        app.undoSend(latest, in: model)
        app.undoSend(latest, in: model) // a second tap on the outgoing toast
        app.compose(reply: false)
        let next = try #require(app.composer?.id)
        for _ in 0..<400 where model.drafts.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(app.composer?.id == next)
        #expect(model.drafts.map(\.id) == [second.id])
        #expect(model.undoSend == nil)
        #expect(server.with { $0.canceled.count == 1 && $0.canceled.contains(latest.submissionId) })
        await model.context.stop()
    }

    @Test @MainActor func aRejectedLocalSaveNeverClosesTheComposer() async throws {
        let app = try await openedApp()
        let model = try #require(app.current)
        let draft = model.newDraft(to: [EmailAddress(email: "dana@example.test")])
        app.edit(draft)
        let session = ComposerSession(model: model, draft: draft, chips: true, foldQuote: true)
        try await model.context.saveDraftLocally(draft)
        try await model.context.discardDraftLocally(draft.id)
        session.text = "Last edit"
        app.send(session, done: false)
        for _ in 0..<200 where model.lastError == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.lastError != nil)
        #expect(session.text == "Last edit" && !session.finished)
        #expect(app.composer?.id == draft.id)
        #expect(server.with { $0.submissions.isEmpty })
        await model.context.stop()
    }

    @Test @MainActor func missingRecipientKeepsEditing() async throws {
        let app = try await openedApp()
        let model = try #require(app.current)
        app.compose(reply: false)
        let draft = try #require(app.composer?.draft)
        let session = ComposerSession(model: model, draft: draft, chips: false, foldQuote: false)
        app.send(session, done: false)
        for _ in 0..<100 where model.lastError == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.lastError == "Add a recipient.")
        #expect(app.composer?.id == draft.id && !session.finished)
        #expect(server.with { $0.submissions.isEmpty })
        await model.context.stop()
    }

    /// Delivers a message if none has that subject, selects its thread and waits until the thread has loaded.
    @MainActor private func openThread(_ model: AccountModel, subject: String) async throws -> String {
        if !server.with({ s in s.emails.values.contains { $0.subject == subject } }) {
            server.deliver(subject: subject, at: Date(timeIntervalSince1970: 1_780_000_000))
            await model.context.requestSync()
            await model.context.waitForSync()
        }
        model.selectedMailbox = .role("inbox")
        for _ in 0..<200 where !model.rows.contains(where: { $0.subject == subject }) { try await Task.sleep(for: .milliseconds(5)) }
        let row = try #require(model.rows.first { $0.subject == subject })
        model.selection = row.id
        for _ in 0..<200 where model.messages.first?.threadId != row.id { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.canReply)
        return row.id
    }
}
