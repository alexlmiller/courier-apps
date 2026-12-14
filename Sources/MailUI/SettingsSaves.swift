import Foundation

/// A settings screen's saves, one at a time in the order they were asked for: a delete and its Undo land in that order.
@MainActor
final class SerialSaves {
    private var last: Task<Void, Never>?

    func run(_ work: @escaping @MainActor () async -> Void) {
        let before = last
        last = Task { @MainActor in
            await before?.value
            await work()
        }
    }

    /// Returns once every save asked for so far has finished.
    func idle() async { await last?.value }
}

/// The edit a save sent, kept while it fails: Retry sends it again, even after the screen went back to what the server has.
struct RetryableSave<Value> {
    private var sending: Value?
    private(set) var failedValue: Value?

    mutating func begin(_ value: Value) {
        sending = value
        failedValue = nil
    }

    mutating func failed() { failedValue = sending }

    mutating func succeeded() {
        sending = nil
        failedValue = nil
    }

    /// What Retry sends: the failed edit, else what the screen shows.
    func retry(shown: Value) -> Value { failedValue ?? shown }
}
