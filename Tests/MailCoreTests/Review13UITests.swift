import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Review round 13: identities and recipients by exact spelling, the extension's list kept through a bad read, search
/// exclusions, inline files, addresses, rules and composer details.
@Suite struct Review13UITests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-review13ui-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    let record = AccountRecord(id: "test", sessionURL: URL(string: "https://jmap.example.test/session")!, username: "test", name: "test")

    func context() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    @MainActor func opened(_ ctx: AccountContext) async throws -> AccountModel {
        await ctx.requestSync()
        await ctx.waitForSync()
        let model = AccountModel(record: record, context: ctx)
        model.start()
        model.selectedMailbox = .role("inbox")
        for _ in 0..<200 where model.rows.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        model.selection = try #require(model.rows.first).id
        for _ in 0..<200 where model.messages.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        for _ in 0..<200 where model.identities.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        return model
    }

    /// With `Ops@` and `ops@` both identities, a reply goes from the one spelled as the message was addressed; and
    /// Reply All keeps two people whose addresses differ only in case.
    @Test @MainActor func identitiesAndRecipientsMatchByExactSpelling() async throws {
        server.with { $0.moreIdentities = [("id-Ops", "Ops@example.test"), ("id-ops", "ops@example.test")] }
        server.deliver(subject: "Plans", from: "dana@example.test", to: ["ops@example.test", "Ann@example.test", "ann@example.test"], at: t0)
        let ctx = try context()
        let model = try await opened(ctx)
        let all = try #require(model.replyDraft(all: true))
        #expect(all.identityId == "id-ops")
        #expect(Set(all.cc.map(\.email)) == ["Ann@example.test", "ann@example.test"])
        await ctx.stop()
    }

    /// A list that can't be read is written again from the copy of what it retired, never without it.
    @Test @MainActor func aBadListIsRewrittenWithItsRetiredEntries() async throws {
        let ctx = try context()
        try ctx.mail.write { try $0.setMeta("server.accountId", "acct") }
        let app = AppState(preset: (record, ctx))
        let center = AlertCenter()
        center.app = app
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        center.directoryURL = dir.appending(path: "push-accounts.json")
        let gone = PushDirectory.Entry(serverAccountId: "acct", sessionURL: URL(string: "https://other.example.test/jmap")!,
                                       id: "0b9d3c1e-5f2a-4c47-9a51-3c6e2d8f7a10", name: "Gone")
        try PushDirectory(accounts: [gone]).save(to: center.directoryURL)
        await center.writeDirectory()
        // The list goes bad: rewritten with the retired entry from its copy.
        try Data("{".utf8).write(to: center.directoryURL!)
        await center.writeDirectory()
        #expect(PushDirectory.load(from: center.directoryURL).accounts.contains { $0.id == gone.id })
        // With no copy at all, a bad list is left as it is, and no push is placed.
        try FileManager.default.removeItem(at: center.retiredURL!)
        try Data("{".utf8).write(to: center.directoryURL!)
        await center.writeDirectory()
        #expect(PushDirectory.load(from: center.directoryURL).unreadable)
        await ctx.stop()
    }

    /// Searching the server leaves out mail in Trash or Spam even when it keeps another label.
    @Test func serverSearchLeavesOutTrashWithALabel() async throws {
        server.with { $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        let trashed = server.deliver(subject: "Lease", at: t0.addingTimeInterval(60))
        server.setMailboxes(trashed, ["mb-trash", "mb-inbox"])
        let kept = server.deliver(subject: "Lease", at: t0)
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let hits = try #require(try await ctx.searchServer(SearchQuery("lease", now: t0), limit: 1))
        #expect(hits.map(\.emailId) == [kept])
        await ctx.stop()
    }

    /// Until the reader draws `cid:` parts, an inline image is a chip too, and a forward sends it once.
    @Test func inlineFilesAreChips() {
        let inline = Attachment(emailId: "e1", index: 0, blobId: "b1", name: "logo.png", type: "image/png", size: 10, inline: true)
        let body = StoredBody(format: "html", data: BodyCodec.encode("<p>hi</p>"), attachments: [inline])
        #expect(body.decode().attachments == [inline])
    }

    /// A quoted local part inside the brackets, and DNS prefetching off before the message's markup.
    @Test func quotedLocalPartsAndPrefetch() {
        #expect(AddressList.address("Desk <\"ops>east\"@example.test>")?.email == "\"ops>east\"@example.test")
        #expect(AddressList.ambiguous("Desk <\"ops>east\"@example.test>").isEmpty)
        let doc = MailDocument.html("<meta http-equiv='x-dns-prefetch-control' content='on'><a href='https://t.example.test'>x</a>", mode: .none)
        let off = try! #require(doc.range(of: "x-dns-prefetch-control' content='off'"))
        #expect(off.lowerBound < doc.range(of: "content='on'")!.lowerBound)
    }

    /// `identity:` takes an address or a bare domain; `@domain` matches no one, so its `not` would match everyone.
    @Test func identityTermsAreChecked() throws {
        #expect(try LaneRule.parse("not identity:@fund.example.test").unknownTerm() != nil)
        #expect(try LaneRule.parse("identity:fund.example.test").unknownTerm() == nil)
        #expect(try LaneRule.parse("identity:me@fund.example.test").unknownTerm() == nil)
    }

    /// A link the user put inside a reply's quote keeps the quote with the text, so it is sent.
    @Test func aLinkInsideTheQuoteIsKept() {
        let body = "Thanks\n\nOn Monday, Alice wrote:\n> see docs"
        let at = (body as NSString).range(of: "docs")
        let parts = MessageParts.make(body: body, format: nil, links: [LinkSpan(location: at.location, length: at.length, url: "https://docs.example.test")])
        #expect(parts.html?.contains("https://docs.example.test") == true)
    }
}
