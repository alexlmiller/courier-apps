import Foundation
import GRDB
import SwiftUI
import Testing
#if os(macOS)
import AppKit
#endif
@testable import MailCore
@testable import MailUI

/// Star, trash, spam and not done through the outbox, the Starred view, and the command table's key and
/// filter rules.
@Suite struct TriageKeysTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-keys-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    /// Review round 5: Caps Lock turned `e` (Done) into `⇧E` (Clear all), and ⌘ or ⌃ presses ran map keys.
    @Test func capsLockAndModifiersNeverReachClearAll() {
        #expect(Commands.mapKey("E", modifiers: [.capsLock]) == "e")
        #expect(Commands.mapKey("E", modifiers: [.shift]) == "E")
        #expect(Commands.mapKey("E", modifiers: [.shift, .capsLock]) == "E")
        #expect(Commands.mapKey("e", modifiers: [.command]) == nil)
        #expect(Commands.mapKey("e", modifiers: [.control]) == nil)
        #expect(Commands.mapKey("e", modifiers: [.option]) == nil)
        #expect(Commands.mapKey("?", modifiers: [.shift]) == "?")
        #expect(Commands.mapKey("\u{19}", modifiers: [.shift]) == "\u{19}")
    }

    #if os(macOS)
    /// Review round 6: the thread table read AppKit's characters as they came, so Caps Lock + `e` still reached
    /// Clear all there.
    @Test func theThreadTablesKeysFollowTheSameRule() throws {
        func key(_ c: String, _ flags: NSEvent.ModifierFlags) throws -> Character? {
            let e = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                                  context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: 14))
            return Commands.mapKey(e)
        }
        #expect(try key("E", [.capsLock]) == "e")
        #expect(try key("E", [.shift]) == "E")
        #expect(try key("e", [.command]) == nil)
    }
    #endif

    func context() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir,
                           client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    func list(_ ctx: AccountContext, _ s: MailboxSelector) throws -> [String] {
        try ctx.mail.read { db in try db.resolve(s).map { try db.threads(in: $0).map(\.subject) } ?? [] }
    }

    @Test func starShowsInStarredAndUndoes() async throws {
        server.deliver(subject: "a", at: t0)
        let a2 = server.deliver(subject: "a2", at: t0.addingTimeInterval(1), thread: "t1")
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let thread = try #require(try ctx.mail.read { try $0.threads(in: "mb-inbox").first })
        let star = try #require(try await ctx.setFlagged(threadId: thread.id, true))
        #expect(try list(ctx, .starred) == ["a"])
        await ctx.waitForSync()
        // Only the newest message carries the flag.
        #expect(server.with { s in s.emails.values.filter { $0.keywords.contains("$flagged") }.map(\.id) } == [a2])
        try await ctx.undo(star)
        #expect(try list(ctx, .starred).isEmpty)
    }

    @Test func trashSpamAndNotDoneMoveWholeThreads() async throws {
        let a = server.deliver(subject: "a", at: t0)
        let b = server.deliver(subject: "b", at: t0.addingTimeInterval(1))
        server.with { $0.mailboxes["mb-trash"] = ("Trash", "trash"); $0.mailboxes["mb-junk"] = ("Junk", "junk") }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let threads = try ctx.mail.read { try $0.threads(in: "mb-inbox") }
        let ta = try #require(threads.first { $0.subject == "a" }), tb = try #require(threads.first { $0.subject == "b" })
        let trash = try #require(try await ctx.move(threadIds: [ta.id], toRole: "trash"))
        #expect(trash.leavesList)
        try await ctx.move(threadIds: [tb.id], toRole: "junk")
        #expect(try list(ctx, .role("inbox")).isEmpty)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-trash"])
        #expect(server.with { $0.emails[b]?.mailboxIds } == ["mb-junk"])
        try await ctx.undo(trash)
        #expect(try list(ctx, .role("inbox")) == ["a"])

        try await ctx.archive(threadIds: [ta.id])
        try #require(try await ctx.moveToInbox(threadIds: [ta.id]))
        #expect(try list(ctx, .role("inbox")) == ["a"])
    }

    @Test func spamAndNotSpamSetTheJunkKeywords() async throws {
        let a = server.deliver(subject: "a", at: t0)
        server.with { $0.mailboxes["mb-junk"] = ("Junk", "junk"); $0.emails[a]?.keywords.insert("$notjunk") }
        let ctx = try context()
        await ctx.requestSync()
        await ctx.waitForSync()
        let ta = try #require(try ctx.mail.read { try $0.threads(in: "mb-inbox").first })
        let spam = try #require(try await ctx.move(threadIds: [ta.id], toRole: "junk"))
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-junk"])
        #expect(server.with { $0.emails[a]?.keywords.intersection(["$junk", "$notjunk"]) } == ["$junk"])
        // Undo puts back exactly what was there: $notjunk again, no $junk.
        try await ctx.undo(spam)
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox"])
        #expect(server.with { $0.emails[a]?.keywords.intersection(["$junk", "$notjunk"]) } == ["$notjunk"])

        try await ctx.move(threadIds: [ta.id], toRole: "junk")
        let notSpam = try #require(try await ctx.notSpam(threadIds: [ta.id]))
        #expect(notSpam.leavesList)
        #expect(try list(ctx, .role("inbox")) == ["a"])
        await ctx.waitForSync()
        #expect(server.with { $0.emails[a]?.mailboxIds } == ["mb-inbox"])
        #expect(server.with { $0.emails[a]?.keywords.intersection(["$junk", "$notjunk"]) } == ["$notjunk"])
        // Nothing in Junk: nothing to do.
        #expect(try await ctx.notSpam(threadIds: [ta.id]) == nil)
    }

    @MainActor @Test func keysAndFilterUseTheTable() {
        var ran: [String] = []
        let list = [
            Command("done", "Done", keys: "E") { ran.append("done") },
            Command("notdone", "Move to Inbox", keys: "⇧E", enabled: false) { ran.append("notdone") },
            Command("go.inbox", "Go to Inbox", keys: "G I") { ran.append("inbox") },
            Command("go.sent", "Go to Sent", keys: "G T") { ran.append("sent") },
        ]
        Commands.key("e", afterG: false, in: list)?.run()
        Commands.key("i", afterG: true, in: list)?.run()
        #expect(ran == ["done", "inbox"])
        #expect(Commands.key("E", afterG: false, in: list) == nil) // disabled
        #expect(Commands.key("i", afterG: false, in: list) == nil)
        #expect(Commands.filter(list, "go").map(\.id) == ["go.inbox", "go.sent"])
        #expect(Commands.filter(list, "inbox").map(\.id) == ["go.inbox"]) // disabled commands are not offered
        #expect(Commands.filter(list, "sent go").map(\.id) == ["go.sent"])
    }
}
