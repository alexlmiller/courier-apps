import Foundation
import GRDB
import Testing
@testable import MailCore

/// Review round 7's P2 findings.
@Suite struct Review7Tests {
    private func body(_ json: String) throws -> EmailBodyDTO {
        try JSONDecoder.jmap.decode(EmailBodyDTO.self, from: Data(json.utf8))
    }

    /// A message can split its text around an attachment. Only the first part was kept, and a part cut at
    /// `maxBodyValueBytes` passed for the whole message.
    @Test func everyDisplayPartIsKeptAndACutPartIsMarked() throws {
        let plain = try body("""
            {"id": "e1", "textBody": [{"partId": "1", "type": "text/plain"}, {"partId": "3", "type": "text/plain"}],
             "htmlBody": [{"partId": "1", "type": "text/plain"}, {"partId": "3", "type": "text/plain"}],
             "bodyValues": {"1": {"value": "First half", "isTruncated": true}, "3": {"value": "second half"}}}
            """)
        let p = AccountContext.displayBody(plain)
        #expect(p.format == "text")
        #expect(p.text == "First half\nsecond half")
        #expect(p.truncated)

        let mixed = try body("""
            {"id": "e2", "textBody": [{"partId": "1", "type": "text/plain"}],
             "htmlBody": [{"partId": "2", "type": "text/html"}, {"partId": "4", "type": "image/png"}, {"partId": "5", "type": "text/plain"}],
             "bodyValues": {"1": {"value": "plain"}, "2": {"value": "<p>Hi</p>"}, "5": {"value": "a < b"}}}
            """)
        let m = AccountContext.displayBody(mixed)
        #expect(m.format == "html")
        #expect(m.text == "<p>Hi</p>\n<div style=\"white-space: pre-wrap\">a &lt; b</div>")
        #expect(!m.truncated)
    }

    // MARK: Server facts

    private let now = Date(timeIntervalSince1970: 1_780_000_000)
    private let dir = URL.temporaryDirectory.appending(path: "courier-review7-\(UUID().uuidString)")

    private func store() throws -> MailStore {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try MailStore(path: dir.appending(path: "mail.sqlite").path)
        try store.seed(mailboxes: [.seed(id: "mb-inbox", name: "Inbox", role: "inbox", sortOrder: 0)],
                       identities: [.seed(id: "id-me", name: "Alex", email: "me@example.test")])
        return store
    }

    private func message(_ id: String, subject: String, preview: String = "", keywords: [String] = [], list: Bool = false,
                         triage: TriageDTO? = nil, dmarc: String? = nil, age: TimeInterval = 120) -> SeedMessage {
        var e = EmailDTO.seed(id: id, threadId: "t-\(id)", mailboxIds: ["mb-inbox"], keywords: keywords,
                              receivedAt: now.addingTimeInterval(-age), from: EmailAddress(name: "Sender", email: "\(id)@example.test"),
                              to: [EmailAddress(name: "Alex", email: "me@example.test")], subject: subject, preview: preview,
                              messageId: "<\(id)@example.test>", size: 100)
        if list { e.listId = "<news.example.test>" }
        e.triage = triage
        e.authResult = dmarc.map { AuthResultDTO(dmarc: $0) }
        return SeedMessage(email: e, body: preview)
    }

    /// Reopening an older cache must not rewrite saved rules, ordering or exclusivity.
    @Test func storedLanesSurvivePlacementUpgrade() throws {
        let path = dir.appending(path: "mail.sqlite").path
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let first = try MailStore(path: path)
        let held = [
            Lane(id: "dev", name: "Dev", rule: "from:@github.com or from:@gitlab.com or from:@sentry.io or from:@cloudflare.com"),
            Lane(id: "newsletters", name: "Newsletters", rule: "fact:list"),
        ]
        try first.write { db in
            try db.setMeta(MetaKey.lanes, String(decoding: try JSONEncoder.jmap.encode(held), as: UTF8.self))
            try db.setMeta(MetaKey.laneDefaults, "2")
        }
        try first.close()
        let store = try MailStore(path: path)
        let lanes = try store.read { try $0.lanes() }
        #expect(lanes == held)
        #expect(try store.read { try $0.meta(MetaKey.laneDefaults) } == Lane.defaultsVersion)
    }

    @Test func theImportantLaneFollowsTheServersTriage() throws {
        let store = try store()
        try store.seed([
            message("high", subject: "Review requested", keywords: ["$important"], list: true, triage: TriageDTO(importance: "high")),
            message("demoted", subject: "From a person", triage: TriageDTO(importance: "normal")),
            message("untriaged-person", subject: "Lunch?"),
            message("untriaged-list", subject: "Weekly", list: true),
        ])
        let important = try store.read { try String.fetchAll($0, sql: "SELECT thread_id FROM thread_mailbox WHERE mailbox_id = 'lane:important' ORDER BY thread_id") }
        #expect(important == ["t-high"])
        #expect(Lane.defaults.first { $0.id == "important" }?.rule == "is:important")
    }

    /// The code beacon trusts only sure server-detected code keyFacts: untriaged mail and probable codes never
    /// raise a top Inbox beacon.
    @Test func theCodeBeaconTrustsTheServersFactsAndAuthentication() throws {
        let store = try store()
        try store.seed([message("spoof", subject: "Your sign-in code", preview: "Code 111111", dmarc: "fail")])
        #expect(try store.read { try $0.beacon(now: now) } == nil)
        try store.seed([message("claims", subject: "Your sign-in code", preview: "Code 222222", triage: TriageDTO(importance: "normal"))])
        #expect(try store.read { try $0.beacon(now: now) } == nil)
        try store.seed([message("server", subject: "Welcome", preview: "Hello",
                                triage: TriageDTO(importance: "high", keyFacts: [KeyFactDTO(kind: "code", value: "333 333")]))])
        #expect(try store.read { try $0.beacon(now: now) }?.kind == .code("333333"))
        try store.seed([message("probable", subject: "Your login code", preview: "444444",
                                triage: TriageDTO(importance: "normal", keyFacts: [KeyFactDTO(kind: "code", value: "444444", confidence: "probable")]),
                                dmarc: "pass", age: 60)])
        #expect(try store.read { try $0.beacon(now: now) }?.emailId == "server")
    }

    /// The beacon query ran 111 ms on a 300k inbox by reading the whole inbox and sorting it.
    @Test func theBeaconQueryReadsOnlyTheLastMinutes() throws {
        let store = try store()
        let plan = try store.read { db in
            try Row.fetchAll(db, sql: """
                EXPLAIN QUERY PLAN SELECT e.id FROM email e
                WHERE e.received_at >= ? AND EXISTS (SELECT 1 FROM email_mailbox m WHERE m.email_id = e.id AND m.mailbox_id = ?)
                ORDER BY e.received_at DESC LIMIT 20
                """, arguments: [0, "mb-inbox"]).map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("email_received") })
        #expect(!plan.contains { $0.contains("TEMP B-TREE") })
    }
}
