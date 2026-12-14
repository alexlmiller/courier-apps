import Foundation
import Testing
@testable import MailCore
@testable import MailUI

/// Ranked first rows: ⌘K, `/` and the iPhone's field put what was run or opened recently and often first, after
/// the text match.
@MainActor @Suite struct FrecencyTests {
    let now = Date(timeIntervalSince1970: 1_780_000_000)

    private func store() -> Frecency {
        let name = "courier-frecency-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return Frecency(defaults: defaults)
    }

    @Test func recentUsesCountMoreThanOldOnes() {
        let f = store()
        f.record("a", at: now.addingTimeInterval(-30 * 86_400))
        f.record("a", at: now.addingTimeInterval(-30 * 86_400))
        f.record("b", at: now.addingTimeInterval(-3600))
        #expect(f.score("b", at: now) > f.score("a", at: now))
        #expect(f.score("never", at: now) == 0)
        #expect(f.best(["never", "a", "b"], at: now) == 2)
        #expect(f.best(["never"], at: now) == nil)
    }

    @Test func usesSurviveAReload() {
        let name = "courier-frecency-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        Frecency(defaults: defaults).record("cmd:done", at: now)
        #expect(Frecency(defaults: defaults).score("cmd:done", at: now) == 1)
    }

    @Test func frecencyOrdersWithinATextTierOnly() {
        let f = store()
        let list = [
            Command("go.drafts", "Go to Drafts") {},
            Command("go.done", "Go to Done") {},
            Command("done", "Done", keywords: ["archive"]) {},
        ]
        #expect(Commands.filter(list, "go", frecency: f, now: now).map(\.id) == ["go.drafts", "go.done"])
        f.record(Frecency.command("go.done"), at: now)
        #expect(Commands.filter(list, "go", frecency: f, now: now).map(\.id) == ["go.done", "go.drafts"])
        // A title-prefix match still beats a used command that only matches a later word.
        f.record(Frecency.command("go.done"), at: now)
        #expect(Commands.filter(list, "do", frecency: f, now: now).map(\.id) == ["done", "go.done"])
        // Nothing typed: the palette's own order.
        #expect(Commands.filter(list, "", frecency: f, now: now).map(\.id) == ["go.drafts", "go.done", "done"])
    }

    @Test func theTopHitIsACommandStartingWithTheTextThenAnOpenedResult() {
        let f = store()
        let list = [Command("go.inbox", "Go to Inbox") {}, Command("new", "New Message") {}]
        func hit(_ q: String, _ results: [String]) -> Commands.TopHit? {
            Commands.topHit(commands: Commands.filter(list, q, frecency: f, now: now), query: q, results: results,
                            account: "acct", frecency: f, now: now)
        }
        #expect(hit("new", ["t1"]) == .command("new"))
        #expect(hit("cabin", ["t1", "t2"]) == nil)
        f.record(Frecency.thread("t2", account: "acct"), at: now)
        #expect(hit("cabin", ["t1", "t2"]) == .thread("t2"))
        // Another account's opens don't count.
        #expect(Commands.topHit(commands: [], query: "cabin", results: ["t2"], account: "other", frecency: f, now: now) == nil)
        // A word inside the title ("inbox") yields to an opened result, and stands when there is none.
        #expect(hit("inbox", ["t2"]) == .thread("t2"))
        #expect(hit("inbox", ["t9"]) == .command("go.inbox"))
    }

    private func event(_ name: String, hours: Double, status: String? = nil) -> CalendarItem {
        CalendarItem(eventHref: name, recurrenceId: "", calendarHref: "c", calendarName: "Home", color: nil, uid: name,
                     start: now.addingTimeInterval(hours * 3600), end: now.addingTimeInterval((hours + 1) * 3600), allDay: false,
                     summary: name, location: nil, status: status, joinURL: nil, myPartstat: nil)
    }

    /// `/` events: upcoming before past, each part by frecency, then the store's order. A top hit in mail is upcoming
    /// within two weeks, not cancelled, and has every word in its title.
    @Test func searchEventsRankUpcomingFirstAndATitleMatchLeadsMail() {
        let f = store()
        let past = event("Lease signing", hours: -48), soon = event("Lease review", hours: 24), later = event("Dentist", hours: 30)
        f.record(Frecency.event(past.id, account: "a"), at: now)
        f.record(Frecency.event(later.id, account: "a"), at: now)
        f.record(Frecency.event(soon.id, account: "b"), at: now)
        #expect(EventResults.ranked([past, soon, later], account: "a", now: now, frecency: f).map(\.summary) == ["Dentist", "Lease review", "Lease signing"])
        let ranked = EventResults.ranked([past, soon, later], account: "a", now: now, frecency: f)
        #expect(EventResults.topHit(ranked, query: "lease", now: now)?.summary == "Lease review")
        #expect(EventResults.topHit(ranked, query: "lease review", now: now)?.summary == "Lease review")
        #expect(EventResults.topHit(ranked, query: "lease budget", now: now) == nil)
        #expect(EventResults.topHit(ranked, query: "with:dana lease", now: now) == nil)
        #expect(EventResults.topHit([event("Lease far", hours: 24 * 20)], query: "lease", now: now) == nil)
        #expect(EventResults.topHit([event("Lease off", hours: 2, status: "CANCELLED")], query: "lease", now: now) == nil)
    }
}
