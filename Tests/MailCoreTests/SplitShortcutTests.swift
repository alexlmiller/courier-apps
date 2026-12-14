#if os(macOS)
import Foundation
import Testing
@testable import CourierMac
@testable import MailCore
@testable import MailUI

@MainActor @Suite struct SplitShortcutTests {
    @Test func moveKeyIsMailOnlyAndSeparateFromMailboxMove() throws {
        for place in [KeyPlace.list, .thread] {
            let shortcut = try #require(KeyMap.binding(for: "m", in: place))
            #expect(shortcut.title == "Move to Split")
            #expect(!shortcut.repeats)
            #expect(KeyMap.binding(for: "v", in: place)?.title == "Move")
            #expect(HelpSheet.sections(place, query: "reassign").flatMap(\.1).contains { $0.keys == "M" })
        }
        #expect(KeyMap.binding(for: "m", in: .calendar) == nil)
    }

    @Test func onlySplitDestinationsAndNoRetargeting() async throws {
        let server = FakeJMAPServer()
        server.with { $0.triage = true }
        for id in ["a", "b"] {
            let email = server.deliver(subject: id, from: "\(id)@example.test", at: Date(), thread: id)
            server.with { $0.emails[email]!.triage = ["importance": "normal", "category": "other"] }
        }
        let dir = URL.temporaryDirectory.appending(path: "courier-split-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "test", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        try await ctx.setLanes(SampleMail.configuredLanes, sync: false)
        await ctx.requestSync()
        await ctx.waitForSync()
        let record = AccountRecord(id: "test", sessionURL: server.sessionURL, username: "test", name: "test")
        let app = AppState(preset: (record, ctx))
        let model = try #require(app.current)
        let window = MacWindow(app: app, model: model)
        model.selectedMailbox = .lane("other")
        model.selection = "a"
        let key = try #require(KeyMap.binding(for: "m", in: .list))
        model.learnsTriage = false
        key.run(window, "m")
        #expect(window.splitPicker == nil)
        model.learnsTriage = true
        window.picked = ["a", "b"]
        key.run(window, "m")
        let bulk = try #require(window.splitPicker)
        #expect(bulk.moves.allSatisfy { $0.id.hasPrefix("teach.bulk.") })
        let stale = try #require(Commands.filter(bulk.moves, "dev").first)
        window.splitPicker = nil
        window.picked = ["a"]
        stale.run()
        #expect(window.picked == ["a"])
        window.clearPicks()
        window.reading = true
        key.run(window, "m")
        let single = try #require(window.splitPicker)
        #expect(single.moves.allSatisfy { $0.id.hasPrefix("teach.one.") })
        #expect(Commands.filter(single.moves, "mailbox").isEmpty)
        let dev = try #require(Commands.filter(single.moves, "dev").first)
        #expect(dev.title == "Dev")
        #expect(server.with { $0.triageCorrections.isEmpty })
        window.splitPicker = nil
        dev.run()
        for _ in 0..<200 where server.with({ $0.triageCorrections.isEmpty }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(server.with { $0.triageCorrections.map { $0["category"]?.string } } == ["dev"])
    }
}
#endif
