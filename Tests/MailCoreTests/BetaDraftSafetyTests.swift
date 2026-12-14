import Foundation
import Testing
@testable import MailCore
@testable import MailUI

@Suite struct BetaDraftSafetyTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-beta-\(UUID().uuidString)")
    let draft = Draft(identityId: "id-me", to: [EmailAddress(email: "pal@example.test")], subject: "Subject", body: "Hello")

    func context() async throws -> AccountContext {
        let client = JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server)
        let ctx = try AccountContext(id: "test", directory: dir, client: client)
        await ctx.requestSync()
        await ctx.waitForSync()
        return ctx
    }

    @Test(arguments: [true, false])
    func undoRestoresDraftAndAllowsResending(outbound: Bool) async throws {
        server.with { $0.outbound = outbound; $0.maxDelayedSend = 30 }
        let ctx = try await context()
        try await ctx.saveDraftLocally(draft)
        let sent = try await ctx.send(draftId: draft.id, holdFor: 10)
        let sub = try #require(sent.submissionId)
        let result = try await ctx.cancelAndReopen(submissionId: sub, emailId: sent.emailId, draft: draft)
        let restored = try #require(result)
        #expect(restored.serverEmailId == sent.emailId)
        #expect(server.with { $0.emails[sent.emailId]?.mailboxIds == ["mb-drafts"] })
        #expect(server.with { $0.emails[sent.emailId]?.keywords.contains("$draft") == true })
        #expect(try ctx.work.intents().isEmpty)
        if !outbound {
            #expect(restored.id != draft.id)
            try await ctx.saveDraftLocally(draft)
            #expect(try ctx.work.draft(draft.id) == nil)
        }
        let resent = try await ctx.send(draftId: restored.id)
        #expect(resent.state == .submitted)
        #expect(resent.submissionId != sub)
        #expect(server.with { $0.canceled == [sub] })
        await ctx.stop()
    }

    @Test(arguments: [true, false])
    func onlyConfirmedCancellationReopensDraft(refused: Bool) async throws {
        server.with { $0.outbound = false; $0.maxDelayedSend = 30 }
        let ctx = try await context()
        try await ctx.saveDraftLocally(draft)
        let sent = try await ctx.send(draftId: draft.id, holdFor: 10)
        let sub = try #require(sent.submissionId)
        server.with {
            if refused { $0.refuseCancel = "cannotUnsend" }
            else { $0.notUpdatedOnce[sent.emailId] = "forbidden" }
        }
        let result = try await ctx.cancelAndReopen(submissionId: sub, emailId: sent.emailId, draft: draft)
        if refused {
            #expect(result == nil)
            #expect(try ctx.work.drafts().isEmpty)
        } else {
            let restored = try #require(result)
            #expect(restored.serverEmailId == nil)
            #expect(restored.body == draft.body)
            let resent = try await ctx.send(draftId: restored.id)
            #expect(resent.state == .submitted)
            #expect(resent.emailId != sent.emailId)
        }
        await ctx.stop()
    }

    @Test(arguments: [true, false])
    func nextRevisionUsesSavedPartAfterOldBlobExpires(upload: Bool) async throws {
        let payload = Data("hello".utf8)
        var local = draft
        if !upload {
            let old = server.deliver(subject: "Draft", from: "me@example.test", at: Date(), mailbox: "mb-drafts",
                                     attachments: [.init(name: "note.txt", type: "text/plain", data: payload)])
            server.setKeyword(old, "$draft", true)
            local.serverEmailId = old
            local.syncedRevision = 0
            local.attachments = [.init(blobId: "att-\(old)-0", name: "note.txt", type: "text/plain", size: payload.count)]
        }
        let ctx = try await context()
        if upload {
            local.attachments = [try await ctx.uploadAttachment(data: payload, name: "note.txt", contentType: "text/plain")]
        }
        try await ctx.saveDraftLocally(local)
        local.body = "first edit"
        try await ctx.saveDraftLocally(local)
        let synced = try await ctx.syncDraft(local.id)
        let first = try #require(synced?.serverEmailId)
        server.with { $0.uploads.removeAll() }
        if let old = local.serverEmailId { #expect(server.with { $0.emails[old] == nil }) }
        // The composer still holds the original blob ID.
        local.body = "second edit"
        try await ctx.saveDraftLocally(local)
        let sent = try await ctx.send(draftId: local.id)
        #expect(sent.state == .submitted)
        #expect(server.with { $0.createArgs[sent.emailId]?["attachments"]?.array?.first?["blobId"]?.string == "att-\(first)-0" })
        #expect(server.with { $0.emails[sent.emailId]?.attachments.first?.data == payload })
        await ctx.stop()
    }

    @Test func interruptedReadbackProtectsBothCopiesAndRecoversWithoutDuplicateCreation() async throws {
        let payload = Data("hello".utf8)
        let ctx = try await context()
        var local = draft
        local.attachments = [try await ctx.uploadAttachment(data: payload, name: "note.txt", contentType: "text/plain")]
        try await ctx.saveDraftLocally(local)
        let old = try await ctx.syncDraft(local.id)
        let first = try #require(old?.serverEmailId)
        await ctx.waitForSync()
        local.body = "saved before the readback"
        try await ctx.saveDraftLocally(local)
        server.with { $0.offlineAfter = 1 }
        do {
            try await ctx.syncDraft(local.id)
            Issue.record("Attachment verification unexpectedly succeeded offline")
        } catch let error as JMAPError {
            #expect(error.isUnreachable)
        }
        await ctx.waitForSync()
        let pending = try #require(try ctx.work.draft(local.id))
        let second = try #require(pending.serverEmailId)
        #expect(second != first)
        #expect(pending.fileRefresh?.emailId == second)
        #expect(!pending.isSynced)
        #expect(server.with { Set($0.emails.keys) == [first, second] })
        server.with { $0.offline = false }
        let restored = try await ctx.syncDraft(local.id)
        #expect(restored?.isSynced == true)
        #expect(restored?.serverEmailId == second)
        #expect(server.with { Set($0.emails.keys) == [second] })
        await ctx.stop()
    }

    @MainActor @Test(arguments: [true, false])
    func anotherDeviceCanEditCourierDraftsWithoutLosingContent(shared: Bool) async throws {
        server.with { $0.tracking = true }
        let source = try await context()
        var local = draft
        local.body = "👋 Hello & <friends>\nMeeting\n\nOn Tuesday, Pal wrote:\n> Can we meet?\n> Thanks!\n"
        if shared {
            local.format = RichFormat(spans: [.init(location: 3, length: 5, style: [.bold, .italic])],
                                      blocks: [.init(location: 21, length: 8, block: Block(list: .bullet))])
            local.links = [.init(location: 3, length: 5, url: "https://example.test/?a=1&b=2")]
        } else {
            local.track = true
        }
        let file = Data("notes".utf8)
        local.attachments = [try await source.uploadAttachment(data: file, name: "notes.txt", contentType: "text/plain")]
        try await source.saveDraftLocally(local)
        let id = try #require(try await source.syncDraft(local.id)?.serverEmailId)
        let html = try #require(server.with { $0.createArgs[id]?["bodyValues"]?["html"]?["value"]?.string })
        await source.stop()

        // The fake stores only one body. Give the second client the emitted HTML, like displayBody.
        let family = local.versionFamily
        server.with {
            $0.emails[id]?.body = html + "\r\n"
            if shared { $0.emails[id]?.messageId = "courier.\(family).abcdef012345.1@example.test" }
        }
        let client = JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server)
        let ctx = try AccountContext(id: "second", directory: dir.appending(path: "second"), client: client)
        await ctx.requestSync()
        await ctx.waitForSync()
        let record = AccountRecord(id: "second", sessionURL: server.sessionURL, username: "test", name: "test",
                                   loginId: shared ? "login" : nil)
        let model = AccountModel(record: record, context: ctx)
        let thread = try #require(server.with { $0.emails[id]?.threadId })
        let message = try #require(try ctx.mail.read { try $0.messages(inThread: thread).first })
        var edited = try #require(await model.editServerDraft(message))
        await model.settle()
        #expect(edited.body == local.body)
        #expect(edited.format == local.format)
        #expect(edited.links == local.links)
        #expect(edited.track != true)
        #expect(edited.sharedDraftKey == (shared ? family : nil))
        #expect(edited.serverEmailId == id && edited.isSynced)
        #expect(edited.attachments?.first?.name == "notes.txt")
        #expect(server.with { Set($0.emails.keys) == [id] })
        edited.subject = "New title"
        try await ctx.saveDraftLocally(edited)
        let next = try #require(try await ctx.syncDraft(edited.id)?.serverEmailId)
        #expect(next != id)
        if shared { #expect(server.with { $0.createArgs[next]?["bodyValues"]?["html"]?["value"]?.string == html }) }
        #expect(server.with { $0.emails[next]?.attachments.first?.data == file })
        #expect(server.with { Set($0.emails.keys) == [next] })
        await ctx.stop()
    }

    @Test func draftReaderKeepsNestedListsAndQuotedIndentation() throws {
        let text = "One\nTwo\nThree\nThat's \"it\" &amp;"
        let format = RichFormat(spans: [.init(location: 4, length: 3, style: [.underline, .strike])], blocks: [
            .init(location: 0, length: 4, block: Block(list: .number)),
            .init(location: 4, length: 4, block: Block(list: .bullet, level: 2)),
            .init(location: 8, length: 6, block: Block(list: .number)),
            .init(location: 14, length: 18, block: Block(level: 1, quote: true)),
        ]).fitted(to: text)
        let html = try #require(MessageParts.make(body: text, format: format, links: nil).html)
        let decoded = try #require(MessageParts.recoverDraft(html: html))
        #expect(decoded.text == text)
        #expect(decoded.format == format)
    }

    @Test func draftReaderDeclinesAnythingItCannotWriteExactly() {
        for body in ["<b>open", "<img src=\"cid:1\">", "<a href=\"file:///notes\">Notes</a>",
                     "<a href=\"https://a.example\" onclick=\"a()\">Click</a>", "&copy;",
                     String(repeating: "<br>", count: 4097)] {
            #expect(MessageParts.recoverDraft(html: "<div dir=\"ltr\" style=\"white-space:pre-wrap\">\(body)</div>") == nil)
        }
    }

    @MainActor @Test(arguments: [true, false])
    func partialOrUnsupportedDraftDoesNotGetReplaced(truncated: Bool) async throws {
        let id = server.deliver(subject: "Draft", from: "me@example.test", at: Date(), thread: "draft-thread",
                                mailbox: "mb-drafts", body: truncated ? "<div dir=\"ltr\" style=\"white-space:pre-wrap\"><b>partial</b></div>" : "<b>styled</b>")
        server.with { $0.emails[id]?.truncated = truncated }
        server.setKeyword(id, "$draft", true)
        let ctx = try await context()
        let record = AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test")
        let model = AccountModel(record: record, context: ctx)
        let message = try #require(try ctx.mail.read { try $0.messages(inThread: "draft-thread").first })
        let result = await model.editServerDraft(message)
        #expect(result == nil)
        #expect(model.lastError != nil)
        #expect(try ctx.work.drafts().isEmpty)
        #expect(server.with { $0.emails[id] != nil })
        await ctx.stop()
    }

    @Test func automaticRemoteImagesRequireVerifiedSingleSenderAndNoJunk() {
        var message = MessageSummary(id: "m", threadId: "t", receivedAt: Date(), from: [EmailAddress(email: "A@example.test")],
                                     to: [], cc: [], replyTo: [], subject: "Hi", preview: "", messageId: nil,
                                     references: [], seen: false, isDraft: false, mailboxIds: ["inbox"])
        let boxes = [MailboxInfo(id: "inbox", name: "Inbox", role: "inbox", unread: 0),
                     MailboxInfo(id: "spam", name: "Spam", role: "junk", unread: 0)]
        func allowed() -> Bool { AccountModel.permitsRemoteImages(message, trusted: ["a@example.test"], mailboxes: boxes) }
        #expect(!allowed())
        message.dmarc = "fail"
        #expect(!allowed())
        message.dmarc = "pass"
        #expect(allowed())
        message.mailboxIds.insert("spam")
        #expect(!allowed())
        message.mailboxIds = ["unknown"]
        #expect(!allowed())
        message.mailboxIds = ["inbox"]
        message.from.append(EmailAddress(email: "b@example.test"))
        #expect(!allowed())
    }
}
