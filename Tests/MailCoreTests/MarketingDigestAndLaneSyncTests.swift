import Foundation
import GRDB
import Testing
@testable import MailCore

@Suite struct MarketingDigestAndLaneSyncTests {
    let server = FakeJMAPServer()

    @Test func freshMailboxUsesImportantAndOtherOnly() throws {
        let rules = CompiledLanes(Lane.defaults)
        #expect(Lane.defaults.map(\.id) == ["important"])
        var mail = LaneTests.facts()
        for category in ["dev", "transactional", "marketing", "pitch"] {
            mail.category = category
            #expect(rules.place([mail], LaneTests.context) == ["other"])
        }
        mail.keywords = ["$important"]
        #expect(rules.place([mail], LaneTests.context) == ["important"])
    }

    @Test func starterConfigurationRoundTripsWithoutWritesAndOffStaysOff() async throws {
        let template = Lane(id: "receipts", name: "Commerce", rule: "category:transactional",
                            rollups: [RollupRule(id: "shipping-updates", name: "Shipping Updates", rule: "subject:shipped")])
        var disabled = template
        disabled.enabled = false
        let starter = Lane.defaults + [disabled]
        let value = try JSONDecoder.jmap.decode(JSONValue.self, from: JSONEncoder.jmap.encode(starter))
        let presets = try JSONDecoder.jmap.decode(JSONValue.self, from: JSONEncoder.jmap.encode([template]))
        server.with {
            $0.triage = true
            $0.settingsCapability = true
            $0.classifications = ["starterVersion": 1, "splits": value, "presets": presets]
        }
        let ctx = try AccountContext(id: "starter", directory: URL.temporaryDirectory.appending(path: UUID().uuidString),
                                     client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.syncLanesFromServer()
        #expect(try await ctx.storedLanes() == starter)
        #expect(try await ctx.splitTemplates().presets == [template])
        #expect(try ctx.mail.read { try $0.laneSummaries() }.map(\.id) == ["important", "other"])
        #expect(server.with { !$0.requests.flatMap { $0 }.contains("Setting/set") })
        var edited = starter
        edited[0].name = "Priority"
        try await ctx.setLanes(edited, sync: false)
        #expect(await ctx.pushLanesToServer(edited))
        let saved = try #require(server.with { $0.settings.values.first?.value })
        #expect(try LaneSync.decode(saved) == edited)
        #expect(saved.array?.last?["enabled"]?.bool == false)
        edited[1].enabled = true
        edited[1].rollups = []
        try await ctx.setLanes(edited, sync: false)
        #expect(await ctx.pushLanesToServer(edited))
        for enabled in [false, true] {
            edited[1].enabled = enabled
            try await ctx.setLanes(edited, sync: false)
            #expect(await ctx.pushLanesToServer(edited))
            await ctx.syncLanesFromServer()
            #expect(try await ctx.storedLanes() == edited)
        }
    }

    @Test func aSavedEmptyListBeatsLegacyAndStarterConfiguration() async throws {
        let value = try JSONDecoder.jmap.decode(JSONValue.self, from: JSONEncoder.jmap.encode(Lane.defaults))
        server.with {
            $0.triage = true
            $0.settingsCapability = true
            $0.classifications = ["starterVersion": 1, "splits": value]
            $0.settings["new"] = (LaneSync.settingKey, [])
            $0.settings["old"] = (LaneSync.legacySettingKey, value)
        }
        let ctx = try AccountContext(id: "empty", directory: URL.temporaryDirectory.appending(path: UUID().uuidString),
                                     client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.syncLanesFromServer()
        #expect(try await ctx.storedLanes().isEmpty)
        #expect(try ctx.mail.read { try $0.laneSummaries() }.map(\.id) == ["other"])
        #expect(server.with { !$0.requests.flatMap { $0 }.contains("Setting/set") })
    }

    @Test func legacyFlagsAndDisplayOverrides() throws {
        let value: JSONValue = [["id": "dev", "name": "Dev", "rule": "category:dev", "kind": "category",
                                "onlyHere": true, "mac": "tab", "iPhone": "stack",
                                "overrides": ["always": "subject:build", "never": "subject:personal"]]]
        var lanes = try LaneSync.decode(value)
        #expect(lanes[0].enabled && lanes[0].rollups.isEmpty)
        var message = LaneTests.facts()
        message.subject = "Build"
        #expect(CompiledLanes(lanes).place([message], LaneTests.context) == ["dev"])
        message.subject = "Personal build"
        message.category = "dev"
        #expect(CompiledLanes(lanes).place([message], LaneTests.context) == ["other"])
        message.subject = "Build"
        lanes[0].enabled = false
        #expect(CompiledLanes(lanes).place([message], LaneTests.context) == ["other"])
        #expect(lanes[0].triageMove == nil)
    }

    @Test func concurrentChangesToTheSameSplitStayPending() {
        let original = Lane(id: "travel", name: "Travel", rule: "from:@airline.test")
        var a = original, b = original
        a.name = "Flight schedule"
        b.name = "Bookings"
        #expect(LaneSync.merge([original], [a], [b]) == nil)
        #expect(LaneSync.merge([original], [], [b]) == nil)
        #expect(LaneSync.merge([original], [a], [original]) == [a])
    }

    @Test func migrationSeedsCustomSplitsBeforeFirstOfflineEdit() throws {
        let db = try DatabaseQueue()
        try MailStore.migrator.migrate(db, upTo: "triage.contextual")
        let custom = [Lane(id: "travel", name: "Trips", rule: "from:@airline.test")]
        let raw = String(decoding: try JSONEncoder.jmap.encode(custom), as: UTF8.self)
        try db.write { try $0.setMeta(MetaKey.lanes, raw) }
        try MailStore.migrator.migrate(db)
        #expect(try db.read { try $0.meta(LaneSync.ancestor) } == raw)
    }

    @Test(arguments: [true, false]) func splitConflictCanBeResolved(_ keepLocal: Bool) async throws {
        server.with { $0.settingsCapability = true }
        func context() throws -> AccountContext {
            try AccountContext(id: "test", directory: URL.temporaryDirectory.appending(path: UUID().uuidString),
                               client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        }
        let a = try context(), b = try context()
        let base = Lane.defaults + [Lane(id: "travel", name: "Travel", rule: "from:@airline.test")]
        try await a.setLanes(base, sync: false)
        #expect(await a.pushLanesToServer(base))
        await b.syncLanesFromServer()
        var mine = base, theirs = base
        mine[base.count - 1].name = "Flights"
        theirs[base.count - 1].name = "Trips"
        try await b.setLanes(theirs, sync: false)
        #expect(await b.pushLanesToServer(theirs))
        try await a.setLanes(mine, sync: false)
        #expect(await a.pushLanesToServer(mine) == false)
        #expect(try await a.hasSplitConflict())
        try await a.resolveSplitConflict(keepLocal: keepLocal)
        await b.syncLanesFromServer()
        for ctx in [a,b] {
            #expect(try await ctx.hasSplitConflict() == false)
            #expect(try ctx.mail.read { try $0.meta(MetaKey.lanesPending) } == nil)
            #expect(try ctx.mail.read { try $0.lanes().last?.name } == (keepLocal ? "Flights" : "Trips"))
        }
    }

    @Test func lanesSyncRoundTripsThroughServerSetting() async throws {
        server.with { $0.settingsCapability = true }
        let dirA = URL.temporaryDirectory.appending(path: "courier-lanesync-a-\(UUID().uuidString)")
        let dirB = URL.temporaryDirectory.appending(path: "courier-lanesync-b-\(UUID().uuidString)")
        let ctxA = try AccountContext(id: "a", directory: dirA,
                                      client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        let ctxB = try AccountContext(id: "b", directory: dirB,
                                      client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))

        let custom = Lane.defaults + [Lane(id: "travel", name: "Travel", rule: "from:@airline.test", onlyHere: true)]
        try await ctxA.setLanes(custom, sync: false)
        await ctxA.pushLanesToServer(custom)

        await ctxB.syncLanesFromServer()
        let pulled = try ctxB.mail.read { try $0.lanes() }
        #expect(pulled.map(\.id) == custom.map(\.id))
        #expect(pulled.last?.rule == "from:@airline.test")
    }

    @Test func aSplitsChangeTheServerMissedIsSentAgainAndNotOverwritten() async throws {
        let dirA = URL.temporaryDirectory.appending(path: "courier-lanesync-p-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "p", directory: dirA,
                                     client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        // The server can't take it yet: the change stays here, marked.
        server.with { $0.settingsCapability = true }
        _ = try await ctx.client.sessionIfNeeded()
        server.with { $0.offline = true }
        let mine = Lane.defaults + [Lane(id: "travel", name: "Travel", rule: "from:@airline.test")]
        try await ctx.setLanes(mine)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try ctx.mail.read { try $0.meta(MetaKey.lanesPending) } != nil)

        // Another device's copy is on the server; the next sync sends this one instead of taking that one.
        server.with { $0.offline = false }
        let dirB = URL.temporaryDirectory.appending(path: "courier-lanesync-q-\(UUID().uuidString)")
        let other = try AccountContext(id: "q", directory: dirB,
                                       client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        let second = Lane.defaults + [Lane(id: "shipping", name: "Shipping", rule: "from:@boxes.test")]
        #expect(await other.pushLanesToServer(second))
        await ctx.syncLanesFromServer()
        #expect(try ctx.mail.read { try $0.lanes() }.last?.id == "travel")
        #expect(try ctx.mail.read { try $0.meta(MetaKey.lanesPending) } == nil)
        await other.syncLanesFromServer()
        #expect(try other.mail.read { try $0.lanes() }.contains { $0.id == "shipping" })
        #expect(try other.mail.read { try $0.lanes() }.last?.id == "travel")
    }

    @Test func syncLanesDoesNotRewriteCurrentDefaults() async throws {
        server.with { $0.settingsCapability = true }
        let dir = URL.temporaryDirectory.appending(path: "courier-lanesync-noop-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "noop", directory: dir,
                                     client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.pushLanesToServer(Lane.defaults)
        let beforeSets = server.with { $0.requests.flatMap { $0 }.count(where: { $0 == "Setting/set" }) }

        await ctx.syncLanesFromServer()
        let afterSets = server.with { $0.requests.flatMap { $0 }.count(where: { $0 == "Setting/set" }) }
        #expect(afterSets == beforeSets)
    }

    @Test func pushConnectionIgnoresSettingOnlyStateChangesForMailSync() {
        let settingOnly: JSONValue = [
            "@type": "StateChange",
            "changed": ["acct1": ["Setting": "42"]],
        ]
        let mailAndSetting: JSONValue = [
            "@type": "StateChange",
            "changed": ["acct1": ["Setting": "42", "Email": "99"]],
        ]
        let calendarOnly: JSONValue = [
            "@type": "StateChange",
            "changed": ["acct1": ["CalendarEvent": "7"]],
        ]
        #expect(PushConnection.mentions(settingOnly, "Setting"))
        #expect(!PushConnection.mentionsSyncable(settingOnly))
        #expect(PushConnection.mentionsSyncable(mailAndSetting))
        #expect(PushConnection.mentionsSyncable(calendarOnly))
    }

    @Test func marketingDigestDecodesHighlightsAndItems() throws {
        let json: JSONValue = .object([
            "id": .string("md1"),
            "date": .string("2026-12-07"),
            "windowStart": .string("2026-12-06T15:00:00Z"),
            "windowEnd": .string("2026-12-07T15:00:00Z"),
            "createdAt": .string("2026-12-07T15:00:05Z"),
            "totalCount": .number(3),
            "eligibleCount": .number(2),
            "vetoedCount": .number(1),
            "aiUsed": .bool(true),
            "dismissed": .bool(false),
            "highlights": .array([
                .object([
                    "emailId": .string("e1"),
                    "threadId": .string("t1"),
                    "sender": .string("Synth Co"),
                    "subject": .string("Synth v2 launch"),
                    "summary": .string("New analog synth launched today."),
                    "reason": .string("Hardware launch"),
                ]),
            ]),
            "items": .array([
                .object([
                    "emailId": .string("e1"),
                    "threadId": .string("t1"),
                    "sender": .string("Synth Co"),
                    "subject": .string("Synth v2 launch"),
                    "summary": .string("New analog synth launched today."),
                ]),
            ]),
        ])
        let digest = try #require(MarketingDigest.decode(json))
        #expect(digest.id == "md1")
        #expect(digest.aiUsed == true)
        #expect(digest.highlights.count == 1)
        #expect(digest.highlights[0].threadId == "t1")
        #expect(digest.items.count == 1)
    }
}
