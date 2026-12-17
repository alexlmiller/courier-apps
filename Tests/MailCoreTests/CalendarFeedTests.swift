import Foundation
import GRDB
import Testing
@testable import MailCore

/// Outside calendars (cf-mail-server `docs/extensions/calendar.md`, Type: CalendarFeed; design.md "Calendar settings").
@Suite struct CalendarFeedTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-feeds-\(UUID().uuidString)")

    func context(feeds: Bool = true) throws -> AccountContext {
        server.with { $0.calendarEventAlerts = false; $0.calendarFeeds = feeds }
        return try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    @Test func feedsShowOnlyWhenTheServerOffersThem() async throws {
        let off = try context(feeds: false)
        await sync(off)
        #expect(off.feedLimits() == nil)
        #expect(!server.with { $0.requests.joined() }.contains { $0.hasPrefix("CalendarFeed/") })

        let on = FakeJMAPServer()
        on.with { $0.calendarEventAlerts = false; $0.calendarFeeds = true }
        let ctx = try AccountContext(id: "on", directory: dir.appending(path: "on"), client: JMAPClient(sessionURL: on.sessionURL, token: "t", transport: on))
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(ctx.feedLimits() == FeedLimits(maxFeeds: 20, minIntervalMinutes: 15))
        #expect(ctx.feedLimits()?.intervals.first == 15)
    }

    @Test func anAddIsListedAtOnceThenTakesTheServersCopy() async throws {
        let ctx = try context()
        await sync(ctx)
        try await ctx.addCalendarFeed(url: "https://cal.example.com/holidays.ics", name: "Holidays", color: "#10B981", alerts: false)
        let local = try #require(ctx.calendarFeeds().first)
        #expect(local.pending == true && local.urlHost == "cal.example.com" && local.status() == "Adding")
        await ctx.waitForSync()

        let feeds = ctx.calendarFeeds()
        #expect(feeds.count == 1)
        let f = try #require(feeds.first)
        #expect(!f.id.hasPrefix("new-") && f.pending == nil && f.name == "Holidays" && f.color == "#10B981")
        #expect(f.calendarHref == "/dav/calendars/acct/feed-\(f.id)/")
        #expect(f.status() == "Not updated yet")
        let create = try #require(server.with { $0.feedSets.first?["create"]?.object?.values.first })
        #expect(create["url"] == "https://cal.example.com/holidays.ics" && create["alerts"] == false)
        #expect(try ctx.mail.read { try $0.pendingOutboxCount() } == 0)
    }

    @Test func aChangeAndARemoveGoThroughTheOutbox() async throws {
        let ctx = try context()
        await sync(ctx)
        try await ctx.addCalendarFeed(url: "https://cal.example.com/a.ics", name: "Team", color: nil, alerts: false)
        await ctx.waitForSync()
        let id = try #require(ctx.calendarFeeds().first?.id)

        try await ctx.updateCalendarFeed(id, intervalMinutes: 60, alerts: true)
        #expect(ctx.calendarFeeds().first?.alerts == true)
        await ctx.waitForSync()
        #expect(server.with { $0.feeds[id]?["intervalMinutes"] } == 60)
        #expect(server.with { $0.feeds[id]?["alerts"] } == true)

        try await ctx.removeCalendarFeed(id)
        #expect(ctx.calendarFeeds().isEmpty)
        await ctx.waitForSync()
        #expect(server.with { $0.feeds.isEmpty })
        #expect(ctx.calendarFeeds().isEmpty)
    }

    @Test func aChangeToAnAddStillWaitingRidesInItsCreate() async throws {
        let ctx = try context()
        await sync(ctx)
        try await ctx.addCalendarFeed(url: "https://cal.example.com/a.ics", name: "Team", color: nil, alerts: false)
        let id = try #require(ctx.calendarFeeds().first?.id)
        try await ctx.updateCalendarFeed(id, alerts: true)
        await ctx.waitForSync()
        #expect(server.with { $0.feedSets.count } == 1)
        #expect(server.with { $0.feeds.values.first?["alerts"] } == true)
    }

    @Test func lostCreateReplySurvivesRestart() async throws {
        let ctx = try context()
        await sync(ctx)
        server.with { $0.dropAfter = ["CalendarFeed/set"] }
        try await ctx.addCalendarFeed(url: "https://cal.example.com/a.ics", name: "Team", color: nil, alerts: false)
        await ctx.waitForSync()
        let pending = try #require(ctx.calendarFeeds().first)
        #expect(pending.pending == true)
        #expect(server.with { $0.feeds.values.first?["creationId"]?.string } == pending.id)
        try await ctx.close()
        server.with { $0.dropAfter = [] }
        let reopened = try context()
        await sync(reopened)
        #expect(server.with { $0.feeds.count == 1 && $0.feedSets.count == 1 })
        #expect(reopened.calendarFeeds().first?.id == server.with { $0.feeds.keys.first })
        #expect(try reopened.mail.read { try $0.feedCommands().isEmpty })
    }

    @Test(arguments: [false, true]) func changeDuringCreate(remove: Bool) async throws {
        let ctx = try context()
        await sync(ctx)
        server.with { $0.holdMethod = "CalendarFeed/set" }
        try await ctx.addCalendarFeed(url: "https://cal.example.com/a.ics", name: "Team", color: nil, alerts: false)
        await server.methodGate.arrived()
        let id = try #require(ctx.calendarFeeds().first?.id)
        if remove { try await ctx.removeCalendarFeed(id) }
        else { try await ctx.updateCalendarFeed(id, intervalMinutes: 60, alerts: true) }
        server.methodGate.open()
        await ctx.waitForSync()
        if remove {
            #expect(server.with { $0.feeds.isEmpty })
            #expect(ctx.calendarFeeds().isEmpty)
        } else {
            #expect(server.with { $0.feeds.values.first?["alerts"] } == true)
            #expect(ctx.calendarFeeds().first?.intervalMinutes == 60)
        }
        #expect(try ctx.mail.read { try $0.feedCommands().isEmpty })
    }

    @Test func legacyLostReplyIsNeverRepeatedAfterStateChanges() async throws {
        server.with { $0.feedCreationId = false; $0.dropAfter = ["CalendarFeed/set"] }
        let ctx = try context()
        await sync(ctx)
        try await ctx.addCalendarFeed(url: "https://cal.example.com/a.ics", name: "Team", color: nil, alerts: false)
        await ctx.waitForSync()
        server.with { $0.dropAfter = [] }
        await sync(ctx)
        #expect(server.with { $0.feeds.count == 1 && $0.feedSets.count == 1 })
        #expect(ctx.calendarFeeds().contains { $0.refused == "unknown" })
    }

    @Test(arguments: [true, false]) func dialogKeepsTemporaryIDAcrossSync(keyed: Bool) async throws {
        server.with { $0.feedCreationId = keyed }
        let ctx = try context()
        await sync(ctx)
        server.with { $0.holdMethod = "CalendarFeed/set" }
        try await ctx.addCalendarFeed(url: "https://cal.example.com/a.ics", name: "Team", color: nil, alerts: false)
        await server.methodGate.arrived()
        let id = try #require(ctx.calendarFeeds().first?.id)
        server.methodGate.open()
        await ctx.waitForSync()
        try await ctx.updateCalendarFeed(id, alerts: true)
        await ctx.waitForSync()
        #expect(server.with { $0.feeds.values.first?["alerts"] } == true)
        try await ctx.removeCalendarFeed(id)
        await ctx.waitForSync()
        #expect(server.with { $0.feeds.isEmpty })
        #expect(try ctx.mail.read { try $0.feedCommands().isEmpty })
    }

    @Test func lostReplyThenRemoveDestroysTheMatchedFeed() async throws {
        let ctx = try context()
        await sync(ctx)
        server.with { $0.dropAfter = ["CalendarFeed/set"] }
        try await ctx.addCalendarFeed(url: "https://cal.example.com/a.ics", name: "Team", color: nil, alerts: false)
        await ctx.waitForSync()
        let id = try #require(ctx.calendarFeeds().first?.id)
        server.with { $0.dropAfter = [] }
        try await ctx.removeCalendarFeed(id)
        await ctx.waitForSync()
        #expect(server.with { $0.feeds.isEmpty && $0.feedSets.count == 2 })
        #expect(try ctx.mail.read { try $0.feedCommands().isEmpty })
    }

    @Test func lateLegacyCommitBetweenReadAndRetryDoesNotCreateTwice() async throws {
        server.with { $0.feedCreationId = false; $0.failBefore = ["CalendarFeed/set"] }
        let ctx = try context()
        await sync(ctx)
        try await ctx.addCalendarFeed(url: "https://cal.example.com/a.ics", name: "Team", color: nil, alerts: false)
        await ctx.waitForSync()
        server.with { $0.failBefore = []; $0.holdMethod = "CalendarFeed/set" }
        await ctx.requestSync()
        await server.methodGate.arrived()
        server.with { $0.feeds["late"] = ["name": "Team", "urlHost": "cal.example.com"] }
        server.methodGate.open()
        await ctx.waitForSync()
        #expect(server.with { $0.feeds.count == 1 && $0.feedSets.count == 1 })
        #expect(ctx.calendarFeeds().contains { $0.refused == "unknown" })
    }

    @Test func cancelledTimeoutStillCleansUpALateCommit() async throws {
        let ctx = try context()
        await sync(ctx)
        server.with { $0.failBefore = ["CalendarFeed/set"] }
        try await ctx.addCalendarFeed(url: "https://cal.example.com/a.ics", name: "Team", color: nil, alerts: false)
        await ctx.waitForSync()
        let id = try #require(ctx.calendarFeeds().first?.id)
        server.with { $0.failBefore = [] }
        try await ctx.removeCalendarFeed(id)
        await ctx.waitForSync()
        #expect(server.with { $0.feedSets.isEmpty })
        server.with { $0.feeds["late"] = ["name": "Team", "creationId": .string(id)] }
        await ctx.calendarChanged()
        await sync(ctx)
        #expect(server.with { $0.feeds.isEmpty && $0.feedSets.count == 1 })
        #expect(ctx.calendarFeeds().isEmpty)
    }

    @Test(arguments: ["forbidden", "accountReadOnly"]) func permanentRefusalRestoresServerValuesAndStopsRetrying(error: String) async throws {
        let ctx = try context()
        await sync(ctx)
        try await ctx.addCalendarFeed(url: "https://cal.example.com/a.ics", name: "Team", color: nil, alerts: false)
        await ctx.waitForSync()
        let id = try #require(ctx.calendarFeeds().first?.id)
        server.with { $0.methodErrors["CalendarFeed/set"] = error }
        try await ctx.removeCalendarFeed(id)
        await ctx.waitForSync()
        #expect(ctx.calendarFeeds().first?.id == id)
        #expect(try ctx.mail.read { try $0.feedCommands().isEmpty })
    }

    @Test func newerEditWinsAcrossCreateConflict() async throws {
        let ctx = try context()
        await sync(ctx)
        server.with { $0.holdMethod = "CalendarFeed/set"; $0.holdFeedRetry = true }
        try await ctx.addCalendarFeed(url: "https://cal.example.com/a.ics", name: "Team", color: nil, alerts: false)
        await server.methodGate.arrived()
        let id = try #require(ctx.calendarFeeds().first?.id)
        try await ctx.updateCalendarFeed(id, intervalMinutes: 60, alerts: true)
        server.with { $0.feeds["other"] = ["name": "Other"] }
        server.methodGate.open()
        await server.feedRetryGate.arrived()
        try await ctx.updateCalendarFeed(id, intervalMinutes: 120)
        server.feedRetryGate.open()
        await ctx.waitForSync()
        let feed = try #require(ctx.calendarFeeds().first { $0.name == "Team" })
        #expect(feed.intervalMinutes == 120 && feed.alerts == true)
        #expect(server.with { $0.feeds[feed.id]?["intervalMinutes"] } == 120)
        #expect(try ctx.mail.read { try $0.feedCommands().isEmpty })
    }

    @Test func missingDuplicateIsUnconfirmed() async throws {
        let ctx = try context()
        await sync(ctx)
        server.with { $0.feedAlreadyGone = true }
        try await ctx.addCalendarFeed(url: "https://cal.example.com/a.ics", name: "Team", color: nil, alerts: false)
        await ctx.waitForSync()
        #expect(ctx.calendarFeeds().first?.refused == "unknown")
        #expect(try ctx.mail.read { try $0.feedCommands().isEmpty })
    }

    @Test func repeatedConflictSchedulesRetryWithoutSpinning() async throws {
        let ctx = try context()
        await sync(ctx)
        server.with { $0.methodErrors["CalendarFeed/set"] = "stateMismatch" }
        try await ctx.addCalendarFeed(url: "https://cal.example.com/a.ics", name: "Team", color: nil, alerts: false)
        await ctx.waitForSync()
        #expect(await ctx.retryTask != nil)
        #expect(try ctx.mail.read { try $0.feedCommands().count } == 1)
        try await ctx.close()
    }

    @Test func aRefusedAddStaysWithItsReasonUntilRemoved() async throws {
        let ctx = try context()
        await sync(ctx)
        try await ctx.addCalendarFeed(url: "https://10.0.0.1/a.ics", name: "Local", color: nil, alerts: false)
        await ctx.waitForSync()
        let f = try #require(ctx.calendarFeeds().first)
        #expect(f.refused == "invalidProperties" && f.status() == "Address not allowed")
        let sets = server.with { $0.feedSets.count }
        try await ctx.removeCalendarFeed(f.id)
        await ctx.waitForSync()
        #expect(ctx.calendarFeeds().isEmpty)
        #expect(server.with { $0.feedSets.count } == sets)
    }

    @Test func aFeedsCalendarIsReadOnlyWhateverItsPrivileges() throws {
        let store = try MailStore(path: URL.temporaryDirectory.appending(path: "feeds-\(UUID().uuidString).sqlite").path)
        try store.write { db in
            try db.execute(sql: "INSERT INTO calendar (href, name, color, read_only, position) VALUES ('/dav/calendars/acct/feed-f1/', 'Holidays', NULL, 0, 0)")
            try db.execute(sql: "INSERT INTO calendar (href, name, color, read_only, position) VALUES ('/dav/calendars/acct/home/', 'Home', NULL, 0, 1)")
            try db.putFeed(CalendarFeed(id: "f1", name: "Holidays", calendarHref: "/dav/calendars/acct/feed-f1"))
        }
        let cals = try store.read { try $0.calendars() }
        // Writable calendars precede read-only feeds so duplicate-event merging keeps the editable copy.
        #expect(cals.map(\.name) == ["Home", "Holidays"])
        #expect(cals.map(\.readOnly) == [false, true])
    }

    @Test func statusReadsAsFewPlainWords() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var f = CalendarFeed(id: "f", name: "x")
        #expect(f.status(now: now) == "Not updated yet")
        f.lastSuccessAt = now.addingTimeInterval(-10)
        #expect(f.status(now: now) == "Updated just now")
        f.lastError = "http-404"
        #expect(f.status(now: now) == "Not found")
        f.lastError = "sealed"
        #expect(f.status(now: now) == "Add the address again")
        f.lastError = "http-502"
        #expect(f.status(now: now) == "Its server failed")
    }
}
