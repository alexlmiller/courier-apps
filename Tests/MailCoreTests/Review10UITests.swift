import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Review round 10: search, lanes and alert text.
@Suite struct Review10UITests {
    let search = SearchTests()

    /// `to:me` went to the index alone, which matches `team-alex@example.test` for `alex@example.test`.
    @Test func toMeMatchesOnlyThisAccountsAddresses() throws {
        let s = try search.store()
        try search.put(s, "mine", subject: "Plans", to: ["alex@example.test"], at: 30)
        try search.put(s, "team", subject: "Plans", to: ["team-alex@example.test"], at: 20)
        try search.put(s, "cc", subject: "Plans", to: ["sam@example.test"], cc: ["ALEX@example.test"], at: 10)
        #expect(try search.hits(s, "to:me") == ["mine", "cc"])
        #expect(try search.hits(s, "plans -to:me") == ["team"])
        #expect(try search.hits(s, "to:me OR subject:nothing") == ["mine", "cc"])
    }

    /// A combining mark alone matched an empty range, which never advanced.
    @Test func anEmptyMatchEndsTheScan() {
        let text = "Cafe\u{301} menu"
        #expect(SearchText.ranges(of: ["\u{301}"], in: text).count <= 1)
        _ = SearchText.snippet(text, terms: ["\u{301}"])
    }

    @Test func lanesNegateAGroupAndMatchSubdomains() throws {
        #expect(try LaneRule.parse("-(a:1 or b:2)") == .not(.or(.term("a", "1"), .term("b", "2"))))
        let c = LaneTests.context
        func m(_ rule: String, _ f: MessageFacts) throws -> Bool { try LaneRule.parse(rule).matches(f, c) }
        #expect(try m("to:@example.test", LaneTests.facts(to: ["me@team.example.test"])))
        #expect(try !m("to:@example.test", LaneTests.facts(to: ["me@notexample.test"])))
        #expect(try !m("from:@github.com", LaneTests.facts(from: "github.com")))
    }

    /// A server code fact kept its spaces in an alert, so the spaced display and the copy carried them.
    @Test func anAlertsCodeHasNoSpaces() {
        let m = AlertMessage(from: nil, subject: "Sign in", preview: "", keyFacts: [KeyFactDTO(kind: "code", value: "333 333")])
        #expect(m.code == "333333")
    }
}
