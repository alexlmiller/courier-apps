import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Search (design.md "Search"): the query language, the local index, and the server's hits.
@Suite struct SearchTests {
    let dir = URL.temporaryDirectory.appending(path: "courier-tests-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    let utc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()

    func query(_ s: String) -> SearchQuery { SearchQuery(s, now: t0, calendar: utc) }

    // MARK: Parsing

    @Test func wordsAndTermsParse() {
        typealias N = SearchQuery.Node
        #expect(query("lease").root == .text("lease", phrase: false))
        #expect(query("from:dana \"lease renewal\"").root == .and([.field(.from, "dana"), .text("lease renewal", phrase: true)]))
        #expect(query("from:\"Dana Whitlock\"").root == .field(.from, "Dana Whitlock"))
        // OR binds tighter than the implicit AND, as in Gmail.
        #expect(query("a b OR c").root == .and([.text("a", phrase: false), .or([.text("b", phrase: false), .text("c", phrase: false)])]))
        #expect(query("{a b}").root == .or([.text("a", phrase: false), .text("b", phrase: false)]))
        #expect(query("-is:read (x OR y)").root == .and([.not(.flag(.read)), .or([.text("x", phrase: false), .text("y", phrase: false)])]))
        #expect(query("has:attachment is:starred in:sent from:me to:me").root
            == .and([.attachment, .flag(.starred), .mailbox("sent"), .me(.from), .me(.to)]))
        #expect(query("larger:5m smaller:10k").root == .and([.larger(5 * 1024 * 1024), .smaller(10 * 1024)]))
        #expect(query("after:2024/03/15").root == .after(utc.date(from: DateComponents(year: 2024, month: 3, day: 15))!))
        #expect(query("newer_than:7d").root == .after(t0.addingTimeInterval(-7 * 86_400)))
        // Not a known term: a word like any other.
        #expect(query("re:lease").root == .text("re:lease", phrase: false))
    }

    @Test func termsStillBeingTypedAreLeftOut() {
        #expect(query("").isEmpty)
        #expect(query("from:").isEmpty)
        #expect(query("lease before:2024/1").root == .and([.text("lease", phrase: false), .before(utc.date(from: DateComponents(year: 2024, month: 1, day: 1))!)]))
        #expect(query("lease before:202").root == .text("lease", phrase: false))
        #expect(query("lease is:unr").root == .text("lease", phrase: false))
        #expect(query("\"lease ren").root == .text("lease ren", phrase: true))
        #expect(query("( lease").root == .text("lease", phrase: false))
        #expect(query("lease )").root == .text("lease", phrase: false))
        #expect(query("- -- !!").isEmpty)
    }

    @Test func highlightsAreWhatWasSearchedFor() {
        #expect(query("lease \"due date\" -draft subject:renewal from:dana").highlights == ["lease", "due date", "renewal"])
    }

    @Test func ftsStringsQuoteTheirInput() {
        #expect(SearchQuery.ftsString("lease", prefix: true) == "\"lease\"*")
        #expect(SearchQuery.ftsString("a", prefix: true) == "\"a\"")
        #expect(SearchQuery.ftsString("ai", prefix: true) == "\"ai\"")
        #expect(SearchQuery.ftsString("lea", prefix: true) == "\"lea\"*")
        #expect(SearchQuery.ftsString("x\" OR y", prefix: false) == "\"x  OR y\"")
        #expect(SearchQuery.ftsString("--", prefix: true) == nil)
    }

    @Test func outOfRangeTermsAreLeftOutRatherThanTrapping() {
        for term in ["larger:inf", "larger:-inf", "smaller:nan", "larger:1e20", "larger:9223372036854775807", "larger:99999999999999m",
                     "older_than:999999999999999999w", "newer_than:9223372036854775807d", "older_than:99999999y", "newer_than:4000000m"] {
            #expect(query(term).isEmpty, "\(term)")
            #expect(query("lease \(term)").root == .text("lease", phrase: false), "\(term)")
        }
        // The largest size a JMAP filter takes, and ten thousand years back, still parse.
        let env = SearchEnv(mailboxes: [], me: [])
        #expect(query("larger:9007199254740990").root == .larger(9_007_199_254_740_990))
        #expect(query("larger:9007199254740990").jmapFilter(env) == .filter(["minSize": .number(9_007_199_254_740_991)]))
        #expect(query("larger:9007199254740991").isEmpty)
        #expect(query("older_than:10000y").root != nil)
    }

    @Test func ccAndBccParseAsTheirOwnFields() {
        #expect(query("cc:me").root == .me(.cc))
        #expect(query("bcc:me").root == .me(.bcc))
        #expect(query("to:me").root == .me(.to))
        #expect(query("cc:lee").root == .field(.cc, "lee"))
    }

    // MARK: The local index

    func store() throws -> MailStore {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let s = try MailStore(path: dir.appending(path: "mail.sqlite").path)
        try s.write { db in
            for (id, name, role) in [("mb-inbox", "Inbox", "inbox"), ("mb-archive", "Archive", "archive"), ("mb-trash", "Trash", "trash"),
                                     ("mb-sent", "Sent", "sent"), ("mb-x", "Receipts", nil)] as [(String, String, String?)] {
                try db.upsertMailbox(MailboxDTO(id: id, name: name, parentId: nil, role: role, sortOrder: 0, totalEmails: 0, unreadEmails: 0))
            }
            try db.upsertIdentity(IdentityDTO(id: "id-me", name: "Alex", email: "alex@example.test", textSignature: nil))
        }
        return s
    }

    @discardableResult
    func put(_ s: MailStore, _ id: String, thread: String? = nil, subject: String, from: (String?, String) = ("Dana Whitlock", "dana@example.test"),
             to: [String] = ["alex@example.test"], cc: [String] = [], bcc: [String] = [], preview: String = "", mailbox: String = "mb-inbox",
             seen: Bool = true, attachment: Bool = false, at: TimeInterval = 0) throws -> String {
        try s.write { db in
            let t = try db.upsertEmail(EmailDTO(
                id: id, threadId: thread ?? "t-\(id)", mailboxIds: [mailbox: true], keywords: seen ? ["$seen": true] : [:],
                receivedAt: t0.addingTimeInterval(at), from: [EmailAddress(name: from.0, email: from.1)],
                to: to.map { EmailAddress(email: $0) }, cc: cc.isEmpty ? nil : cc.map { EmailAddress(email: $0) },
                bcc: bcc.isEmpty ? nil : bcc.map { EmailAddress(email: $0) }, subject: subject, hasAttachment: attachment, preview: preview))
            try db.rebuildThreads([t])
            return t
        }
    }

    func hits(_ s: MailStore, _ q: String) throws -> [String] {
        try s.read { try $0.search(query(q)).map(\.emailId) }
    }

    @Test func localSearchFindsWordsPeopleAndTerms() throws {
        let s = try store()
        try put(s, "a", subject: "Lease renewal for 14 Orchard", preview: "The landlord sent the café menu", at: 10)
        try put(s, "b", subject: "Invoice 2209", from: ("Sam Ortiz", "billing@vendor.test"), preview: "Payment due Friday", seen: false,
                attachment: true, at: 20)
        try put(s, "c", subject: "Weekend", from: ("Alex", "alex@example.test"), to: ["sam@example.test"], preview: "Hiking?",
                mailbox: "mb-sent", at: 30)
        try put(s, "d", subject: "Old lease", preview: "From last year", mailbox: "mb-archive", at: -400 * 86_400)
        try put(s, "e", subject: "Lease spam", preview: "Free money", mailbox: "mb-trash", at: 40)

        #expect(try hits(s, "lea") == ["a", "d"])            // a prefix, newest first, Trash left out
        #expect(try hits(s, "cafe") == ["a"])                 // accents ignored
        #expect(try hits(s, "from:dana") == ["a", "d"])
        #expect(try hits(s, "from:vendor.test") == ["b"])
        #expect(try hits(s, "from:\"Sam Ortiz\"") == ["b"])
        #expect(try hits(s, "to:sam") == ["c"])
        #expect(try hits(s, "from:me") == ["c"])
        #expect(try hits(s, "to:me") == ["b", "a", "d"])
        #expect(try hits(s, "is:unread") == ["b"])
        #expect(try hits(s, "has:attachment") == ["b"])
        #expect(try hits(s, "in:archive lease") == ["d"])
        #expect(try hits(s, "in:sent") == ["c"])
        #expect(try hits(s, "lease -orchard") == ["d"])
        #expect(try hits(s, "lease OR invoice") == ["b", "a", "d"])
        #expect(try hits(s, "subject:invoice") == ["b"])
        #expect(try hits(s, "\"renewal for\"") == ["a"])
        #expect(try hits(s, "after:2026/01/01 lease") == ["a"])
        #expect(try hits(s, "older_than:1y") == ["d"])
        #expect(try hits(s, "in:trash") == ["e"])
        #expect(try hits(s, "lease in:anywhere") == ["e", "a", "d"])
        #expect(try hits(s, "in:receipts").isEmpty)
        #expect(try hits(s, "in:nowhere lease").isEmpty)
        #expect(try hits(s, "-lease -invoice") == ["c"])
    }

    @Test func ccAndBccMatchOnlyTheirOwnHeader() throws {
        let s = try store()
        try put(s, "to", subject: "Plans", to: ["lee@example.test"], at: 30)
        try put(s, "cc", subject: "Plans", to: ["sam@example.test"], cc: ["lee@example.test"], at: 20)
        try put(s, "bcc", subject: "Plans", to: ["sam@example.test"], bcc: ["lee@example.test"], at: 10)
        try put(s, "me-cc", subject: "Minutes", to: ["sam@example.test"], cc: ["Alex@example.test"], at: 5)
        try put(s, "me-bcc", subject: "Minutes", to: ["sam@example.test"], bcc: ["alex@example.test"], at: 4)

        #expect(try hits(s, "to:lee") == ["to", "cc", "bcc"])        // any recipient, as in Gmail
        #expect(try hits(s, "cc:lee") == ["cc"])
        #expect(try hits(s, "bcc:lee@example.test") == ["bcc"])
        #expect(try hits(s, "cc:lee@example") == ["cc"])
        #expect(try hits(s, "plans -cc:lee") == ["to", "bcc"])
        #expect(try hits(s, "bcc:lee OR cc:lee") == ["cc", "bcc"])
        #expect(try hits(s, "cc:lee is:read") == ["cc"])
        #expect(try hits(s, "cc:sam").isEmpty)
        #expect(try hits(s, "cc:me") == ["me-cc"])
        #expect(try hits(s, "bcc:me") == ["me-bcc"])
        #expect(try hits(s, "minutes -bcc:me") == ["me-cc"])
        // The server is asked the same.
        let env = SearchEnv(mailboxes: [], me: ["alex@example.test"])
        #expect(query("cc:lee").jmapFilter(env) == .filter(["cc": "lee"]))
        #expect(query("bcc:me").jmapFilter(env) == .filter(["bcc": "alex@example.test"]))
        #expect(query("to:lee").jmapFilter(env) == .filter(["operator": "OR", "conditions": [["to": "lee"], ["cc": "lee"], ["bcc": "lee"]]]))
    }

    @Test func nestedNegationGroupsAndANegatedMailboxStillLeavesOutTrashAndSpam() throws {
        let s = try store()
        try s.write { db in
            try db.upsertMailbox(MailboxDTO(id: "mb-junk", name: "Junk", parentId: nil, role: "junk", sortOrder: 0, totalEmails: 0, unreadEmails: 0))
        }
        try put(s, "foo", subject: "Garden foo", at: 40)
        try put(s, "foo-bar", subject: "Garden foo bar", at: 30)
        try put(s, "foo-baz", subject: "Garden foo baz", at: 20)
        try put(s, "foo-bar-baz", subject: "Garden foo bar baz", at: 10)
        // foo, and not (bar without baz).
        #expect(try hits(s, "foo -(bar -baz)") == ["foo", "foo-baz", "foo-bar-baz"])
        #expect(try hits(s, "garden -(bar -baz) -foo").isEmpty)

        try put(s, "trashed", subject: "Lease copy", mailbox: "mb-trash", at: 50)
        try put(s, "junk", subject: "Lease offer", mailbox: "mb-junk", at: 60)
        try put(s, "kept", subject: "Lease", at: 5)
        #expect(try hits(s, "-in:spam lease") == ["kept"])
        #expect(try hits(s, "-in:trash lease") == ["kept"])
        #expect(try hits(s, "lease -(-in:trash)") == ["trashed"])
        let env = try s.read { try SearchEnv($0) }
        #expect(query("-in:spam lease").jmapFilter(env) == .filter(["operator": "AND", "conditions": [
            ["operator": "AND", "conditions": [["operator": "NOT", "conditions": [["inMailbox": "mb-junk"]]], ["text": "lease"]]],
            ["operator": "NOT", "conditions": .array(env.excluded.map { ["inMailbox": .string($0)] })],
        ]]))
    }

    @Test func rowsReadABodyOnlyForASnippetTheyNeed() throws {
        let s = try store()
        let text = String(repeating: "Unrelated words. ", count: 20) + "The elevator is closed."
        for i in 0..<5 {
            try put(s, "m\(i)", subject: "Notice \(i)", preview: i == 0 ? "The elevator again" : "Hello", at: Double(i))
            try s.write { db in
                try db.execute(sql: "INSERT INTO body (email_id, format, data, fetched_at, parts) VALUES (?, 'text', ?, 0, 2)",
                               arguments: ["m\(i)", BodyCodec.encode(text)])
                try db.indexForSearch(emailId: "m\(i)")
            }
        }
        func bodyReads(_ q: String, terms: [String]? = nil) throws -> (reads: Int, previews: [String]) {
            try s.read { db in
                let found = try db.search(query(q))
                var reads = 0
                db.trace { event in if case .statement(let st) = event, st.sql.contains("data") { reads += 1 } }
                defer { db.trace() }
                let rows = try db.searchRows(found, terms: terms ?? query(q).highlights, bodyLimit: 2)
                return (reads, rows.map(\.preview))
            }
        }
        // No words to show: no body is read.
        #expect(try bodyReads("is:read").reads == 0)
        // The preview holds the word for one; the subject for another ("notice"); the rest read a body each, up to the limit.
        #expect(try bodyReads("notice", terms: ["notice"]).reads == 0)
        let r = try bodyReads("elevator")
        #expect(r.reads == 2)
        #expect(r.previews.filter { $0.contains("The elevator is closed") }.count == 2)
        #expect(r.previews.contains("The elevator again"))
    }

    @Test func aThreadIsOneHitWithItsNewestMatch() throws {
        let s = try store()
        try put(s, "a", thread: "t", subject: "Lease", at: 10)
        try put(s, "b", thread: "t", subject: "Re: Lease", at: 20)
        try put(s, "c", thread: "t", subject: "Re: Lease and keys", at: 30)
        let found = try s.read { try $0.search(query("lease -keys")) }
        #expect(found.map(\.threadId) == ["t"])
        #expect(found.map(\.emailId) == ["b"])
    }

    @Test func aWordInManyMessagesReadsOnlyTheNewestUpToTheCap() throws {
        let s = try store()
        for i in 0..<30 { try put(s, "m\(i)", thread: "t\(i % 10)", subject: "Status \(i)", at: Double(i) * 60) }
        let found = try s.read { try $0.search(query("status"), cap: 3) }
        #expect(found.map(\.threadId) == ["t9", "t8", "t7"])
        #expect(found.map(\.emailId) == ["m29", "m28", "m27"])
    }

    @Test func aMessageWhoseDateMovesIsIndexedOnce() throws {
        let s = try store()
        try put(s, "a", subject: "Lease", at: 10)
        try put(s, "a", subject: "Lease", at: 5_000)
        func indexed() throws -> Int? { try s.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM email_fts WHERE email_fts MATCH 'lease'") } }
        #expect(try hits(s, "lease") == ["a"])
        #expect(try indexed() == 1)
        try s.write { db in _ = try db.deleteEmail("a") }
        #expect(try indexed() == 0)
    }

    @Test func bodiesAreIndexedWhenTheyArriveAndRowsShowWhereTheyMatched() throws {
        let s = try store()
        try put(s, "a", subject: "Building notice", preview: "Hello all")
        #expect(try hits(s, "elevator").isEmpty)
        let long = String(repeating: "Some text about the building. ", count: 20) + "The elevator is closed on Tuesday for repairs."
        try s.write { db in
            try db.execute(sql: "INSERT INTO body (email_id, format, data, fetched_at, parts) VALUES ('a', 'text', ?, 0, 2)",
                           arguments: [BodyCodec.encode(long)])
            try db.indexForSearch(emailId: "a")
        }
        #expect(try hits(s, "elevator") == ["a"])
        let rows = try s.read { db in try db.searchRows(try db.search(query("elevator")), terms: query("elevator").highlights) }
        #expect(rows.first?.preview.hasPrefix("…") == true)
        #expect(rows.first?.preview.contains("The elevator is closed on Tuesday") == true)
        // Deleting the message takes it out of the index.
        try s.write { db in _ = try db.deleteEmail("a") }
        #expect(try s.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM email_fts WHERE email_fts MATCH 'elevator'") } == 0)
    }

    @Test func messagesStoredBeforeTheIndexAreAddedAfterLaunch() throws {
        let s = try store()
        for i in 0..<1_234 { try put(s, "m\(i)", subject: "Note \(i)", preview: i == 1_000 ? "the walrus" : "") }
        // As the store stood before v11: nothing indexed, the backfill waiting.
        try s.write { db in
            try db.execute(sql: "DELETE FROM email_fts")
            try db.setMeta(MetaKey.searchBackfill, "0")
        }
        #expect(try hits(s, "walrus").isEmpty)
        #expect(try s.read { try $0.searchCoverage() }.indexing)
        var batches = 0
        while try s.indexBacklogBatch() { batches += 1 }
        #expect(batches == 2)
        #expect(try hits(s, "walrus") == ["m1000"])
        #expect(try s.read { try $0.searchCoverage() } == SearchCoverage(messages: 1_234, withText: 0, indexing: false))
    }

    @Test func snippetsAndMarks() {
        let text = "Hi Dana, the lease renewal is attached. Lease terms are unchanged."
        let marks = SearchText.ranges(of: ["lease"], in: text).map { String(text[$0]) }
        #expect(marks == ["lease", "Lease"])
        // Only at the start of a word.
        #expect(SearchText.ranges(of: ["ease"], in: text).isEmpty)
        #expect(SearchText.ranges(of: ["cafe"], in: "Le Café").count == 1)
        #expect(SearchText.snippet("Short note about the lease.", terms: ["lease"]) == "Short note about the lease.")
        #expect(SearchText.snippet("Nothing here", terms: ["lease"]) == nil)
        let long = "Thanks Alex. The landlord agreed to a twelve month term, so I will send the lease on Friday."
        #expect(SearchText.snippet(long, terms: ["lease"]) == "…so I will send the lease on Friday.")
    }

    // MARK: The server

    @Test func negatedListAndFromMeKeepMailWithNoListOrSender() throws {
        let s = try store()
        try put(s, "list", subject: "Release notes", at: 30)
        try put(s, "mine", subject: "Release plan", from: ("Alex", "alex@example.test"), at: 20)
        try put(s, "plain", subject: "Release party", at: 10)
        try put(s, "nobody", subject: "Release date", at: 5)
        try s.write { db in
            try db.execute(sql: "UPDATE email SET list_id = '<announce.github.example>' WHERE id = 'list'")
            try db.execute(sql: "UPDATE email SET from_email = NULL WHERE id = 'nobody'")
        }
        #expect(try hits(s, "list:github") == ["list"])
        #expect(try hits(s, "release -list:github") == ["mine", "plain", "nobody"])
        #expect(try hits(s, "release -from:me") == ["list", "plain", "nobody"])
    }

    @Test func anAddressTermWithNoWordIsLeftOut() {
        for t in ["from:@", "to:.", "cc:@.", "bcc:-"] {
            #expect(query(t).isEmpty, "\(t)")
            #expect(query("lease \(t)").root == .text("lease", phrase: false), "\(t)")
            #expect(query(t).jmapFilter(SearchEnv(mailboxes: [], me: [])) == nil, "\(t)")
        }
        #expect(query("from:me").root == .me(.from))
    }

    @Test func namingTrashStillLeavesOutSpamAndTheOtherWayAround() throws {
        let s = try store()
        try s.write { db in
            try db.upsertMailbox(MailboxDTO(id: "mb-junk", name: "Junk", parentId: nil, role: "junk", sortOrder: 0, totalEmails: 0, unreadEmails: 0))
        }
        try put(s, "trashed", subject: "Old note", mailbox: "mb-trash", at: 30)
        try put(s, "junk", subject: "Invoice offer", mailbox: "mb-junk", at: 20)
        try put(s, "kept", subject: "Invoice", at: 10)
        #expect(try hits(s, "in:trash OR invoice") == ["trashed", "kept"])
        #expect(try hits(s, "in:spam OR note") == ["junk"])
        #expect(try hits(s, "in:anywhere OR invoice") == ["trashed", "junk", "kept"])
        let env = try s.read { try SearchEnv($0) }
        #expect(query("in:trash OR invoice").jmapFilter(env) == .filter(["operator": "AND", "conditions": [
            ["operator": "OR", "conditions": [["inMailbox": "mb-trash"], ["text": "invoice"]]],
            ["operator": "NOT", "conditions": [["inMailbox": "mb-junk"]]],
        ]]))
    }

    @Test func aServerSearchAsksForNoMoreThanTheServersGetLimit() async throws {
        let server = FakeJMAPServer()
        server.with { $0.maxObjectsInGet = 3 }
        let ctx = try AccountContext(id: "test", directory: dir,
                                     client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.requestSync()
        await ctx.waitForSync()
        // Delivered after the sync, so every hit is also fetched to be stored.
        let ids = (0..<7).map { server.deliver(subject: "Zebra \($0)", at: t0.addingTimeInterval(Double($0))) }
        let hits = try #require(try await ctx.searchServer(query("zebra"), limit: 10))
        #expect(hits.map(\.emailId) == ids.reversed())
        #expect(try ctx.mail.read { try $0.searchRows(hits, terms: ["zebra"]) }.count == 7)
        // A small search still asks in one request.
        #expect(try #require(try await ctx.searchServer(query("zebra"), limit: 3)).count == 3)
        await ctx.stop()
    }

    @Test func filtersForTheServerAreStandardJMAP() throws {
        let env = SearchEnv(mailboxes: [("mb-inbox", "Inbox", "inbox"), ("mb-trash", "Trash", "trash"), ("mb-junk", "Junk", "junk")],
                            me: ["alex@example.test"])
        // In none of the excluded mailboxes, not merely in another one too.
        let outside: JSONValue = ["operator": "NOT", "conditions": [["inMailbox": "mb-trash"], ["inMailbox": "mb-junk"]]]
        #expect(query("lease").jmapFilter(env) == .filter(["operator": "AND", "conditions": [["text": "lease"], outside]]))
        #expect(query("from:dana -is:read in:inbox").jmapFilter(env) == .filter(["operator": "AND", "conditions": [
            ["operator": "AND", "conditions": [["from": "dana"], ["operator": "NOT", "conditions": [["hasKeyword": "$seen"]]],
                                               ["inMailbox": "mb-inbox"]]],
            outside,
        ]]))
        #expect(query("in:trash").jmapFilter(env) == .filter(["operator": "AND", "conditions": [["inMailbox": "mb-trash"], ["operator": "NOT", "conditions": [["inMailbox": "mb-junk"]]]]]))
        #expect(query("in:anywhere").jmapFilter(env) == .all)
        // No standard filter, or nothing to ask for: the server is not asked.
        #expect(query("list:announce").jmapFilter(env) == nil)
        #expect(query("in:nowhere").jmapFilter(env) == nil)
    }

    @Test func theServerFindsWhatIsNotOnThisDevice() async throws {
        let server = FakeJMAPServer()
        server.with { $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        let body = String(repeating: "Notes from the meeting. ", count: 10) + "The zebra crossing moves next week."
        let early = server.deliver(subject: "Street works", at: t0, body: body)
        server.deliver(subject: "Unrelated", at: t0.addingTimeInterval(10))
        let ctx = try AccountContext(id: "test", directory: dir,
                                     client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.requestSync()
        await ctx.waitForSync()
        // The word is past the stored preview, and the body was never opened.
        #expect(try ctx.mail.read { try $0.search(query("zebra")) }.isEmpty)
        // Mail the device has not synced yet comes back stored, so its row can be shown.
        let late = server.deliver(subject: "Zebra crossing photos", at: t0.addingTimeInterval(20), mailbox: "mb-archive")
        let hits = try #require(try await ctx.searchServer(query("zebra")))
        #expect(hits.map(\.emailId) == [late, early])
        #expect(try ctx.mail.read { try $0.searchRows(hits, terms: ["zebra"]) }.map(\.subject) == ["Zebra crossing photos", "Street works"])
        #expect(try await ctx.searchServer(query("list:x")) == nil)
        // Hits keep the query's order, whatever order `Email/get` lists them in.
        server.with { $0.reverseGets = true }
        #expect(try #require(try await ctx.searchServer(query("zebra"))).map(\.emailId) == [late, early])
    }
}

/// The search list's state in `AccountModel` (MailUI/Search.swift).
@Suite struct SearchModelTests {
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    /// Waits up to 10 seconds by the clock, so a busy machine running the whole suite still gets there.
    @MainActor func until(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
    }

    @MainActor func model(_ server: FakeJMAPServer) async throws -> AccountModel {
        let dir = URL.temporaryDirectory.appending(path: "courier-search-model-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.requestSync()
        await ctx.waitForSync()
        return AccountModel(record: AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test"), context: ctx)
    }

    @Test @MainActor func aNewSearchDropsTheOpenThreadItDoesNotFind() async throws {
        let server = FakeJMAPServer()
        for i in 0..<3 { server.deliver(subject: "Lease \(i)", at: t0.addingTimeInterval(Double(i))) }
        server.deliver(subject: "Invoice", at: t0.addingTimeInterval(10))
        let model = try await model(server)
        model.readsOnSelect = false
        model.selectedMailbox = .search("lease")
        try await until { !model.searchStatus.searching }
        #expect(model.rows.count == 3)
        #expect(!model.hasMore)
        let open = try #require(model.rows.first).id
        model.selection = open

        // The same search read again keeps the open thread.
        model.selectedMailbox = .search("lease")
        try await until { !model.searchStatus.searching }
        #expect(model.selection == open)

        // A search that doesn't find it shows only what it found, and closes it.
        model.selectedMailbox = .search("invoice")
        try await until { !model.searchStatus.searching }
        #expect(model.rows.map(\.subject) == ["Invoice"])
        #expect(model.selection == nil)
        #expect(!model.hasMore)
        await model.context.stop()
    }

    @Test @MainActor func theOpenThreadStaysAsItIsNowUntilItLeavesForTrash() async throws {
        let server = FakeJMAPServer()
        server.with { $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        for i in 0..<2 { server.deliver(subject: "Lease \(i)", at: t0.addingTimeInterval(Double(i))) }
        let model = try await model(server)
        model.readsOnSelect = false
        model.start()
        model.selectedMailbox = .search("lease is:unread")
        try await until { !model.searchStatus.searching }
        #expect(model.rows.count == 2)
        let open = try #require(model.rows.first).id
        model.selection = open

        // Read: it no longer matches, and stays as it is now, read.
        try await model.context.setSeen(threadId: open, true)
        try await until { model.rows.first { $0.id == open }?.unreadCount == 0 }
        #expect(model.rows.map(\.id).contains(open))
        #expect(model.rows.first { $0.id == open }?.unreadCount == 0)
        #expect(model.selection == open)

        // Moved to Trash, which the search leaves out: it goes, and closes.
        try await model.context.move(threadIds: [open], toRole: "trash")
        try await until { !model.rows.contains { $0.id == open } }
        #expect(!model.rows.contains { $0.id == open })
        #expect(model.selection == nil)
        await model.context.stop()
    }

    @Test @MainActor func aServerHitReadSinceItWasFoundLeavesAnUnreadSearch() async throws {
        let server = FakeJMAPServer()
        let body = String(repeating: "Notes from the meeting. ", count: 10) + "The zebra crossing moves next week."
        server.deliver(subject: "Street works", at: t0, body: body)
        server.deliver(subject: "Other", at: t0.addingTimeInterval(5))
        let model = try await model(server)
        model.readsOnSelect = false
        model.start()
        model.selectedMailbox = .search("zebra is:unread")
        try await until { model.searchStatus.server == .checked && !model.rows.isEmpty }
        #expect(model.searchStatus.fromServer == 1)
        let hit = try #require(model.rows.first).id

        try await model.context.setSeen(threadId: hit, true)
        try await until { model.rows.isEmpty }
        #expect(model.rows.isEmpty)
        #expect(model.searchStatus.fromServer == 0)
        await model.context.stop()
    }

    @Test @MainActor func aServerSearchWithNoConnectionSaysOffline() async throws {
        let server = FakeJMAPServer()
        server.deliver(subject: "Lease", at: t0)
        let model = try await model(server)
        server.with { $0.offline = true }
        model.selectedMailbox = .search("lease")
        try await until { model.searchStatus.server != .waiting && model.searchStatus.server != .checking }
        #expect(model.searchStatus.server == .offline)
        await model.context.stop()
    }
}
