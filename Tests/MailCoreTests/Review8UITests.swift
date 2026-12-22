import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Review round 8: reading, codes, rich text, attachments and settings.
@Suite struct Review8UITests {
    let dir = URL.temporaryDirectory.appending(path: "courier-review8-\(UUID().uuidString)")
    let now = Date(timeIntervalSince1970: 1_796_000_000)

    func store() throws -> MailStore {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let s = try MailStore(path: dir.appending(path: "mail.sqlite").path)
        try s.write { db in
            try db.upsertMailbox(MailboxDTO(id: "mb-inbox", name: "Inbox", parentId: nil, role: "inbox", sortOrder: 0, totalEmails: 0, unreadEmails: 0))
        }
        return s
    }

    func put(_ s: MailStore, _ id: String, subject: String, preview: String, fromName: String? = "Sender", triage: TriageDTO? = nil,
             dmarc: String? = nil) throws {
        try s.write { db in
            var e = EmailDTO(id: id, threadId: "t-\(id)", mailboxIds: ["mb-inbox": true], keywords: [:], receivedAt: now.addingTimeInterval(-60),
                             from: [EmailAddress(name: fromName, email: "codes@service.test")], to: [EmailAddress(email: "me@example.test")],
                             subject: subject, preview: preview)
            e.triage = triage
            e.authResult = dmarc.map { AuthResultDTO(dmarc: $0) }
            try db.rebuildThreads([try db.upsertEmail(e)])
        }
    }

    @Test func addressDetailsBelongToOneMessageOnly() throws {
        let s = try store()
        let me = EmailAddress(email: "me@example.test")
        let dana = EmailAddress(name: "Dana", email: "dana@example.test")
        let lee = EmailAddress(email: "lee@example.test")
        let team = EmailAddress(email: "team@example.test")
        let sam = EmailAddress(name: "Sam", email: "sam@example.test")
        try s.write { db in
            let sent = EmailDTO(id: "sent", threadId: "t", mailboxIds: ["mb-inbox": true], keywords: [:], receivedAt: now,
                                from: [me], to: [dana, lee], cc: [team], bcc: [sam], subject: "Lease", preview: "")
            let reply = EmailDTO(id: "reply", threadId: "t", mailboxIds: ["mb-inbox": true], keywords: [:],
                                 receivedAt: now.addingTimeInterval(60), from: [dana], to: [me], replyTo: [team],
                                 subject: "Re: Lease", preview: "")
            try db.rebuildThreads([try db.upsertEmail(sent), try db.upsertEmail(reply)])
        }
        let messages = try s.read { try $0.messages(inThread: "t") }
        let sent = try #require(messages.first { $0.id == "sent" }).addressFields
        let reply = try #require(messages.first { $0.id == "reply" }).addressFields
        #expect(sent.map { $0.label } == ["From", "To", "Cc", "Bcc"])
        #expect(sent.map { $0.addresses } == [[me], [dana, lee], [team], [sam]])
        #expect(reply.map { $0.label } == ["From", "To", "Reply-To"])
        #expect(reply.map { $0.addresses } == [[dana], [me], [team]])
    }

    // MARK: Sign-in codes

    /// Only the server's triage keyFacts decide sign-in codes and login links: untriaged mail is never guessed
    /// client-side, and probable codes surface in the reader chip without triggering alerts or beacons.
    @Test func theBeaconTheReaderAndAlertsShareOneCodeResolver() throws {
        #expect(SignInCode.resolve(fact: "123456", dmarc: nil, subject: "Your sign-in code", text: "Your code is 999999") == "123456")
        #expect(SignInCode.resolve(fact: "", dmarc: "pass", subject: "Your sign-in code", text: "Your code is 999999") == nil)
        #expect(SignInCode.resolve(fact: nil, dmarc: "fail", subject: "Your sign-in code", text: "999999") == nil)
        #expect(SignInCode.resolve(fact: nil, dmarc: "pass", subject: "Your sign-in code", text: "999999") == nil)
        #expect(SignInCode.resolve(fact: nil, dmarc: nil, subject: "Your sign-in code", text: "999999") == nil)
        let fact = TriageDTO(importance: "high", keyFacts: [KeyFactDTO(kind: "code", value: "48-29 13")])
        let prob = TriageDTO(importance: "normal", keyFacts: [
            KeyFactDTO(kind: "code", value: "654321", confidence: "probable"),
            KeyFactDTO(kind: "loginLink", value: "https://example.test/confirm?t=abc", confidence: "probable", linkKind: "subscribe"),
        ])
        #expect(SignInCode.resolve(triage: fact, authResult: nil, subject: "Welcome", preview: "Code 999999") == "482913")
        #expect(SignInCode.resolve(triage: prob, authResult: nil, subject: "Welcome", preview: "") == nil)
        #expect(SignInCode.resolve(triage: prob, authResult: nil, subject: "Welcome", preview: "", includeProbable: true) == "654321")
        #expect(SignInCode.resolve(triage: TriageDTO(importance: "normal"), authResult: nil, subject: "Your sign-in code", preview: "999999") == nil)
        #expect(SignInCode.resolve(triage: nil, authResult: AuthResultDTO(dmarc: "FAIL"), subject: "Your sign-in code", preview: "999999") == nil)

        let s = try store()
        try put(s, "spoof", subject: "Your sign-in code", preview: "Code 111111", dmarc: "fail")
        try put(s, "server", subject: "Your sign-in code", preview: "Code 222222", triage: fact)
        try put(s, "prob", subject: "Maybe a code", preview: "", triage: prob)
        let spoof = try #require(try s.read { try $0.messages(inThread: "t-spoof") }.first)
        let server = try #require(try s.read { try $0.messages(inThread: "t-server") }.first)
        let probable = try #require(try s.read { try $0.messages(inThread: "t-prob") }.first)
        #expect(spoof.signInCode(text: "Your sign-in code is 111111") == nil)
        #expect(server.signInCode(text: "Your sign-in code is 222222") == "482913")
        #expect(!server.isProbableCode)
        #expect(probable.signInCode() == "654321")
        #expect(probable.isProbableCode)
        #expect(probable.loginLink?.absoluteString == "https://example.test/confirm?t=abc")
        #expect(probable.isProbableLoginLink)
        #expect(probable.loginLinkKind == "subscribe")
    }

    /// Opening a thread marked its unread messages read, and the reload that followed closed all but the newest.
    @Test @MainActor func unreadMessagesStayOpenForTheReadingThatMarksThemRead() async throws {
        let server = FakeJMAPServer()
        let a = server.deliver(subject: "Plan", at: now, thread: "t")
        let b = server.deliver(subject: "Re: Plan", at: now.addingTimeInterval(60), thread: "t")
        let c = server.deliver(subject: "Re: Plan", at: now.addingTimeInterval(120), thread: "t")
        let d = server.deliver(subject: "Re: Plan", at: now.addingTimeInterval(180), thread: "t")
        server.setKeyword(a, "$seen", true)
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.requestSync()
        await ctx.waitForSync()
        let model = AccountModel(record: AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test"), context: ctx)
        model.selectedMailbox = .role("inbox")
        model.selection = "t"
        // Opening it marks it read; the thread is read again after that change, as the account's events do.
        for _ in 0..<400 where try ctx.mail.read({ try $0.unreadIds(inThread: "t") }).count > 0 { try await Task.sleep(for: .milliseconds(5)) }
        model.handle(.threadsChanged(["t"]))
        for _ in 0..<400 where !(model.messages.count == 4 && model.messages.allSatisfy(\.seen)) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.messages.allSatisfy { $0.seen })
        let open = model.messages.filter { ThreadDetailView.isOpen($0, last: $0.id == d, toggled: [:], unread: model.unreadAtOpen) }.map(\.id)
        #expect(open == [b, c, d])
        // Opened again later, it shows only the newest.
        model.selection = nil
        model.selection = "t"
        #expect(model.unreadAtOpen.isEmpty)
        await ctx.stop()
    }

    @Test func aBeaconFromASenderWithAnEmptyNameShowsTheAddress() throws {
        let s = try store()
        try put(s, "code", subject: "Your sign-in code", preview: "Code 482913", fromName: "",
                triage: TriageDTO(importance: "high", keyFacts: [KeyFactDTO(kind: "code", value: "482913")]))
        #expect(try s.read { try $0.beacon(now: now) }?.sender == "codes@service.test")
    }

    // MARK: Rich text and List-Unsubscribe

    @Test func aLinkOverOrEndingOnALineBreakKeepsItsAddressInTheTextPart() {
        let over = "Hello\nWorld"
        #expect(RichText.text(over, format: RichFormat(), links: [LinkSpan(location: 0, length: 11, url: "https://a.example/")])
            == "Hello\nWorld <https://a.example/>")
        let ending = "See this\nnext"
        #expect(RichText.text(ending, format: RichFormat(), links: [LinkSpan(location: 4, length: 5, url: "https://b.example/")])
            == "See this <https://b.example/>\nnext")
    }

    @Test func unsubscribeReadsBracketsNotCommasAndFollowsTheLinkPolicy() throws {
        let comma = try #require(Unsubscribe(header: "<https://news.example/u?list=a,b>, <mailto:leave@news.example>"))
        #expect(comma.web?.absoluteString == "https://news.example/u?list=a,b")
        #expect(comma.mail?.absoluteString == "mailto:leave@news.example")
        let folded = try #require(Unsubscribe(header: "<https://news.example/u/\r\n 123>"))
        #expect(folded.web?.absoluteString == "https://news.example/u/123")
        #expect(Unsubscribe(header: "<https://news.example@evil.example/u>, <mailto:?subject=x>") == nil)
    }

    // MARK: Server settings

    @Test func savingOneServerSettingKeepsTheOtherOnesEdits() {
        let sendAs = ServerSettings.sendAsKey, apps = ServerSettings.bundleIdsKey
        var l = ServerSettingsLists()
        l.take(ServerSettings(sendAs: ["a@x.test"], bundleIds: ["app.one"]), identityAddresses: [])
        #expect(l == ServerSettingsLists(sendAs: ["a@x.test"], bundleIds: ["app.one"]))
        // An app added, then Send As goes back to the server's default: the app stays, still to save.
        l.bundleIds.append("app.two")
        l.edited.insert(apps)
        l.take(ServerSettings(sendAs: nil, bundleIds: ["app.one"]), keys: [sendAs], identityAddresses: ["id@x.test"])
        #expect(l == ServerSettingsLists(sendAs: ["id@x.test"], bundleIds: ["app.one", "app.two"], edited: [apps]))
        // Both edited and only Send As saved before the apps fail: Send As shows what the server has, the apps stay.
        l.sendAs = ["b@x.test"]
        l.edited.insert(sendAs)
        l.take(ServerSettings(sendAs: ["b@x.test"], bundleIds: ["app.one"]), keys: [sendAs], identityAddresses: [])
        #expect(l == ServerSettingsLists(sendAs: ["b@x.test"], bundleIds: ["app.one", "app.two"], edited: [apps]))
        // Revert takes every key.
        l.take(ServerSettings(sendAs: ["b@x.test"], bundleIds: ["app.one"]), identityAddresses: [])
        #expect(l == ServerSettingsLists(sendAs: ["b@x.test"], bundleIds: ["app.one"]))
    }

    // MARK: Attachments

    @Test func aNumberedCopyOfANameWithALongExtensionStaysWithinTheLimit() {
        let name = "a." + String(repeating: "x", count: 252)
        let copy = FileNames.numbered(name, 2)
        #expect(copy.utf8.count <= 255)
        #expect(copy.hasSuffix(" 2"))
    }

    @Test func anEmptyContentIdIsNoId() throws {
        let s = try store()
        try put(s, "m", subject: "Pictures", preview: "")
        try s.write { db in
            try db.storeAttachments("m", [BodyPartDTO(partId: "2", blobId: "b1", type: "image/png", name: "a.png", size: 10,
                                                      disposition: "inline", cid: "<>")],
                                    html: "<img src=\"cid:other@x.test\">")
        }
        let row = try #require(try s.read { try Row.fetchOne($0, sql: "SELECT cid, inline FROM attachment WHERE email_id = 'm'") })
        #expect((row["cid"] as String?) == nil)
        #expect((row["inline"] as Bool) == false)
    }
}
