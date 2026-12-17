import Foundation
import GRDB
import Testing
@testable import MailCore

/// The phase 1 loop against a real JMAP server: receive, read, archive, draft, send, kill and restart,
/// reconnect. It imports synthetic mail and sends to `example.test`, so it refuses any host but a local
/// one. Run it with README "Live loop test".
@Suite(.enabled(if: LiveServer.configured, "set COURIER_IT_URL and COURIER_IT_TOKEN"), .serialized)
struct LiveServerTests {
    let dir = URL.temporaryDirectory.appending(path: "courier-live-\(UUID().uuidString)")

    func context() throws -> AccountContext {
        try AccountContext(id: "live", directory: dir,
                           client: JMAPClient(sessionURL: LiveServer.url, token: LiveServer.token))
    }

    @Test func coreLoop() async throws {
        let tag = UUID().uuidString.prefix(8)
        let session = try await LiveServer.session()
        var ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(await ctx.status == .idle)

        // Receive: new mail arrives through delta sync.
        let subjects = (1...3).map { "courier live \(tag) #\($0)" }
        for s in subjects { try await LiveServer.importMessage(subject: s, body: "Synthetic body for \(s)") }
        await ctx.requestSync()
        await ctx.waitForSync()
        let inbox = try ctx.mail.read { db in try db.threads(in: try #require(try db.mailboxId(role: "inbox"))) }
        let mine = inbox.filter { $0.subject.contains(tag) }
        #expect(mine.count == 3)

        // A local import is never a prospective delivery, even on review-capable servers.
        if await ctx.supportsSplitReview() {
            let batch = try #require(try await ctx.refreshReview())
            // Other is always available. Optional starter categories may be disabled.
            #expect(batch.choices.contains { $0.category == "other" })
            #expect(batch.items.allSatisfy { !$0.subject.contains(tag) })
            #expect(try await ctx.cachedReview() == batch)
        }

        if session.mailAccountHas(Capability.snooze) {
            let ids = mine.map(\.id)
            let targets = ctx.snoozeTargets(ids)
            let inboxId = try #require(try ctx.mail.read { try $0.mailboxId(role: "inbox") })
            #expect(targets.count == ids.count)
            let reminder = try #require(try await ctx.snooze(threadIds: ids, until: Date.now.addingTimeInterval(3600), matching: targets))
            await ctx.waitForSync()
            for id in targets.values.joined() {
                let mail = try #require(try await LiveServer.email(id))
                #expect(mail["mailboxIds"]?[inboxId]?.bool != true)
            }
            try await ctx.undo(reminder)
            await ctx.waitForSync()
            for id in targets.values.joined() {
                let mail = try #require(try await LiveServer.email(id))
                #expect(mail["mailboxIds"]?[inboxId]?.bool == true)
            }
        }

        // Read and archive.
        let first = try #require(mine.first { $0.subject == subjects[0] })
        let emailId = try #require(try ctx.mail.read { try $0.messages(inThread: first.id) }.first?.id)
        try await ctx.fetchBody(emailId)
        #expect(try ctx.mail.read { try $0.bodyText(emailId) }?.contains("Synthetic body") == true)
        try await ctx.setSeen(threadId: first.id, true)
        try await ctx.archive(threadIds: [first.id])
        await ctx.waitForSync()
        let server = try await LiveServer.email(emailId)
        let archiveId = try #require(try ctx.mail.read { try $0.mailboxId(role: "archive") })
        #expect(server?["mailboxIds"]?[archiveId]?.bool == true)
        #expect(server?["keywords"]?["$seen"]?.bool == true)

        // Draft, then send, with a blind copy the server keeps on the draft.
        var draft = Draft(to: [EmailAddress(name: "Test", email: "courier-live@example.test")],
                          subject: "courier live \(tag) send", body: "Sent by the live loop test.")
        draft.bcc = [EmailAddress(email: "courier-live-bcc@example.test")]
        try await ctx.saveDraftLocally(draft)
        let saved = try await ctx.syncDraft(draft.id)
        #expect(saved?.isSynced == true)
        let stored = try await LiveServer.call { b, acct in
            b.add("Email/get", ["accountId": .string(acct), "ids": [.string(saved?.serverEmailId ?? "")], "properties": ["bcc"]])
        }
        #expect(stored["list"]?.array?.first?["bcc"]?.array?.first?["email"]?.string == "courier-live-bcc@example.test", "\(stored)")
        let intent = try await ctx.send(draftId: draft.id)
        #expect(intent.state == .submitted, "\(intent.error ?? "")")
        let submission = try await LiveServer.call { b, acct in
            b.add("EmailSubmission/get", ["accountId": .string(acct), "ids": [.string(intent.submissionId ?? "")], "properties": ["envelope"]])
        }
        let rcpt = submission["list"]?.array?.first?["envelope"]?["rcptTo"]?.array?.compactMap { $0["email"]?.string }
        #expect(rcpt?.contains("courier-live-bcc@example.test") == true, "the blind copy is in the envelope: \(submission)")
        #expect(try ctx.work.drafts().isEmpty)

        // Forward: a received file goes out again by its blob id, without a download.
        let filed = "courier live \(tag) file"
        try await LiveServer.importMessage(subject: filed, body: "The lease is attached.",
                                           attachment: (name: "lease.pdf", type: "application/pdf", data: Data("%PDF-1.4 synthetic".utf8)))
        await ctx.requestSync()
        await ctx.waitForSync()
        let filedId = try #require(try ctx.mail.read {
            try String.fetchOne($0, sql: "SELECT id FROM email WHERE subject = ?", arguments: [filed])
        })
        try await ctx.fetchBody(filedId)
        let file = try #require(try ctx.mail.read { try $0.attachments(filedId) }.first)
        var forward = Draft(to: [EmailAddress(email: "courier-live@example.test")], subject: "Fwd: \(filed)", body: "FYI")
        forward.attachments = [DraftAttachment(blobId: file.blobId, name: file.name, type: file.type, size: file.size)]
        try await ctx.saveDraftLocally(forward)
        let forwarded = try await ctx.send(draftId: forward.id)
        #expect(forwarded.state == .submitted, "\(forwarded.error ?? "")")
        // The server may replace the submitted copy with the message it built, so the sent mail is found by subject.
        let got = try await LiveServer.call { b, acct in
            let q = b.add("Email/query", ["accountId": .string(acct), "filter": ["subject": .string("Fwd: \(filed)")]])
            return b.add("Email/get", ["accountId": .string(acct), "#ids": q.ref("/ids"), "properties": ["attachments"]])
        }
        let out = got["list"]?.array?.compactMap { $0["attachments"]?.array }.first
        #expect(out?.compactMap { $0["name"]?.string } == ["lease.pdf"], "\(got)")

        // Kill and restart: a new context on the same files picks up from its saved state. A killed process
        // writes nothing more, so the old context's run finishes first: two contexts never share files.
        await ctx.waitForSync()
        await ctx.stop()
        ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let sent = try ctx.mail.read { db in try db.threads(in: try #require(try db.mailboxId(role: "sent"))) }
        #expect(sent.contains { $0.subject == "courier live \(tag) send" })
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)

        // Reconnect: with push running, a new message arrives without asking for a sync.
        await ctx.start()
        let events = ctx.events()
        try await Task.sleep(for: .seconds(1))
        let pushed = "courier live \(tag) pushed"
        try await LiveServer.importMessage(subject: pushed, body: "Arrives by push")
        let deadline = ContinuousClock.now + .seconds(10)
        var arrived = false
        for await e in events {
            if case .threadsChanged = e,
               try ctx.mail.read({ try String.fetchOne($0, sql: "SELECT id FROM email WHERE subject = ?", arguments: [pushed]) }) != nil {
                arrived = true
                break
            }
            if ContinuousClock.now > deadline { break }
        }
        #expect(arrived)
        await ctx.stop()
    }
}

enum LiveServer {
    static let env = ProcessInfo.processInfo.environment
    static var configured: Bool {
        guard let u = env["COURIER_IT_URL"].flatMap(URL.init(string:)), env["COURIER_IT_TOKEN"] != nil else { return false }
        return local(u)
    }

    static var url: URL { URL(string: env["COURIER_IT_URL"]!)! }
    static var token: String { env["COURIER_IT_TOKEN"]! }

    static func session() async throws -> JMAPSession {
        let s = try await JMAPClient(sessionURL: url, token: token).fetchSession()
        // A dev server behind a custom-domain route can advertise the production origin. Refuse it.
        try #require(local(URL(string: s.apiUrl)), "session apiUrl \(s.apiUrl) is not local")
        return s
    }

    static func local(_ u: URL?) -> Bool { ["127.0.0.1", "localhost", "::1"].contains(u?.host() ?? "") }

    static func call(_ build: (inout RequestBuilder, String) -> CallRef) async throws -> JSONValue {
        let client = JMAPClient(sessionURL: url, token: token)
        let acct = try await client.accountId()
        var b = RequestBuilder()
        let ref = build(&b, acct)
        return try await client.call(b).result(ref)
    }

    static func email(_ id: String) async throws -> JSONValue? {
        try await call { b, acct in
            b.add("Email/get", ["accountId": .string(acct), "ids": [.string(id)], "properties": ["mailboxIds", "keywords"]])
        }["list"]?.array?.first
    }

    /// Uploads a synthetic RFC 5322 message, with one attached file if given, and imports it into the inbox.
    static func importMessage(subject: String, body: String,
                              attachment: (name: String, type: String, data: Data)? = nil) async throws {
        let client = JMAPClient(sessionURL: url, token: token)
        var content = "Content-Type: text/plain; charset=utf-8\r\n\r\n\(body)\r\n"
        if let a = attachment {
            content = """
                Content-Type: multipart/mixed; boundary="b1"\r
                \r
                --b1\r
                Content-Type: text/plain; charset=utf-8\r
                \r
                \(body)\r
                --b1\r
                Content-Type: \(a.type); name="\(a.name)"\r
                Content-Disposition: attachment; filename="\(a.name)"\r
                Content-Transfer-Encoding: base64\r
                \r
                \(a.data.base64EncodedString())\r
                --b1--\r

                """
        }
        let raw = """
            From: Dana Synthetic <dana@example.test>\r
            To: Casey <casey@household.test>\r
            Subject: \(subject)\r
            Date: \(Date().formatted(.dateTime.locale(Locale(identifier: "en_US_POSIX"))))\r
            Message-ID: <\(UUID().uuidString)@example.test>\r
            MIME-Version: 1.0\r
            \(content)
            """
        let blobId = try await client.upload(data: Data(raw.utf8), contentType: "message/rfc822").blobId
        let inbox = try await call { b, acct in b.add("Mailbox/get", ["accountId": .string(acct), "ids": nil]) }["list"]?
            .array?.first { $0["role"]?.string == "inbox" }?["id"]?.string
        let result = try await call { b, acct in
            b.add("Email/import", ["accountId": .string(acct), "emails": [
                "m": ["blobId": .string(blobId), "mailboxIds": [try! #require(inbox): true]],
            ]])
        }
        #expect(result["created"]?["m"] != nil, "\(result)")
    }
}
