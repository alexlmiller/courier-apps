import Foundation
import Testing
@testable import MailUI

/// Settings screens save in the order edits were made, and Retry sends the edit that failed.
@MainActor @Suite struct SettingsSavesTests {
    @Test func savesRunOneAtATimeInOrder() async {
        let saves = SerialSaves()
        var order: [String] = []
        saves.run { try? await Task.sleep(for: .milliseconds(60)); order.append("delete") }
        saves.run { order.append("undo") }
        await saves.idle()
        #expect(order == ["delete", "undo"])
    }

    @Test func retrySendsTheFailedEditNotWhatIsShown() {
        var save = RetryableSave<[String]>()
        save.begin(["a", "b"])
        save.failed()
        // The screen went back to what the server has; Retry still sends the edit.
        #expect(save.retry(shown: ["a"]) == ["a", "b"])
        save.begin(["a", "c"])
        save.succeeded()
        #expect(save.retry(shown: ["a", "c"]) == ["a", "c"])
    }
}
