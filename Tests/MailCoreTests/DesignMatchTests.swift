import Foundation
import GRDB
import Testing
@testable import MailCore

/// The pieces the design pass added (design.md "Codes", "Beacons", "Reading"): sign-in codes found in stored
/// text, the beacon query, the List-Unsubscribe header and the names a thread row shows.
@Suite struct DesignMatchTests {
    let dir = URL.temporaryDirectory.appending(path: "courier-design-\(UUID().uuidString)")
    let now = Date(timeIntervalSince1970: 1_780_000_000)

    // MARK: Sign-in codes

    @Test func resolvesOnlyServerFactsAndDistinguishesProbable() {
        let sure = TriageDTO(importance: "high", keyFacts: [KeyFactDTO(kind: "code", value: "482 913")])
        let probable = TriageDTO(importance: "normal", keyFacts: [KeyFactDTO(kind: "code", value: "918273", confidence: "probable")])
        #expect(SignInCode.resolve(triage: sure) == "482913")
        #expect(SignInCode.resolve(triage: probable) == nil)
        #expect(SignInCode.resolve(triage: probable, includeProbable: true) == "918273")
        // Untriaged mail is never guessed client-side.
        #expect(SignInCode.resolve(triage: nil, subject: "Your sign-in code", preview: "Your code is 482913") == nil)
    }

    @Test func spacesSixAndEightDigitCodes() {
        #expect(SignInCode.spaced("482913") == "482 913")
        #expect(SignInCode.spaced("12345678") == "1234 5678")
        #expect(SignInCode.spaced("4821") == "4821")
    }

    // MARK: Beacon

    @Test func beaconIsTheNewestFreshSureCodeInTheInboxNotDismissed() throws {
        let store = try makeStore()
        try store.write { db in
            func put(_ id: String, minutesAgo: Double, mailbox: String = "mb-inbox", triage: TriageDTO? = nil) throws {
                let e = EmailDTO(id: id, threadId: "t-\(id)", mailboxIds: [mailbox: true], keywords: [:],
                                 receivedAt: now.addingTimeInterval(-minutesAgo * 60),
                                 from: [EmailAddress(name: "GitHub", email: "noreply@github.example")],
                                 to: [EmailAddress(name: "Alex", email: "me@example.test")],
                                 subject: "Code", preview: "", triage: triage)
                try db.rebuildThreads([try db.upsertEmail(e)])
            }
            try put("old", minutesAgo: 30, triage: TriageDTO(importance: "high", keyFacts: [KeyFactDTO(kind: "code", value: "111111")]))
            try put("new", minutesAgo: 2, triage: TriageDTO(importance: "high", keyFacts: [KeyFactDTO(kind: "code", value: "222222")]))
            try put("prob", minutesAgo: 1, triage: TriageDTO(importance: "normal", keyFacts: [KeyFactDTO(kind: "code", value: "444444", confidence: "probable")]))
            try put("plain", minutesAgo: 1)
            try put("archived", minutesAgo: 1, mailbox: "mb-archive", triage: TriageDTO(importance: "high", keyFacts: [KeyFactDTO(kind: "code", value: "333333")]))
        }
        let b = try store.read { try $0.beacon(now: now) }
        #expect(b?.kind == .code("222222"))
        #expect(b?.emailId == "new")
        #expect(b?.sender == "GitHub")
        // Dismissed: the older code is past its lifetime and probable never triggers a beacon, so nothing shows.
        #expect(try store.read { try $0.beacon(now: now, dismissed: ["new"]) } == nil)
        // Past the lifetime, the newest one goes too.
        #expect(try store.read { try $0.beacon(now: now.addingTimeInterval(Beacon.codeLifetime)) } == nil)
    }

    // MARK: Unsubscribe

    @Test func unsubscribeTakesTheFirstHTTPSLinkAndMailto() throws {
        let u = try #require(Unsubscribe(header: "<mailto:leave@news.example?subject=stop>, <http://news.example/u>, <https://news.example/u/1>, <https://news.example/u/2>"))
        #expect(u.web?.absoluteString == "https://news.example/u/1")
        #expect(u.mail?.absoluteString == "mailto:leave@news.example?subject=stop")
        #expect(u.mailTarget?.address == "leave@news.example")
        #expect(u.mailTarget?.subject == "stop")
    }

    @Test func unsubscribeIgnoresOtherSchemesAndJunk() {
        #expect(Unsubscribe(header: nil) == nil)
        #expect(Unsubscribe(header: "<http://news.example/u>, <javascript:alert(1)>, junk") == nil)
        #expect(Unsubscribe(header: "<mailto:leave@news.example>")?.mailTarget?.subject == "unsubscribe")
    }

    @Test func unsubscribeHeaderIsStored() throws {
        let store = try makeStore()
        var m = message("n", subject: "Weekly", preview: "News", minutesAgo: 5)
        m.email.listUnsubscribe = "<https://news.example/u>"
        m.email.keywords = ["courier-unsubscribed": true]
        try store.seed([m])
        let stored = try store.read { try String.fetchOne($0, sql: "SELECT list_unsubscribe FROM email WHERE id = 'n'") }
        #expect(stored == "<https://news.example/u>")
        let thread = try store.read { try $0.messages(inThread: "t-n") }
        #expect(thread.first?.unsubscribed == true)
    }

    // MARK: Names on a row

    @Test func oneOtherPersonShowsByFullName() {
        let mine: Set<String> = ["me@example.test"]
        #expect(Participants.list([(name: "Dana Whitlock", email: "dana@example.test"), (name: "Alex", email: "me@example.test")], mine: mine)
                == ["Dana Whitlock", "me"])
        #expect(Participants.list([(name: "Alex", email: "me@example.test"), (name: "Sam Ortega", email: "sam@example.test")], mine: mine)
                == ["me", "Sam Ortega"])
        #expect(Participants.list([(name: nil, email: "me@example.test")], mine: mine) == ["me"])
    }

    @Test func severalPeopleShowByFirstNameExceptATitle() {
        let list = Participants.list([(name: "Dana Whitlock", email: "dana@example.test"), (name: "Dr. Hsu's office", email: "hsu@example.test"),
                                      (name: "Sam Ortega", email: "sam@example.test"), (name: "Dana Whitlock", email: "dana@example.test")],
                                     mine: [])
        #expect(list == ["Dana", "Dr. Hsu's office", "Sam"])
        #expect(Participants.list([(name: " ", email: "x@example.test")], mine: []) == ["x@example.test"])
    }

    @Test func threadRowKeepsTheLastThreeNamesWithMe() throws {
        let store = try makeStore()
        try store.seed([
            message("a", subject: "Lease", preview: "Draft", minutesAgo: 30, thread: "t", from: ("Dana Whitlock", "dana@example.test")),
            message("b", subject: "Re: Lease", preview: "14 months?", minutesAgo: 20, thread: "t", from: ("Alex", "me@example.test")),
            message("c", subject: "Re: Lease", preview: "Agreed", minutesAgo: 10, thread: "t", from: ("Dana Whitlock", "dana@example.test")),
        ])
        let names = try store.read { try String.fetchOne($0, sql: "SELECT participants FROM thread_row WHERE thread_id = 't' LIMIT 1") }
        #expect(names?.contains("Dana Whitlock") == true)
        #expect(names?.contains("me") == true)
        #expect(names?.contains("Alex") == false)
    }

    /// More than three people: the row names the three who joined last.
    @Test func threadRowDropsTheEarliestOfFourNames() throws {
        let store = try makeStore()
        try store.seed([
            message("z", subject: "Lease", preview: "Hi", minutesAgo: 40, thread: "t", from: ("Olive Stone", "olive@example.test")),
            message("a", subject: "Re: Lease", preview: "Draft", minutesAgo: 30, thread: "t", from: ("Dana Whitlock", "dana@example.test")),
            message("b", subject: "Re: Lease", preview: "14 months?", minutesAgo: 20, thread: "t", from: ("Alex", "me@example.test")),
            message("c", subject: "Re: Lease", preview: "Agreed", minutesAgo: 10, thread: "t", from: ("Sam Reyes", "sam@example.test")),
        ])
        let names = try store.read { try String.fetchOne($0, sql: "SELECT participants FROM thread_row WHERE thread_id = 't' LIMIT 1") }
        #expect(names == "Dana, me, Sam")
    }

    // MARK: Helpers

    private func makeStore() throws -> MailStore {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try MailStore(path: dir.appending(path: "mail.sqlite").path)
        try store.seed(mailboxes: [.seed(id: "mb-inbox", name: "Inbox", role: "inbox", sortOrder: 0),
                                   .seed(id: "mb-archive", name: "Archive", role: "archive", sortOrder: 1)],
                       identities: [.seed(id: "id-me", name: "Alex", email: "me@example.test")])
        return store
    }

    private func message(_ id: String, subject: String, preview: String, minutesAgo: Double, mailbox: String = "mb-inbox",
                         thread: String? = nil, from: (String, String) = ("GitHub", "noreply@github.example")) -> SeedMessage {
        SeedMessage(email: .seed(id: id, threadId: thread ?? "t-\(id)", mailboxIds: [mailbox], keywords: [],
                                 receivedAt: now.addingTimeInterval(-minutesAgo * 60),
                                 from: EmailAddress(name: from.0, email: from.1), to: [EmailAddress(name: "Alex", email: "me@example.test")],
                                 subject: subject, preview: preview, messageId: "<\(id)@example.test>", size: 100),
                    body: preview)
    }
}
