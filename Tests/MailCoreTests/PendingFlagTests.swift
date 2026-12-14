import Foundation
import Testing
@testable import MailCore

/// A pending settings flag clears once the server holds what is stored, however the stored text orders its keys.
@Suite struct PendingFlagTests {
    let server = FakeJMAPServer()

    private func context(_ name: String, transport: HTTPTransport? = nil) throws -> AccountContext {
        server.with { $0.settingsCapability = true }
        return try AccountContext(id: name, directory: URL.temporaryDirectory.appending(path: "courier-pending-\(name)-\(UUID().uuidString)"),
                                  client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: transport ?? server))
    }

    /// The same settings in a key order a fresh encode would not write.
    private func reordered(_ s: CalendarSettings) throws -> String {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as! [String: Any]
        var hours = (object["workingHours"] as! [String: Any]).sorted { $0.key > $1.key }
        hours = hours.isEmpty ? [] : hours
        let inner = hours.map { k, v in
            "\"\(k)\":" + String(decoding: try! JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]), as: UTF8.self)
        }.joined(separator: ",")
        var rest = object
        rest["workingHours"] = nil
        let others = try rest.sorted { $0.key > $1.key }.map { k, v in
            "\"\(k)\":" + String(decoding: try JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed]), as: UTF8.self)
        }
        return "{" + (others + ["\"workingHours\":{\(inner)}"]).joined(separator: ",") + "}"
    }

    @Test func calendarSettingsPendingClearsWhatEverTheKeyOrder() async throws {
        let ctx = try context("cal")
        let s = CalendarSettings(workingHours: [2: .init(start: 9, end: 17), 3: .init(start: 8, end: 16), 4: .init(start: 10, end: 18),
                                                5: .init(start: 9, end: 17), 6: .init(start: 9, end: 13)])
        let text = try reordered(s)
        #expect(text != String(decoding: try JSONEncoder().encode(s), as: UTF8.self))
        try ctx.mail.write { db in
            try db.setMeta(MetaKey.calendarSettings, text)
            try db.setMeta(MetaKey.calendarSettingsPending, "1")
        }
        await ctx.pushCalendarSettings(ctx.calendarSettings())
        #expect(try ctx.mail.read { try $0.meta(MetaKey.calendarSettingsPending) } == nil)
    }

    @Test func lanesPendingClearsWhatEverTheTextLooksLike() async throws {
        let ctx = try context("lanes")
        let lanes = Lane.defaults
        let compact = String(decoding: try JSONEncoder.jmap.encode(lanes), as: UTF8.self)
        let pretty = try JSONSerialization.jsonObject(with: Data(compact.utf8))
        let text = String(decoding: try JSONSerialization.data(withJSONObject: pretty, options: [.prettyPrinted]), as: UTF8.self)
        try ctx.mail.write { db in
            try db.setMeta(MetaKey.lanes, text)
            try db.setMeta(MetaKey.lanesPending, "1")
        }
        await ctx.pushLanesToServer(try ctx.mail.read { try $0.lanes() })
        #expect(try ctx.mail.read { try $0.meta(MetaKey.lanesPending) } == nil)
    }

    @Test func quickActionsPendingClearsWhateverTheTextLooksLike() async throws {
        let ctx = try context("quick-actions")
        let actions = [
            QuickAction(id: "qa-1", name: "Expenses", kind: .forward,
                        to: [EmailAddress(name: nil, email: "expenses@example.test")],
                        identityId: "id-1", text: "Receipt", review: false, thenDone: true),
        ]
        let compact = String(decoding: try JSONEncoder.jmap.encode(actions), as: UTF8.self)
        let pretty = try JSONSerialization.jsonObject(with: Data(compact.utf8))
        let text = String(decoding: try JSONSerialization.data(withJSONObject: pretty, options: [.prettyPrinted]), as: UTF8.self)
        try ctx.mail.write { db in
            try db.setMeta(MetaKey.quickActions, text)
            try db.setMeta(MetaKey.quickActionsPending, "1")
        }
        await ctx.pushQuickActionsToServer(try ctx.mail.read { try $0.quickActions() })
        #expect(try ctx.mail.read { try $0.meta(MetaKey.quickActionsPending) } == nil)
    }
}

/// Let a newer local save complete after the server reads an old value but before that response arrives.
private actor HeldSettingsRead: HTTPTransport {
    let gate = Gate()
    let server: FakeJMAPServer
    private var first = true
    init(_ server: FakeJMAPServer) { self.server = server }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let response = try await server.send(request)
        if first, String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("Setting/get") {
            first = false
            await gate.wait()
        }
        return response
    }
}

extension PendingFlagTests {
    @Test(arguments: [true, false]) func calendarSettingSurvivesStalePull(_ pending: Bool) async throws {
        let delayed = HeldSettingsRead(server)
        let ctx = try context("cal-race", transport: delayed)
        server.with { $0.settings["s"] = (CalendarSettings.settingKey, ["defaultLength": 90]) }
        let pull = Task { await ctx.syncCalendarSettingsFromServer() }
        await delayed.gate.arrived()
        defer { delayed.gate.open() }
        let local = CalendarSettings(defaultLength: 15)
        if pending { server.with { $0.failBefore = ["Setting/set"] } }
        try await ctx.setCalendarSettings(local, sync: pending)
        if !pending { await ctx.pushCalendarSettings(local) }
        delayed.gate.open()
        await pull.value
        #expect(ctx.calendarSettings() == local)
        #expect(try ctx.mail.read { try $0.meta(MetaKey.calendarSettingsPending) != nil } == pending)
    }

    @Test(arguments: [true, false]) func quickActionSurvivesStalePull(_ pending: Bool) async throws {
        let delayed = HeldSettingsRead(server)
        let ctx = try context("actions-race", transport: delayed)
        server.with { $0.settings["s"] = (QuickActionsSync.settingKey, []) }
        let pull = Task { await ctx.syncQuickActionsFromServer() }
        await delayed.gate.arrived()
        defer { delayed.gate.open() }
        let local = [QuickAction(name: "Acknowledge", kind: .reply, text: "Thanks")]
        if pending { server.with { $0.failBefore = ["Setting/set"] } }
        try await ctx.setQuickActions(local, sync: pending)
        if !pending { #expect(await ctx.pushQuickActionsToServer(local)) }
        delayed.gate.open()
        await pull.value
        #expect(try ctx.mail.read { try $0.quickActions() } == local)
        #expect(try ctx.mail.read { try $0.meta(MetaKey.quickActionsPending) != nil } == pending)
    }
}
