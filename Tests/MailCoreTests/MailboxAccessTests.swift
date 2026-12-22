import Foundation
import Testing
import CryptoKit
import GRDB
@testable import PushCrypto
@testable import MailCore
@testable import MailUI

@Suite struct MailboxAccessTests {
    private func share(_ role: String) throws -> JMAPSession {
        var caps: [String: JSONValue] = [Capability.mail: [:], Capability.activity: [:]]
        if role != "read" { caps[Capability.outbound] = ["senderAccess": true, "sharedDraftKey": true] }
        if role == "send" { caps[Capability.submission] = [:] }
        let account = JMAPSession.Account(name: "Family", isPersonal: false, isReadOnly: role == "read", accountCapabilities: caps)
        return try JMAPSession(capabilities: caps, accounts: ["family": account], primaryAccounts: [Capability.mail: "personal"],
                               username: "sam", apiUrl: "", downloadUrl: "", uploadUrl: "", state: "1").selectingShare("family")
    }

    private func folder(_ submit: Bool) -> MailboxDTO {
        MailboxDTO(id: "drafts", name: "Drafts", myRights: ["mayAddItems": true, "mayRemoveItems": true, "maySetSeen": true,
                                                          "maySetKeywords": true, "maySubmit": submit])
    }

    private func senders(_ on: Bool) -> SenderList {
        let address = "family@household.test"
        return SenderList(accountId: "family", sendEnabled: on, addresses: [address], primary: address, granted: [address],
                          list: [IdentityDTO(id: "main", email: address)])
    }

    @Test func permissionsAreIntersectedAndMissingRightsFailClosed() throws {
        let read = try MailboxAccess.resolve(share("read"), mailboxes: [folder(true)], senders: nil)
        #expect(!read.writable && !read.mayMarkRead && !read.canSend && !read.canDraft && read.hasActivity)
        let organize = try MailboxAccess.resolve(share("organize"), mailboxes: [folder(false)], senders: senders(true))
        // Earlier shared servers have mailbox-wide flags. Even organizers must leave those alone.
        #expect(organize.canDraft && !organize.canSend && !organize.mayMarkRead && !organize.canDismiss)
        var current = try share("organize")
        current.accounts["family"]?.accountCapabilities[Capability.collaboration] = ["memberId": "sam", "canPost": true]
        current.capabilities[Capability.collaboration] = [:]
        let member = MailboxAccess.resolve(current, mailboxes: [folder(false)], senders: senders(true))
        #expect(member.canDraft && !member.canSend && member.mayMarkRead && member.canDismiss && member.canPostNote)
        #expect(!MailboxAccess.resolve(current, mailboxes: [], senders: senders(true)).mayMarkRead)
        let login = try share("send")
        #expect(MailboxAccess.resolve(login, mailboxes: [folder(true)], senders: senders(true)).canSend)
        #expect(!MailboxAccess.resolve(login, mailboxes: [folder(false)], senders: senders(true)).canSend)
        #expect(!MailboxAccess.resolve(login, mailboxes: [], senders: senders(true)).canSend)
        #expect(!MailboxAccess.resolve(login, mailboxes: [folder(true)], senders: nil).canSend)
        let disabled = MailboxAccess.resolve(login, mailboxes: [folder(true)], senders: senders(false))
        #expect(disabled.canDraft && !disabled.canSend)
        var older = login
        older.accounts["family"]?.accountCapabilities[Capability.outbound] = [:]
        #expect(!MailboxAccess.resolve(older, mailboxes: [folder(true)], senders: senders(true)).canSend)
    }

    @Test func historicalIdentityCannotBePickedOrQueuedWhenAccessIsReadOnly() throws {
        let access = try MailboxAccess.resolve(share("read"), mailboxes: [folder(false)], senders: senders(false))
        let db = try DatabaseQueue()
        try db.write { db in
            try db.execute(sql: "CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT); CREATE TABLE identity(id TEXT, email TEXT, name TEXT, text_signature TEXT, html_signature TEXT)")
            try db.setMeta("mail.access", String(decoding: JSONEncoder.jmap.encode(access), as: UTF8.self))
            try db.upsertIdentity(IdentityDTO(id: "past", email: "a@past.test"))
            try db.upsertIdentity(IdentityDTO(id: "main", email: "family@household.test"))
            #expect(try db.identities().map(\.id) == ["main"])
            #expect(throws: SendError.permissionDenied) { try db.enqueue(["m": ["keywords/$seen": true]]) }
        }
    }

    @Test func activityKeepsEveryDraftAndHidesOnlyFolderChangesByDefault() {
        func row(_ seq: Int, _ op: String, kind: String = "Email", id: String = "a", keywords: [String]? = nil) -> SharedActivity {
            SharedActivity(seq: seq, at: Int64(seq), actor: "member:lee", kind: kind, item: id, op: op, requestedBy: nil,
                           detail: keywords.map { .init(keywords: $0, mailboxes: nil, state: nil, email_id: nil) })
        }
        let first = row(1, "c", keywords: ["$draft", "$seen"])
        let folder = row(2, "u", kind: "Mailbox")
        let second = row(3, "c", id: "b", keywords: ["$draft"])
        let removed = row(4, "d")
        let send = row(5, "u", kind: "EmailSubmission")
        let history = [first, folder, second, removed, send]
        let feed = SharedActivityFeed(history)
        #expect(feed.folderCount == 1)
        #expect(feed.rows == [send, removed, second, first])
        #expect(SharedActivityFeed(history, showFolders: true).rows == [send, removed, second, folder, first])
        #expect(SharedActivityFeed([folder]).rows.isEmpty)
        #expect(first.summary(after: nil) == "Created a draft")
        #expect(removed.summary(after: first) == "Removed a draft")
        #expect(removed.summary(after: nil) == "Removed a message")
        #expect(removed.summary(after: second) == "Removed a message")
        #expect(removed.summary(after: row(3, "u", keywords: [])) == "Removed a message")
        #expect(removed.summary(after: row(5, "u", keywords: ["$draft"])) == "Removed a message")
        #expect(removed.summary(after: row(3, "u", kind: "Mailbox", keywords: ["$draft"])) == "Removed a message")
    }

    @Test func anEditNamesThePreviousDraftEvenOutsideTheCachedPage() throws {
        let json = #"{"seq":102,"actor":"member:lee","item":"v2","kind":"Email","op":"c","at":25,"detail":{"keywords":["$draft"],"draftReplaces":"v1"}}"#
        let edit = try JSONDecoder.jmap.decode(SharedActivity.self, from: Data(json.utf8))
        let cached = try JSONDecoder.jmap.decode(SharedActivity.self, from: JSONEncoder.jmap.encode(edit))
        #expect(SharedActivityFeed([cached]).rows == [edit])
        #expect(cached.summary(after: nil) == "Edited a draft")
        #expect(cached.previousDraftID == "v1")
        #expect(cached.item == "v2")
        #expect(cached.displayActor(in: [cached]) == "member:lee")
        let removal = SharedActivity(seq: 103, at: 26, actor: "member:lee", kind: "Email", item: "v2",
                                     op: "d", requestedBy: nil, detail: nil)
        #expect(SharedActivityFeed([cached, removal]).rows == [removal, cached])
        #expect(removal.summary(after: cached) == "Removed a draft")
    }

    private actor DraftServer: HTTPTransport {
        let mail = FakeJMAPServer()
        let session: JMAPSession
        var writes: [JSONValue] = []

        init(session: JMAPSession) { self.session = session }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            guard let data = request.httpBody else {
                return (try JSONEncoder.jmap.encode(session),
                        HTTPURLResponse(url: mail.sessionURL, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let body = try JSONDecoder.jmap.decode(JSONValue.self, from: data)
            for call in body["methodCalls"]?.array ?? [] where call.array?.first == "Email/set" {
                let args = try #require(call.array?[1])
                let linked = args["create"]?["draft"]?["draftReplaces"] != nil || args["draftReplacedBy"] != nil
                #expect(body["using"]?.array?.contains(.string(Capability.activity)) == linked)
                writes.append(args)
            }
            return try await mail.send(request)
        }
    }

    private func draftContext(_ dir: URL, draftEdits: Bool = true) async throws -> (AccountContext, DraftServer) {
        var session = try share("organize")
        session.apiUrl = "https://jmap.example.test/api"
        session.state = "0"
        session.accounts["acct"] = session.accounts.removeValue(forKey: "family")
        if draftEdits { session.accounts["acct"]?.accountCapabilities[Capability.activity] = ["draftEdits": true] }
        let server = DraftServer(session: session)
        let login = JMAPClient(sessionURL: server.mail.sessionURL, token: "test", transport: server)
        let client = JMAPClient(login: login, sharedAccountId: "acct", transport: server)
        let ctx = try AccountContext(id: "test", directory: dir, client: client)
        // Keep background sync from retrying the refused cleanup before the next edit.
        await ctx.suspend()
        let selected = try session.selectingShare("acct")
        let sender = senders(false)
        let access = MailboxAccess.resolve(selected, mailboxes: [folder(false)], senders: sender)
        try ctx.mail.write { db in
            try db.setMeta("mail.access", String(decoding: JSONEncoder.jmap.encode(access), as: UTF8.self))
            try db.upsertMailbox(MailboxDTO(id: "mb-drafts", name: "Drafts", role: "drafts"))
            try db.upsertIdentity(sender.list[0])
        }
        return (ctx, server)
    }

    @Test(arguments: [true, false])
    func sharedDraftCleanupKeepsExactLinksAcrossRetries(draftEdits: Bool) async throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (ctx, server) = try await draftContext(dir, draftEdits: draftEdits)
        let mail = server.mail
        var draft = Draft(subject: "One")
        try await ctx.saveDraftLocally(draft)
        let first = try #require(try await ctx.syncDraft(draft.id)?.serverEmailId)
        mail.with { $0.refuseDestroy = [first] }
        draft.subject = "Two"
        try await ctx.saveDraftLocally(draft)
        let second = try #require(try await ctx.syncDraft(draft.id)?.serverEmailId)
        #expect(try ctx.work.draft(draft.id)?.draftReplacedBy == (draftEdits ? [first: second] : nil))
        mail.with { $0.refuseDestroy = [] }
        draft.subject = "Three"
        try await ctx.saveDraftLocally(draft)
        let third = try #require(try await ctx.syncDraft(draft.id)?.serverEmailId)
        #expect(try ctx.work.draft(draft.id)?.draftReplacedBy == nil)
        try await ctx.discardDraft(draft.id)

        let writes = await server.writes
        try #require(writes.count == 6)
        #expect(writes[0]["create"]?["draft"]?["draftReplaces"] == nil)
        #expect(writes[1]["create"]?["draft"]?["draftReplaces"]?.string == (draftEdits ? first : nil))
        #expect(writes[2]["draftReplacedBy"]?.object == (draftEdits ? [first: .string(second)] : nil))
        #expect(writes[3]["create"]?["draft"]?["draftReplaces"]?.string == (draftEdits ? second : nil))
        let links: [String: JSONValue] = [first: .string(second), second: .string(third)]
        #expect(writes[4]["draftReplacedBy"]?.object == (draftEdits ? links : nil))
        #expect(writes[5]["destroy"] == .strings([third]))
        #expect(writes[5]["draftReplacedBy"] == nil)
        #expect(mail.with { $0.emails.isEmpty })
        try await ctx.close()
    }

    @Test func discardingDuringAnEditLeavesTheLastDeletionVisible() async throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (ctx, server) = try await draftContext(dir)
        var draft = Draft(subject: "One")
        let id = draft.id
        try await ctx.saveDraftLocally(draft)
        let first = try #require(try await ctx.syncDraft(id)?.serverEmailId)
        draft.subject = "Two"
        try await ctx.saveDraftLocally(draft)
        server.mail.with { $0.holdMethod = "Email/set" }
        let upload = Task { try await ctx.syncDraft(id) }
        await server.mail.methodGate.arrived()
        defer { server.mail.methodGate.open() }
        try await ctx.saveDraftLocally(draft) // Closing the editor writes the same text again.
        try await ctx.discardDraftLocally(id)
        server.mail.methodGate.open()
        #expect(try await upload.value == nil)
        let second = try #require(server.mail.with { $0.createArgs.keys.first { $0 != first } })
        let writes = await server.writes
        try #require(writes.count == 3)
        #expect(writes[2]["destroy"] == .strings([first, second]))
        #expect(writes[2]["draftReplacedBy"] == .object([first: .string(second)]))
        #expect(server.mail.with { $0.emails.isEmpty })
        try await ctx.close()
    }

    @Test func lostCreateIsNeverAssumedToBeTheConfirmedReplacement() async throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (ctx, server) = try await draftContext(dir)
        var draft = Draft(subject: "One")
        try await ctx.saveDraftLocally(draft)
        let first = try #require(try await ctx.syncDraft(draft.id)?.serverEmailId)
        draft.subject = "Two"
        try await ctx.saveDraftLocally(draft)
        server.mail.with { $0.dropAfter = ["Email/set"] }
        await #expect(throws: JMAPError.self) { try await ctx.syncDraft(draft.id) }
        #expect(try ctx.work.draft(draft.id)?.draftReplacedBy == nil)
        #expect(server.mail.with { $0.emails[first] != nil })
        server.mail.with { $0.dropAfter = [] }
        let saved = try #require(try await ctx.syncDraft(draft.id))
        let confirmed = try #require(saved.serverEmailId)
        let cleanup = try #require(await server.writes.last)
        #expect(cleanup["draftReplacedBy"] == .object([first: .string(confirmed)]))
        #expect(saved.lostCreates?.count == 1)
        #expect(server.mail.with { Array($0.emails.keys) } == [confirmed])
        try await ctx.close()
    }

    @Test func activityDistinguishesFlagsFromDelivery() throws {
        func row(_ json: String) throws -> SharedActivity {
            try JSONDecoder.jmap.decode(SharedActivity.self, from: Data(json.utf8))
        }
        let before = try row(#"{"seq":1,"actor":"member:sam","item":"a","kind":"Email","op":"u","at":20,"detail":{"keywords":[]}}"#)
        let read = try row(#"{"seq":7,"actor":"member:lee","item":"a","kind":"Email","op":"u","at":30,"detail":{"keywords":["$seen","$answered"]}}"#)
        #expect(read.summary(after: before) == "Marked read")
        let held = try row(#"{"seq":8,"actor":"server","item":"s","kind":"EmailSubmission","op":"u","at":40,"detail":{"state":"held","email_id":"a"}}"#)
        #expect(held.summary(after: nil) == "Submission • held")
        #expect(held.detail?.email_id == "a")
        let queued = try row(#"{"seq":3,"actor":"member:lee","item":"s","kind":"EmailSubmission","op":"c","at":22,"detail":{"state":"queued"}}"#)
        let sent = try row(#"{"seq":9,"actor":"server","item":"s","kind":"EmailSubmission","op":"u","at":41,"detail":{"state":"accepted"}}"#)
        let agent = try row(#"{"seq":10,"actor":"server","requestedBy":"agent:sam:key:school","item":"t","kind":"EmailSubmission","op":"u","at":45,"detail":{"state":"accepted"}}"#)
        #expect(held.displayActor(in: [queued]) == "server")
        #expect(sent.displayActor(in: [queued, held]) == "member:lee")
        #expect(sent.displayActor(in: [held]) == "server")
        #expect(agent.displayActor(in: []) == "agent:sam:key:school")
        #expect(agent.actor == "server")
    }

    @Test func readersAndOrganizersDoNotGetSendButtons() {
        #expect(AlertCategory.allowed(AlertCategory.mail, writable: false, submit: false).isEmpty)
        #expect(AlertCategory.allowed(AlertCategory.code, writable: false, submit: false) == AlertCategory.copyOnly)
        #expect(AlertCategory.allowed(AlertCategory.mail, writable: true, submit: false) == AlertCategory.organize)
        #expect(AlertCategory.allowed(AlertCategory.mail, writable: true, submit: true) == AlertCategory.mail)
    }

    @Test func relayRequiresProductionAndEncryption() throws {
        var login = try share("send")
        login.accounts["family"]?.accountCapabilities[Capability.apns] = ["direct": false, "relay": true, "encrypted": true]
        #expect(AccountContext.pushAvailability(login, mode: "relay", environment: "production").enabled)
        #expect(!AccountContext.pushAvailability(login, mode: "relay", environment: "sandbox").enabled)
        #expect(!AccountContext.pushAvailability(login, mode: "direct", environment: "production").enabled)
        login.accounts["family"]?.accountCapabilities[Capability.apns] = ["enabled": true]
        #expect(!AccountContext.pushAvailability(login, mode: "relay", environment: "production").enabled)
    }

    @Test func opensIndependentP256HKDFVectorAndRejectsChangedCiphertext() throws {
        // Independent Node vector. The two synthetic scalars repeat bytes 1 and 2, nonce repeats 3.
        let peer = try #require(Data(base64Encoded: "BFUPRxAD89+Xw99QaseX9nIfsaH7e49vg9IkSYplyI4kE2CT1wEuUJpzcVy9CwCjzA/0tcAbP/oZarH7MnA2uOY="))
        var box = try #require(Data(base64Encoded: "AwMDAwMDAwMDAwMDnYIdNwmQPhUTBnyhtIpyQXusgltbc5o8exMigf5BQRWi"))
        let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 1, count: 32))
        #expect(try PushCrypto.decrypt(box, peer: peer, key: key) == Data("synthetic preview".utf8))
        box[17] ^= 1
        #expect(throws: (any Error).self) { try PushCrypto.decrypt(box, peer: peer, key: key) }
    }
}
