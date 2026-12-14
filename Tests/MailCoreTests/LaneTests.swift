import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Lanes (design.md "Lanes"): the rule language, placement without hidden priority, and lists kept by the
/// same rebuild that keeps the mailbox lists.
@Suite struct LaneTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-lanes-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    static func facts(from: String = "dana@example.test", to: [String] = ["me@example.test"], listId: String? = nil,
                      auto: String? = nil) -> MessageFacts {
        MessageFacts(from: from, recipients: to, cc: [], mailboxes: ["mb-inbox"], keywords: [], listId: listId,
                     hasUnsubscribe: false, precedence: nil, autoSubmitted: auto, isReply: false)
    }

    static var context: RuleContext { RuleContext(mailboxNames: ["mb-inbox": "Inbox"], mailboxRoles: ["mb-inbox": "inbox"],
                                     identities: ["me@example.test", "me@fund.example.test"]) { $0 == "pal@example.test" } }

    @Test func parsesTheWorkAppsExpressions() throws {
        #expect(try LaneRule.parse("a:1 b:2 or not c:3") == .or(.and(.term("a", "1"), .term("b", "2")), .not(.term("c", "3"))))
        #expect(try LaneRule.parse("(a:1 or b:2) and -c:3") == .and(.or(.term("a", "1"), .term("b", "2")), .not(.term("c", "3"))))
        #expect(try LaneRule.parse("subject:\"run failed:\" and reason:\"ci activity\"") == .and(.term("subject", "run failed:"), .term("reason", "ci activity")))
        #expect(try LaneRule.parse("") == .always)
        #expect(throws: LaneRule.ParseError.self) { try LaneRule.parse("(a:1") }
        #expect(throws: LaneRule.ParseError.self) { try LaneRule.parse("a:1 or") }
        #expect(throws: LaneRule.ParseError.self) { try LaneRule.parse("subject:\"unterminated") }
    }

    @Test func termsReadFactsPeopleAndMailboxes() throws {
        let c = Self.context
        func m(_ rule: String, _ f: MessageFacts) throws -> Bool { try LaneRule.parse(rule).matches(f, c) }
        #expect(try m("fact:list", Self.facts(listId: "<dev.example.test>")))
        #expect(try m("fact:bulk", Self.facts(auto: "auto-generated")))
        #expect(try !m("fact:bulk", Self.facts(auto: "no")))
        #expect(try m("from:known", Self.facts(from: "pal@example.test")))
        #expect(try m("from:@github.com", Self.facts(from: "notifications@github.com")))
        #expect(try m("from:@github.com", Self.facts(from: "x@mail.github.com")))
        #expect(try !m("from:@github.com", Self.facts(from: "x@notgithub.com")))
        #expect(try m("from:noreply", Self.facts(from: "no-reply@shop.example.test")))
        #expect(try m("identity:fund.example.test", Self.facts(to: ["me@fund.example.test"])))
        #expect(try !m("identity:fund.example.test", Self.facts(to: ["someone@fund.example.test"])))
        #expect(try m("to:me in:inbox", Self.facts()))
    }

    /// Without the server's triage, Important is people you've written to: a bank's alert or a shipping notice
    /// without bulk headers stays out. The server's level, when there is one, decides.
    @Test func importantFallsBackToKnownPeople() throws {
        let c = Self.context
        func important(_ f: MessageFacts) throws -> Bool { try LaneRule.parse("is:important").matches(f, c) }
        #expect(try important(Self.facts(from: "pal@example.test")))
        #expect(try !important(Self.facts(from: "alerts@bank.example.test")))
        #expect(try important(Self.facts(from: "pal@example.test", listId: "<l.example.test>")))
        var triaged = Self.facts(from: "alerts@bank.example.test")
        triaged.keywords = ["$important"]
        #expect(try important(triaged))
        var rated = Self.facts(from: "pal@example.test")
        rated.importance = "normal"
        #expect(try !important(rated))
    }

    /// The server's triage category places mail it triaged, whatever its headers say; header rules place the rest.
    @Test func configuredLanesFollowTheServersCategory() {
        let lanes = CompiledLanes(SampleMail.configuredLanes)
        let c = Self.context
        func triaged(_ category: String, from: String = "alerts@grafana.example.test", listId: String? = nil, auto: String? = nil) -> MessageFacts {
            var f = Self.facts(from: from, listId: listId, auto: auto)
            f.importance = "normal"
            f.category = category
            return f
        }
        #expect(lanes.place([triaged("dev", from: "notifications@github.com", listId: "<repo.github.com>")], c) == ["dev"])
        #expect(lanes.place([triaged("alert", auto: "auto-generated")], c) == ["dev"])
        #expect(lanes.place([triaged("pitch", from: "founder@startup.example.test")], c) == ["pitches"])
        #expect(lanes.place([triaged("transactional", from: "no-reply@shop.example.test")], c) == ["receipts"])
        for kind in ["marketing", "bulk"] {
            #expect(lanes.place([triaged(kind, from: "news@bank.example.test", listId: "<n.example.test>")], c) == ["marketing"])
        }
        // Un-forwarded newsletters, people, codes and the rest fall into Other.
        #expect(lanes.place([triaged("newsletter", from: "news@bank.example.test", listId: "<n.example.test>")], c) == ["other"])
        #expect(lanes.place([triaged("person", from: "dana@example.test", listId: "<l.example.test>")], c) == ["other"])
        #expect(lanes.place([triaged("code", from: "no-reply@bank.example.test", auto: "auto-generated")], c) == ["other"])
        #expect(lanes.place([triaged("other", from: "no-reply@shop.example.test")], c) == ["other"])
        // Untriaged mail keeps the header rules.
        #expect(lanes.place([Self.facts(from: "octocat@github.com")], c) == ["dev"])
        #expect(lanes.place([Self.facts(from: "no-reply@shop.example.test", auto: "auto-generated")], c) == ["receipts"])
    }

    /// Important displays exclusively over category splits while keeping the underlying category intact; other
    /// attention lanes overlap; a claiming category takes the thread from the others; a thread no category matches
    /// is in Other.
    @Test func placementHasNoHiddenPriority() {
        let lanes = CompiledLanes([
            Lane(id: "important", name: "Important", rule: "not fact:bulk", kind: .attention),
            Lane(id: "reply", name: "Reply", rule: "fact:reply", kind: .attention),
            Lane(id: "pitches", name: "Pitches", rule: "identity:fund.example.test", onlyHere: true),
            Lane(id: "news", name: "News", rule: "fact:list"),
            Lane(id: "dev", name: "Dev", rule: "from:@github.com"),
        ])
        let c = Self.context
        #expect(lanes.place([Self.facts()], c) == ["important"])
        #expect(lanes.place([Self.facts(from: "a@github.com", listId: "x")], c) == ["news", "dev"])
        #expect(lanes.place([Self.facts(to: ["me@fund.example.test"], listId: "x")], c) == ["pitches"])
        // A person replying on a list thread displays exclusively in Important, not duplicated into News.
        #expect(lanes.place([Self.facts(listId: "x"), Self.facts()], c) == ["important"])
        // Other attention lanes (e.g. Reply) still overlap category splits when the thread is not Important.
        var replyOnList = Self.facts(listId: "x")
        replyOnList.isReply = true
        #expect(lanes.place([replyOnList], c) == ["reply", "news"])
        // An important dev/commerce message keeps its underlying category but displays exclusively in Important.
        let defaults = CompiledLanes(SampleMail.configuredLanes)
        var importantDev = Self.facts(from: "notifications@github.com")
        importantDev.category = "dev"
        importantDev.importance = "high"
        importantDev.keywords = ["$important"]
        #expect(defaults.place([importantDev], c) == ["important"])
        // Dropping importance returns it straight to its underlying Dev split.
        importantDev.importance = "normal"
        importantDev.keywords = []
        #expect(defaults.place([importantDev], c) == ["dev"])
        // Non-important mail with no category still lands in Other.
        #expect(lanes.place([Self.facts(from: "stranger@example.test", auto: "auto-generated")], c) == ["other"])
        #expect(lanes.place([], c).isEmpty)
    }

    func context() throws -> AccountContext {
        let context = try AccountContext(id: "test", directory: dir,
                           client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        try context.mail.write { db in
            try db.setMeta(MetaKey.lanes, String(decoding: JSONEncoder.jmap.encode(SampleMail.configuredLanes), as: UTF8.self))
        }
        return context
    }

    func lane(_ ctx: AccountContext, _ id: String) throws -> [String] {
        try ctx.mail.read { db in try db.threads(in: Lane.listId(id)).map(\.subject) }
    }

    @Test func firstSyncPlacesInboxMailAgainOnceSentMailIsKnown() async throws {
        // The reply to pal is older than a full page of other mail, so it is stored after pal's inbox message.
        server.deliver(subject: "to pal", from: "me@example.test", to: ["pal@example.test"], at: t0, mailbox: "mb-sent")
        for i in 0..<250 { server.deliver(subject: "old \(i)", from: "bulk@example.test", at: t0.addingTimeInterval(Double(10 + i)), mailbox: "mb-archive", listId: "<b.example.test>") }
        server.deliver(subject: "from pal", from: "pal@example.test", at: t0.addingTimeInterval(1000), listId: "<l.example.test>")
        let ctx = try context()
        // First sync alone: a delta sync afterwards may place lanes again for its own reasons.
        try await ctx.firstSync()
        #expect(try lane(ctx, "important") == ["from pal"])
    }

    /// Marketing gets Delete like the other bulk splits (design.md "Clearing a lane"): its default rule negates only
    /// `is:` and `fact:` terms, which say nothing about who sent the mail or where it is, so it clears; a rule that
    /// negates a person or a mailbox still doesn't.
    @Test @MainActor func marketingClearsButARuleNegatingAPersonOrMailboxDoesNot() async throws {
        let marketing = try #require(SampleMail.configuredLanes.first { $0.id == "marketing" })
        #expect(marketing.rule.contains("not "))
        #expect(try LaneRule.parse(marketing.rule).negatesOperand() == false)
        for rule in ["category:marketing and not from:known", "category:marketing and not in:Receipts", "not list:<a.example.test> and fact:bulk"] {
            #expect(try LaneRule.parse(rule).negatesOperand(), "\(rule)")
        }
        server.with { $0.triage = true; $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        let promo = server.deliver(subject: "promo", from: "deals@shop.test", at: t0)
        server.with { $0.emails[promo]?.triage = ["importance": "low", "category": "marketing"] }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(try ctx.mail.read { try $0.clearable(rule: marketing.rule) })
        #expect(try !ctx.mail.read { try $0.clearable(rule: "category:marketing and not from:known") })
        let model = AccountModel(record: AccountRecord(id: "test", sessionURL: server.sessionURL, username: "u", name: "n"), context: ctx)
        #expect(model.clears(.lane("marketing")))
        #expect(model.clearCount(.lane("marketing")) == 1)
        // The Mac card's count, read off the main actor, agrees; Other and Important never clear.
        #expect(await model.clearCountInBackground(.lane("marketing")) == 1)
        #expect(await model.clearCountInBackground(.lane("other")) == 0)
        #expect(await model.clearCountInBackground(.lane("important")) == 0)
    }

    @Test @MainActor func deleteClearsTheStacksLaneEvenAfterAnotherListWasSelected() async throws {
        server.with { $0.triage = true; $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        let promo = server.deliver(subject: "promo", from: "deals@shop.test", at: t0)
        server.deliver(subject: "dana", at: t0.addingTimeInterval(1))
        server.with { $0.emails[promo]?.triage = ["importance": "low", "category": "marketing"] }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let model = AccountModel(record: AccountRecord(id: "test", sessionURL: server.sessionURL, username: "u", name: "n"), context: ctx)
        model.selectedMailbox = .lane("marketing")
        model.selectedMailbox = .role("inbox") // ⌘K moved the list while the stack stayed open
        #expect(model.offersDone)
        model.clearList(.lane("marketing"))
        for _ in 0..<200 where try !lane(ctx, "marketing").isEmpty { await Task.yield() }
        #expect(try lane(ctx, "marketing").isEmpty)
        #expect(try lane(ctx, "other") == ["dana"])
        model.selectedMailbox = .role("sent")
        #expect(!model.offersDone)
    }

    @Test @MainActor func deleteInASplitTrashesOnlySingleUnstarredEmailsAndLeavesThreadsUntouched() async throws {
        server.with { $0.triage = true; $0.mailboxes["mb-trash"] = ("Trash", "trash") }
        let promo = server.deliver(subject: "promo", from: "deals@shop.test", at: t0)
        let kept = server.deliver(subject: "kept", from: "deals@shop.test", at: t0.addingTimeInterval(1))
        let threaded1 = server.deliver(subject: "threaded", from: "deals@shop.test", at: t0.addingTimeInterval(2), thread: "t-multi")
        let threaded2 = server.deliver(subject: "Re: threaded", from: "deals@shop.test", at: t0.addingTimeInterval(3), thread: "t-multi")
        server.with {
            for id in [promo, kept, threaded1, threaded2] { $0.emails[id]?.triage = ["importance": "low", "category": "marketing"] }
        }
        server.setKeyword(kept, "$flagged", true)
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let model = AccountModel(record: AccountRecord(id: "test", sessionURL: server.sessionURL, username: "u", name: "n"), context: ctx)
        model.clearList(.lane("marketing"))
        for _ in 0..<200 where try lane(ctx, "marketing").contains("promo") { await Task.yield() }
        #expect(try Set(lane(ctx, "marketing")) == ["kept", "threaded"])
        let trash = try #require(try ctx.mail.read { try $0.mailboxId(role: "trash") })
        #expect(try ctx.mail.read { try $0.threads(in: trash).map(\.subject) } == ["promo"])
    }

    @Test func listsFollowSyncTriageAndWhoIWroteTo() async throws {
        server.deliver(subject: "to pal", from: "me@example.test", to: ["pal@example.test"], at: t0, mailbox: "mb-sent")
        server.deliver(subject: "from pal dev", from: "pal@example.test", at: t0.addingTimeInterval(1), listId: "<l.example.test>")
        server.deliver(subject: "ci", from: "notifications@github.com", at: t0.addingTimeInterval(2), listId: "<r.github.com>")
        server.deliver(subject: "dana", at: t0.addingTimeInterval(3))
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(try ctx.mail.read { try $0.laneSummaries() }.map(\.id) == ["important", "other", "admin", "dev", "receipts", "marketing", "pitches"])
        #expect(try lane(ctx, "important") == ["from pal dev"]) // known sender beats the list; dana is a stranger
        #expect(try lane(ctx, "dev") == ["ci"])
        #expect(try lane(ctx, "other") == ["dana"])

        let ci = try #require(try ctx.mail.read { try $0.threads(in: Lane.listId("dev")).first })
        try await ctx.archive(threadIds: [ci.id])
        #expect(try lane(ctx, "dev").isEmpty)

        try await ctx.setLanes([Lane(id: "everything", name: "All", rule: "", kind: .attention)])
        #expect(try lane(ctx, "everything") == ["dana", "from pal dev"])
        #expect(try lane(ctx, "important").isEmpty)
        #expect(try ctx.mail.read { try $0.laneSummaries() }.map(\.id) == ["everything", "other"])
    }

    @Test func guidedConditionsAreLiteralAndKeepTheWholeExpression() throws {
        typealias Field = RuleBuilder.Condition
        for field in Field.allCases {
            #expect(field.problem(field.example) == nil)
            let rule = field.adding(field.example, to: "", using: .or)
            #expect(Lane.ruleProblem(rule) == nil)
            let key = field == .domain ? "from" : field.rawValue
            let value = field == .domain ? "@example.com" : field.example.lowercased()
            #expect(try LaneRule.parse(rule) == .term(key, value))
        }
        let initial = "list:news.example or not subject:receipt"
        let next = Field.domain.adding(" @example.com ", to: initial, using: .and)
        #expect(next == "(\(initial)) and from:@example.com")
        #expect(Field.domain.adding("   ", to: initial, using: .or) == initial)
        #expect(Field.domain.problem("name@example.com") != nil)
        #expect(Field.domain.problem("@example.com") == nil)
        for invalid in ["known", "@example.com", "First name@example.com", "a@b@example.com"] {
            #expect(Field.from.problem(invalid) != nil)
        }
        #expect(Lane.ruleProblem("from:known") == nil)
        let quoted = #"price (\new) "today" or from:known"#
        let extended = Field.subject.adding(quoted, to: next, using: .or)
        #expect(try LaneRule.parse(extended) == .or(LaneRule.parse(next), .term("subject", quoted)))
    }

    @Test func signingRuleSurvivesSyncAndPreservesDisplayPriority() throws {
        let always = #"list:example.test or ((from:@docusign.net or from:@docusign.com) and (reason:"document signing" or sender:"via docusign" or subject:"complete with docusign" or subject:"please docusign" or subject:"signature requested"))"#
        var admin = Lane(id: "admin", name: "Admin", rule: "category:admin",
                         overrides: SplitOverrides(always: always, never: "subject:excluded"))
        let saved = Lane.savable([admin], over: [])
        #expect(saved == [admin])
        let value = try JSONDecoder.jmap.decode(JSONValue.self, from: JSONEncoder.jmap.encode(saved))
        let decoded = try LaneSync.decode(value)
        #expect(decoded.first?.overrides == admin.overrides)
        admin.overrides?.always = always + " and ("
        #expect(Lane.savable([admin], over: saved) == saved)

        let lanes = CompiledLanes(Lane.defaults + decoded)
        func placed(_ facts: MessageFacts) -> [String] { lanes.place([facts], Self.context) }
        #expect(placed(Self.facts(listId: "<example.test>")) == ["admin"])
        var message = Self.facts(from: "team@mail.docusign.com")
        message.category = "other"
        #expect(placed(message) == ["other"])
        message.importanceReason = "Document signing"
        #expect(placed(message) == ["admin"])
        message.importanceReason = ""
        message.fromName = "Dana via DocuSign"
        #expect(placed(message) == ["admin"])
        message.fromName = ""
        message.from = "team@docusign.net"
        for subject in ["Complete with DocuSign", "Please DocuSign", "Signature requested"] {
            message.subject = subject
            #expect(placed(message) == ["admin"])
        }
        message.from = "team@notdocusign.net"
        #expect(placed(message) == ["other"])
        message.from = "team@docusign.net"
        message.keywords = ["$important"]
        #expect(placed(message) == ["important"])
        message.keywords = []
        message.category = "admin"
        message.subject += " excluded"
        #expect(placed(message) == ["other"])
    }

    @Test func theRuleBuilderShowsSimpleRulesAsFields() throws {
        var b = try #require(RuleBuilder(rule: "from:@example.test or from:pal@example.test"))
        #expect(b.text(.from) == "@example.test, pal@example.test")
        b.setText("out for delivery, shipped", for: .subject)
        #expect(b.rule == "(from:@example.test or from:pal@example.test) and (subject:\"out for delivery\" or subject:shipped)")
        #expect(RuleBuilder(rule: b.rule) == b)
        #expect(RuleBuilder(rule: "")?.isEmpty == true)
        #expect(RuleBuilder(rule: "not from:@example.test") == nil)
        #expect(RuleBuilder(rule: "from:a@example.test or to:b@example.test") == nil)
        #expect(RuleBuilder(rule: "category:dev") == nil)
        #expect(RuleBuilder(rule: "(from:known") == nil)
        #expect(Lane.ruleProblem("(from:known")?.contains("isn’t closed") == true)
        #expect(Lane.ruleProblem("from:known )") == "“)” is out of place")
    }

    @Test func onlyCompleteSplitsAndRollupsAreSaved() {
        let saved = [Lane(id: "a", name: "A", rule: "from:@a.test", rollups: [RollupRule(id: "r", name: "R", rule: "subject:x")])]
        var edited = saved
        edited[0].rollups[0].rule = "subject:(" // being typed: the saved roll-up stays
        edited[0].rollups.append(RollupRule(id: "new", name: "", rule: "subject:y")) // no name yet: left out
        edited[0].name = "Renamed"
        edited.append(Lane(id: "b", name: "New Split", rule: "")) // no rule yet: left out
        edited.append(Lane(id: "c", name: "C", rule: "to:c@example.test"))
        let out = Lane.savable(edited, over: saved)
        #expect(out.map(\.id) == ["a", "c"])
        #expect(out[0].name == "Renamed")
        #expect(out[0].rollups == saved[0].rollups)
        var bad = edited
        bad[0].rule = "from:("
        #expect(Lane.savable(bad, over: saved)[0] == saved[0])
    }

    @Test func aRulePreviewCountsRecentInboxMatches() async throws {
        server.deliver(subject: "Your order shipped", from: "shop@store.example.test", at: t0)
        server.deliver(subject: "Lunch?", at: t0.addingTimeInterval(1))
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let p = try #require(ctx.rulePreview("from:@store.example.test or subject:invoice"))
        #expect(p.matched == 1 && p.scanned == 2 && p.examples == ["Your order shipped"])
        #expect(ctx.rulePreview("from:(") == nil)
    }
}
