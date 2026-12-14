import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// The list hosts' diff (`ThreadTable` on the Mac, `ThreadCollection` on the iPhone).
@Suite struct ListHostTests {
    static func row(_ id: String, unread: Int = 0) -> ThreadSummary {
        ThreadSummary(Row([
            "thread_id": id, "latest_at": 1.0, "sort_at": 1.0, "subject": "s", "preview": "p", "participants": "a",
            "message_count": 1, "unread_count": unread, "flagged": false, "has_draft": false, "has_attachment": false,
        ]))
    }

    @Test func removalsKeepTheOtherRows() {
        let old = ["a", "b", "c", "d"].map { Self.row($0) }
        #expect(RowDiff.removals(from: old, to: [old[0], old[2]]) == IndexSet([1, 3]))
        #expect(RowDiff.removals(from: old, to: []) == IndexSet(0..<4))
    }

    /// A row that changed, moved or arrived needs a reload, not a removal.
    @Test func anythingButRemovalsIsNil() {
        let old = ["a", "b", "c"].map { Self.row($0) }
        #expect(RowDiff.removals(from: old, to: [Self.row("a", unread: 1)]) == nil)
        #expect(RowDiff.removals(from: old, to: [old[2], old[0]]) == nil)
        #expect(RowDiff.removals(from: old, to: [old[0], Self.row("x")]) == nil)
    }
}
