import CoreSpotlight
import Foundation
import Testing
import UserNotifications
@testable import PushCrypto
@testable import MailCore
@testable import MailUI

/// Unit tests covering Phase B shared `MailUI` & `CourierMac` UX polish helpers.
@Suite @MainActor struct UXPolishUITests {

    // MARK: - Command Palette Fuzzy Matching

    @Test func commandPaletteFuzzySubsequenceAndTiers() {
        #expect(Commands.isSubsequence("snz", of: "snooze"))
        #expect(Commands.isSubsequence("gm", of: "go to mailbox"))
        #expect(!Commands.isSubsequence("zs", of: "snooze"))

        let cmd = Command("go.snoozed", "Go to Snoozed", keys: "G H") {}
        // Tier 0: prefix of title
        #expect(Commands.tier(cmd, "go") == 0)
        // Tier 1: prefix of a word inside title
        #expect(Commands.tier(cmd, "snooz") == 1)
        // Tier 2: substring inside title
        #expect(Commands.tier(cmd, "nooz") == 2)
        // Tier 4: fuzzy subsequence (e.g. "gsnz" matches "G...o to Sn...z...")
        #expect(Commands.tier(cmd, "gsnz") == 4)
        // Non-match returns nil
        #expect(Commands.tier(cmd, "xyz") == nil)

        let items = [
            Command("a", "Archive") {},
            Command("b", "Go to Snoozed") {},
            Command("c", "Snooze") {},
        ]
        let filtered = Commands.filter(items, "snz")
        #expect(filtered.map(\.id) == ["b", "c"] || filtered.map(\.id) == ["c", "b"])
        #expect(Set(filtered.map(\.id)) == ["b", "c"])
    }

    // MARK: - Recent Searches

    @Test func recentSearchesDedupCapAndRemove() {
        let acct = "test-recent-\(UUID().uuidString)"
        defer { RecentSearches.clear(accountId: acct) }

        #expect(RecentSearches.load(accountId: acct).isEmpty)

        // Blank strings are ignored
        _ = RecentSearches.record("   ", accountId: acct)
        #expect(RecentSearches.load(accountId: acct).isEmpty)

        // Record & case-insensitive dedup promotes to top
        _ = RecentSearches.record("from:alice", accountId: acct)
        _ = RecentSearches.record("invoice", accountId: acct)
        let deduped = RecentSearches.record("FROM:ALICE", accountId: acct)
        #expect(deduped == ["FROM:ALICE", "invoice"])

        // Cap at RecentSearches.maxCount (8)
        for i in 1...10 {
            _ = RecentSearches.record("query-\(i)", accountId: acct)
        }
        let loaded = RecentSearches.load(accountId: acct)
        #expect(loaded.count == RecentSearches.maxCount)
        #expect(loaded.first == "query-10")

        // Remove single entry
        let afterRemove = RecentSearches.remove("query-10", accountId: acct)
        #expect(!afterRemove.contains("query-10"))
        #expect(afterRemove.first == "query-9")

        // Clear all
        RecentSearches.clear(accountId: acct)
        #expect(RecentSearches.load(accountId: acct).isEmpty)
    }

    // MARK: - Composer: sameContent, Signatures, Inline CID Replacement

    @Test func composerSameContentDetectsFormatLinksAndTrackChanges() {
        let a = Draft(id: "d1", to: [EmailAddress(email: "a@example.com")], subject: "Hi", body: "Hello world")
        var b = a
        #expect(ComposerSession.sameContent(a, b))

        b.format = RichFormat(spans: [RichFormat.Span(location: 0, length: 5, style: .bold)])
        #expect(!ComposerSession.sameContent(a, b))

        b = a
        b.links = [LinkSpan(location: 0, length: 5, url: "https://example.com")]
        #expect(!ComposerSession.sameContent(a, b))

        b = a
        b.track = true
        #expect(!ComposerSession.sameContent(a, b))
    }

    @Test func appendingSignatureBehavior() {
        // Empty/whitespace signature is a no-op
        #expect(AccountModel.appendingSignature("", to: "Hello", isReply: false) == "Hello")
        #expect(AccountModel.appendingSignature("   \n ", to: "Hello", isReply: true) == "Hello")

        // New draft with empty body starts with RFC 3676 signature delimiter
        let fresh = AccountModel.appendingSignature("— Alex", to: "", isReply: false)
        #expect(fresh == "\n\n-- \n— Alex")

        // New draft with body appends signature below
        let withBody = AccountModel.appendingSignature("— Alex", to: "Hello there", isReply: false)
        #expect(withBody == "Hello there\n\n-- \n— Alex")

        // Reply inserts signature above the quoted reply block
        let replyBody = "\n\nOn Mon, Jan 1, Alice wrote:\n> Original"
        let withReplySig = AccountModel.appendingSignature("— Alex", to: replyBody, isReply: true)
        #expect(withReplySig.hasPrefix("\n\n-- \n— Alex\n\nOn Mon, Jan 1, Alice wrote:"))

        // Does not double-append if signature is already present
        #expect(AccountModel.appendingSignature("— Alex", to: withBody, isReply: false) == withBody)
    }

    @Test func replaceCIDsResolvesInlineImagesSafely() {
        let html = #"""
            <p>Hello</p>
            <img src="cid:Logo@Example.COM" alt="logo">
            <img src='CID:sig-1'>
            <img src="cid:missing-1">
            """#
        let map = [
            "logo@example.com": "data:image/png;base64,AAAA",
            "sig-1": "data:image/jpeg;base64,BBBB",
        ]
        let out = AccountModel.replaceCIDs(in: html, with: map)
        #expect(out.contains(#"src="data:image/png;base64,AAAA""#))
        #expect(out.contains(#"src='data:image/jpeg;base64,BBBB'"#))
        #expect(out.contains(#"src="cid:missing-1""#))
    }

    // MARK: - Calendar Working Hours Gaps & QuickAdd Token Restore

    @Test func calendarGapsRespectWorkingHoursAndDisabledDays() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        // 2026-06-15 is a Monday (weekday = 2); 2026-06-14 is a Sunday (weekday = 1).
        let monday = cal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 0))!
        let sunday = cal.date(from: DateComponents(year: 2026, month: 6, day: 14, hour: 0))!

        var settings = CalendarSettings.standard
        settings.workingHours = [
            2: .init(start: 10.0, end: 14.0), // Monday 10:00–14:00 only; Sunday disabled
        ]

        let mondayGaps = AccountModel.gaps([], day: monday, now: monday, settings: settings, calendar: cal)
        #expect(mondayGaps.count == 1)
        #expect(mondayGaps[0].start == monday.addingTimeInterval(10 * 3600))
        #expect(mondayGaps[0].end == monday.addingTimeInterval(14 * 3600))

        let sundayGaps = AccountModel.gaps([], day: sunday, now: sunday, settings: settings, calendar: cal)
        #expect(sundayGaps.isEmpty)
    }

    @Test func quickAddStateRestoreKeepsTokenAsTitle() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = cal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 9))!
        let parser = QuickAdd(now: now, calendar: cal)

        var state = QuickAddState(text: "Dinner at Home tomorrow 7pm")
        state.read(parser)
        let initial = state.result
        #expect(initial?.place == "Home")

        if let placeToken = initial?.tokens.first(where: { $0.kind == .place }) {
            state.restore(placeToken, using: parser)
            #expect(state.result?.place == nil)
            #expect(state.result?.title.contains("Home") == true)
            #expect(state.result?.start != nil)
        } else {
            Issue.record("Expected place token in QuickAdd result")
        }
    }

    // MARK: - Alerts: Reply Subject Fallback & Badge Preference

    @Test func alertReplySubjectNeverProducesBareReOrAccountName() {
        #expect(AlertCenter.replySubject(from: nil, accountName: "Personal") == "")
        #expect(AlertCenter.replySubject(from: "   ", accountName: "Personal") == "")
        #expect(AlertCenter.replySubject(from: "Personal", accountName: "Personal") == "")
        #expect(AlertCenter.replySubject(from: "personal", accountName: "Personal") == "")
        #expect(AlertCenter.replySubject(from: "Personal ·   ", accountName: "Personal") == "")
        #expect(AlertCenter.replySubject(from: "Personal · Quarterly Update", accountName: "Personal") == "Re: Quarterly Update")
        #expect(AlertCenter.replySubject(from: "Personal · Re: Quarterly Update", accountName: "Personal") == "Re: Quarterly Update")
        #expect(AlertCenter.replySubject(from: "RE: Already replied", accountName: "Personal") == "RE: Already replied")
        #expect(AlertCenter.replySubject(from: "Lunch tomorrow?", accountName: "Personal") == "Re: Lunch tomorrow?")
    }

    @Test func sendDelaySettingsLabelsAndChoices() {
        #expect(SendDelaySettings.choices == [0, 5, 10, 20, 30])
        #expect(SendDelaySettings.label(0) == "Off")
        #expect(SendDelaySettings.label(10) == "10s")
        #expect(SendDelaySettings.label(30) == "30s")
    }

    // MARK: - Handoff & CoreSpotlight Round-Trips

    @Test func handoffAndSpotlightRoundTripTargets() {
        let threadActivity = NSUserActivity(activityType: CourierActivityType.viewThread)
        CourierHandoff.configureThread(threadActivity, accountId: "acct-1", threadId: "t-42", subject: "Design Review")
        #expect(CourierHandoff.parse(threadActivity) == .thread(accountId: "acct-1", threadId: "t-42"))

        let composeActivity = NSUserActivity(activityType: CourierActivityType.composeDraft)
        CourierHandoff.configureCompose(composeActivity, accountId: "acct-1", draftId: "d-9", subject: "Hello")
        #expect(CourierHandoff.parse(composeActivity) == .compose(accountId: "acct-1", draftId: "d-9"))

        let day = Date(timeIntervalSince1970: 1_780_000_000)
        let calActivity = NSUserActivity(activityType: CourierActivityType.viewCalendar)
        CourierHandoff.configureCalendar(calActivity, accountId: "acct-1", day: day)
        #expect(CourierHandoff.parse(calActivity) == .calendar(accountId: "acct-1", day: day))

        let threadSpotId = SpotlightIndexer.threadIdentifier(accountId: "acct-1", threadId: "t-42")
        #expect(SpotlightIndexer.parseIdentifier(threadSpotId) == .thread(accountId: "acct-1", threadId: "t-42"))

        let eventSpotId = SpotlightIndexer.eventIdentifier(accountId: "acct-1", day: day, eventId: "ev-7")
        #expect(SpotlightIndexer.parseIdentifier(eventSpotId) == .calendar(accountId: "acct-1", day: day))

        let spotActivity = NSUserActivity(activityType: CSSearchableItemActionType)
        spotActivity.userInfo = [CSSearchableItemActivityIdentifier: threadSpotId]
        #expect(CourierHandoff.parse(spotActivity) == .thread(accountId: "acct-1", threadId: "t-42"))
    }

    #if os(macOS)
    @Test func macRichTextViewBlockquoteAutoformat() {
        let bench = Bench()
        bench.type(">")
        bench.type(" ")
        #expect(bench.text.isEmpty)
        #expect(bench.endBlock.quote)
    }

    @Test func macRecoversEncryptedEventAlertWithoutSecondSound() async throws {
        let server = FakeJMAPServer()
        server.with { $0.apnsCapability = true }
        let accountId = UUID().uuidString.lowercased()
        let dir = URL.temporaryDirectory.appending(path: "courier-event-recover-\(accountId)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let record = AccountRecord(id: accountId, sessionURL: server.sessionURL, username: "a", name: "Work")
        let account = try AccountContext(id: accountId, directory: dir,
                                         client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await account.requestSync()
        await account.waitForSync()
        let token = PushToken(deviceToken: Data(repeating: 2, count: 32), bundleId: "org.example.mail", environment: "sandbox", name: "Mac")
        let device = try #require(try await account.registerPush(token, level: .all))
        let app = AppState(preset: (record, account))
        let center = AlertCenter()
        center.app = app
        center.directoryURL = dir.appending(path: "push-accounts.json")
        center.levels[accountId] = .all
        await center.writeDirectory()

        let start = Date(timeIntervalSince1970: 1_780_000_000)
        let content = UNMutableNotificationContent()
        content.title = "Standup"
        content.subtitle = "in 5 min"
        content.body = "with Priya"
        content.sound = .default
        content.userInfo = [
            "kind": "event",
            "accountId": "acct",
            "deviceId": device.id,
            "localAccountId": accountId,
            "eventHref": "/cal/ev1.ics",
            "uid": "ev1",
            "start": EventAlertPayload.format(start),
            "end": EventAlertPayload.format(start.addingTimeInterval(1800)),
            "title": "Standup",
            "join": "https://meet.google.com/abc-defg-hij",
        ]

        let fresh = try #require(center.recoveredRequest(content, replacing: nil))
        #expect(fresh.content.categoryIdentifier == AlertCategory.event)
        #expect(fresh.content.threadIdentifier == "\(accountId)/calendar")
        #expect(fresh.content.sound != nil)

        let replacement = try #require(center.recoveredRequest(content, replacing: "fallback-ev"))
        #expect(replacement.identifier == "fallback-ev")
        #expect(replacement.content.sound == nil)

        // Turning event alerts off suppresses recovery.
        center.eventAlertChoices[accountId] = false
        #expect(center.recoveredRequest(content, replacing: nil) == nil)
        await account.stop()
    }
    #endif
}
