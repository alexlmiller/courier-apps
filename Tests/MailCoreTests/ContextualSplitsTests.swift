import Foundation
import Testing
@testable import MailCore

@Suite struct ContextualSplitsTests {
    let server = FakeJMAPServer()

    @Test func openCategorySlugsAndContextualSplitSavability() {
        #expect(Lane.ruleProblem("category:admin") == nil)
        #expect(Lane.ruleProblem("category:travel") == nil)
        #expect(Lane.ruleProblem("category:split-a1b2c3d4") == nil)
        #expect(Lane.ruleProblem("category:Bad!Slug") != nil)

        let travel = Lane(
            id: "travel",
            name: "Travel",
            rule: "category:travel",
            onlyHere: true,
            description: "Flight bookings, hotels, itineraries, and car rentals.",
            exclude: "Promotional travel ads.",
            defaultImportance: "normal",
            allowActionRequired: true,
            protectFromRouting: true,
            rollups: [
                RollupRule(id: "travel-flights", name: "Flights", rule: "", description: "Flight confirmations and boarding passes"),
            ]
        )
        #expect(travel.triageMove == TriageMove(category: "travel"))

        // Contextual split and contextual rollup (empty rule, non-empty description) both save cleanly.
        let saved = Lane.savable([travel], over: [])
        #expect(saved.count == 1)
        #expect(saved[0].rollups.count == 1)
        #expect(saved[0].rollups[0].id == "travel-flights")

        // Invalid `overrides.always` prevents saving.
        var badOverride = travel
        badOverride.overrides = SplitOverrides(always: "bogus:123")
        #expect(Lane.savable([badOverride], over: []).isEmpty)
    }

    @Test func migratesLegacyCourierLanesPreservingCustomRollupsAndNeverResurrectsDeletedAdmin() async throws {
        server.with { s in
            s.settingsCapability = true
            let legacyLanes: [Lane] = [
                Lane(id: "important", name: "Important", rule: "is:important", kind: .attention, mac: .tab, iPhone: .list),
                Lane(id: "dev", name: "Dev", rule: SampleMail.configuredLanes.first { $0.id == "dev" }!.rule, onlyHere: true, rollups: SampleMail.defaultDevRollups),
                Lane(
                    id: "receipts",
                    name: "Commerce",
                    rule: SampleMail.configuredLanes.first { $0.id == "receipts" }!.rule,
                    onlyHere: true,
                    rollups: [
                        RollupRule(id: "commerce-ship", name: "Shipping updates", rule: "subject:\"shipped\""),
                        RollupRule(id: "commerce-bank", name: "Bank", rule: "from:@bank.example.test"),
                    ]
                ),
                Lane(id: "marketing", name: "Marketing", rule: SampleMail.configuredLanes.first { $0.id == "marketing" }!.rule, onlyHere: true),
                Lane(id: "pitches", name: "Pitches", rule: SampleMail.configuredLanes.first { $0.id == "pitches" }!.rule, onlyHere: true),
            ]
            let data = try! JSONEncoder.jmap.encode(legacyLanes)
            let val = try! JSONDecoder.jmap.decode(JSONValue.self, from: data)
            s.settings["set-legacy"] = (LaneSync.legacySettingKey, val)
        }

        let dirA = URL.temporaryDirectory.appending(path: "courier-ctx-mig-a-\(UUID().uuidString)")
        let ctxA = try AccountContext(id: "a", directory: dirA,
                                      client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctxA.syncLanesFromServer()

        let migrated = try ctxA.mail.read { try $0.lanes() }
        #expect(migrated.map(\.id) == ["important", "dev", "receipts", "marketing", "pitches"])
        // Custom Commerce rollups were preserved untouched!
        let commerce = try #require(migrated.first { $0.id == "receipts" })
        #expect(commerce.rollups.map(\.id) == ["commerce-ship", "commerce-bank"])
        #expect(commerce.description == nil)

        // Reading a legacy list must not migrate it implicitly.
        let hasServerSplits = server.with { $0.settings.values.contains { $0.key == LaneSync.settingKey } }
        #expect(!hasServerSplits)

        // Save an explicit edit and check another device sees the same list without resurrecting Admin.
        let withoutAdmin = migrated.filter { $0.id != "dev" }
        try await ctxA.setLanes(withoutAdmin, sync: false)
        await ctxA.pushLanesToServer(withoutAdmin)

        let dirB = URL.temporaryDirectory.appending(path: "courier-ctx-mig-b-\(UUID().uuidString)")
        let ctxB = try AccountContext(id: "b", directory: dirB,
                                      client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctxB.syncLanesFromServer()
        let pulledB = try ctxB.mail.read { try $0.lanes() }
        #expect(pulledB == withoutAdmin)
        #expect(pulledB.first { $0.id == "receipts" }?.rollups.map(\.id) == ["commerce-ship", "commerce-bank"])
    }

    @Test func contextualRollupIdGroupsThreadsAlongsideRuleRollups() throws {
        let dir = URL.temporaryDirectory.appending(path: "courier-ctx-rollup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try MailStore(path: dir.appending(path: "mail.sqlite").path())
        let lanes: [Lane] = [
            Lane(id: "important", name: "Important", rule: "is:important", kind: .attention, mac: .tab, iPhone: .list),
            Lane(
                id: "receipts",
                name: "Commerce",
                rule: "category:transactional",
                onlyHere: true,
                rollups: [
                    RollupRule(id: "commerce-ship", name: "Shipping updates", rule: "", description: "Carrier shipment and delivery tracking"),
                    RollupRule(id: "commerce-bank", name: "Bank", rule: "from:@bank.example.test"),
                ]
            ),
        ]
        try store.write { db in
            try db.upsertMailbox(MailboxDTO(id: "mb-inbox", name: "Inbox", role: "inbox"))
            let text = String(decoding: try JSONEncoder.jmap.encode(lanes), as: UTF8.self)
            try db.setMeta(MetaKey.lanes, text)
            let shipEmail = EmailDTO(
                id: "e-ship", threadId: "t-ship", mailboxIds: ["mb-inbox": true],
                keywords: [:], receivedAt: Date(),
                from: [EmailAddress(name: "Parcel Co", email: "tracking@parcel.test")],
                subject: "Out for delivery",
                triage: TriageDTO(importance: "normal", reason: "ai: tracking", category: "transactional", rollupId: "commerce-ship")
            )
            let mercEmail = EmailDTO(
                id: "e-merc", threadId: "t-merc", mailboxIds: ["mb-inbox": true],
                keywords: [:], receivedAt: Date(),
                from: [EmailAddress(name: "Bank", email: "alerts@bank.example.test")],
                subject: "ACH transfer initiated",
                triage: TriageDTO(importance: "normal", reason: "ai: bank transfer", category: "transactional")
            )
            _ = try db.upsertEmail(shipEmail)
            _ = try db.upsertEmail(mercEmail)
            try db.rebuildThreads(["t-ship", "t-merc"])
        }

        let groups = try store.read { try $0.rollupGroups(inLane: "receipts") }
        #expect(groups.map(\.id) == ["commerce-ship", "commerce-bank"])
        #expect(groups[0].threadIds == ["t-ship"])
        #expect(groups[1].threadIds == ["t-merc"])
    }

    @Test func rollupOrderWinsAcrossInboxMessagesAndRespectsParentCategory() throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try MailStore(path: dir.appending(path: "mail.sqlite").path())
        let lane = Lane(id: "travel", name: "Travel", rule: "category:travel or subject:booking", rollups: [
            RollupRule(id: "flights", name: "Flights", rule: "subject:flight"),
            RollupRule(id: "hotels", name: "Hotels", description: "Hotel rooms")
        ])
        try store.write { db in
            try db.upsertMailbox(MailboxDTO(id: "in", name: "Inbox", role: "inbox"))
            try db.setMeta(MetaKey.lanes, String(decoding: JSONEncoder.jmap.encode([lane]), as: UTF8.self))
            for (id, thread, subject, category, time) in [
                ("a", "t1", "Flight", "travel", 1), ("b", "t1", "Hotel", "travel", 2),
                ("c", "t2", "Booking", "other", 3)
            ] {
                _ = try db.upsertEmail(EmailDTO(id: id, threadId: thread, mailboxIds: ["in": true], keywords: [:],
                    receivedAt: Date(timeIntervalSince1970: Double(time)), from: [EmailAddress(email: "guide@example.test")],
                    subject: subject, triage: TriageDTO(importance: "normal", reason: "booking", category: category, rollupId: "hotels")))
            }
            try db.rebuildThreads(["t1", "t2"])
            let groups = try db.rollupGroups(inLane: "travel")
            #expect(groups.map(\.id) == ["flights"])
            #expect(groups.first?.threadIds == ["t1"])
            #expect(try db.rollupTargets(groups, threads: ["t1"], lane: "travel") == ["a"])
        }
    }

    @Test func hostedProcessingRequiresExplicitConsentAndRejectsStaleChanges() async throws {
        server.with {
            $0.triage = true
            $0.settingsCapability = true
            $0.contextualImport = true
            $0.classifications = ["starterVersion": 1, "splits": [], "presets": []]
        }
        let ctx = try AccountContext(id: "consent", directory: URL.temporaryDirectory.appending(path: UUID().uuidString),
                                     client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await ctx.syncLanesFromServer()
        let initial = try await ctx.hostedProcessingConsent()
        #expect(!initial.allowed && initial.available)
        #expect(server.with { !$0.requests.flatMap { $0 }.contains("Setting/set") })
        try await ctx.setHostedProcessing(true, replacing: initial)
        let active = try await ctx.hostedProcessingConsent()
        #expect(active.allowed)
        try await ctx.setHostedProcessing(false, replacing: active)
        await #expect(throws: JMAPError.self) { try await ctx.setHostedProcessing(true, replacing: initial) }
        #expect(try await ctx.hostedProcessingConsent().allowed == false)
        #expect(server.with { $0.settings.values.map(\.key) == [HostedProcessingConsent.key] })
    }

    @Test func previewSplitsAndRetriageCallServerTriageMethods() async throws {
        server.with { s in
            s.triage = true
            s.emails["e1"] = FakeJMAPServer.Email(
                id: "e1", threadId: "t1", mailboxIds: ["mb-inbox"], keywords: [],
                receivedAt: Date(), subject: "Equity consent",
                from: "notices@equity.example.test", messageId: "<m1@equity.example.test>", body: "Please sign."
            )
        }
        let dir = URL.temporaryDirectory.appending(path: "courier-ctx-rpc-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "rpc", directory: dir,
                                     client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))

        let preview = try await ctx.previewSplits(SampleMail.configuredLanes, limit: 10)
        #expect(preview.items.count == 1)
        #expect(server.with { $0.previewDevice } == SplitPreviewResult.device)
        #expect(preview.items[0].proposedCategory == "admin")
        #expect(preview.items[0].changed == true)
        #expect(preview.items[0].matches == ["admin", "travel"])
        #expect(preview.items[0].placements == ["Admin · Documents"])
        #expect(preview.counts == ["admin": 1])
        #expect(preview.overlap == 1)

        let retriage = try await ctx.retriageInbox()
        #expect(retriage.queued == true)
        try ctx.mail.write { try $0.setMeta(MetaKey.lanesPending, "1") }
        server.with { $0.settingsCapability = false }
        await #expect(throws: TriageLearningError.unsyncedSplits) {
            _ = try await ctx.retriageInbox()
        }
    }
}
