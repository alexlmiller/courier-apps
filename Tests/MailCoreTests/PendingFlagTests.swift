import Foundation
import Testing
@testable import MailCore

/// A pending settings flag clears once the server holds what is stored, however the stored text orders its keys.
@Suite struct PendingFlagTests {
    let server = FakeJMAPServer()

    private func context(_ name: String) throws -> AccountContext {
        server.with { $0.settingsCapability = true }
        return try AccountContext(id: name, directory: URL.temporaryDirectory.appending(path: "courier-pending-\(name)-\(UUID().uuidString)"),
                                  client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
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
