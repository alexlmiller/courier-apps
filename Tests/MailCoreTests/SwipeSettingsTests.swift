import Testing
@testable import MailUI

/// Swipe settings (design.md "iPhone"): two per side, the full swipe's first.
@Suite struct SwipeSettingsTests {
    @Test func aSideKeepsItsOrderAndDropsNoneAndRepeats() {
        #expect(SwipeSettings.actions("done", "star") == [.action(.done), .action(.star)])
        #expect(SwipeSettings.actions("move", "trash") == [.move, .action(.trash)])
        #expect(SwipeSettings.actions("none", "read") == [.action(.read)])
        #expect(SwipeSettings.actions("move", "move") == [.move])
        #expect(SwipeSettings.actions("bogus", "none").isEmpty)
    }
}
