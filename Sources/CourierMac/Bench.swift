// Safe test modes and the app's benchmark driver, adapted from the work app's `Debug.swift` (ADR-0001). Debug
// builds only: none of this is in a release build.
//
//   --profile <dir>        open the synthetic mailbox in <dir> (made by `courier-bench make-profile`) instead of the
//                          accounts: no Keychain, no registry, and a transport that is always offline
//   --bench <file>         (with --profile) run the app scenarios, write the numbers to <file> as JSON, quit
//   --list-host list|lazy|table  the thread list's host (spike C1): SwiftUI `List`, a `LazyVStack`, or ThreadTable (the default)
//   --timing               timing lines to stderr
//   --window-size <w>x<h>  the main window's size, for screenshots beside docs/mockups

#if DEBUG
import AppKit
import MailCore
import MailUI
import SwiftUI

enum DebugFlags {
    static let args = CommandLine.arguments
    static func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
    static func has(_ flag: String) -> Bool { args.contains(flag) }

    static let profile: URL? = value("--profile").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
    static let bench: URL? = value("--bench").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    static let listHost = value("--list-host") ?? "table"
    static let windowSize: CGSize? = value("--window-size").flatMap { v in
        let p = v.split(separator: "x").compactMap { Double($0) }
        return p.count == 2 ? CGSize(width: p[0], height: p[1]) : nil
    }

    /// The synthetic profile's account, or nil without `--profile`. Exits on a folder that is not a profile, so a
    /// typo can never open real account data.
    static func profileAccount() -> (AccountRecord, AccountContext)? {
        guard let dir = profile else { return nil }
        guard FileManager.default.fileExists(atPath: dir.appending(path: "PROFILE").path) else {
            FileHandle.standardError.write(Data("\(dir.path) is not a synthetic profile (no PROFILE file)\n".utf8))
            exit(2)
        }
        Perf.configure(timing: has("--timing"))
        Perf.collect = bench != nil
        let url = URL(string: "https://jmap.example.test/.well-known/jmap")!
        let record = AccountRecord(id: "synthetic-profile", sessionURL: url, username: "casey.synthetic@example.test", name: "Casey")
        do {
            let context = try AccountContext(id: record.id, directory: dir,
                                             client: JMAPClient(sessionURL: url, token: "synthetic", transport: Offline()))
            return (record, context)
        } catch {
            FileHandle.standardError.write(Data("can't open the profile: \(error)\n".utf8))
            exit(2)
        }
    }

    struct Offline: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
    }
}

/// Runs the app scenarios once the first rows are on screen. Names match the work app's `--bench` JSON where they
/// measure the same thing.
@MainActor final class Bench {
    let model: AccountModel
    let out: URL
    private var results: [String: Double] = [:]
    private var stallMax = 0.0

    init(model: AccountModel, out: URL) {
        self.model = model
        self.out = out
    }

    /// Waits on the main run loop until `done` holds and the loop has gone idle once after it.
    private func until(_ timeout: Double = 10, _ done: () -> Bool) async -> Bool {
        let t = Perf.now()
        while !done() {
            if Perf.ms(since: t) > timeout * 1000 { return false }
            try? await Task.sleep(for: .milliseconds(1))
        }
        await idle()
        return true
    }

    /// Returns after the main run loop has finished its current pass (layout, display and commit included).
    private func idle() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            var observer: CFRunLoopObserver?
            observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max) { _, _ in
                if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
                c.resume()
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    /// Times an action from its start until the main run loop is idle again with `done` true.
    private func timed(_ name: String, _ action: () -> Void, until done: () -> Bool) async -> Double {
        let t = Perf.now()
        action()
        results["\(name)_handled_ms"] = max(results["\(name)_handled_ms"] ?? 0, Perf.ms(since: t))
        _ = await until(10, done)
        return Perf.ms(since: t)
    }

    /// Main thread time spent outside waiting, summed (the work app's `_busy_ms`).
    private var busy = 0.0

    private func watchStalls() {
        var began = Perf.now()
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { [weak self] _, activity in
            if activity == .afterWaiting { began = Perf.now() } else {
                let d = Perf.ms(since: began)
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.busy += d
                    if d > self.stallMax { self.stallMax = d }
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    func run() async {
        guard await until(30, { !model.rows.isEmpty }) else { finish(); return }
        results["launch_first_rows_ms"] = Perf.sinceStart * 1000
        results["footprint_launch_mb"] = Perf.footprintMB()
        watchStalls()
        stallMax = 0
        try? await Task.sleep(for: .milliseconds(300))

        // j/k through the first 60 rows, each opening its thread, from the top.
        func p(_ v: [Double], _ q: Double) -> Double { let s = v.sorted(); return s[min(s.count - 1, Int(Double(s.count) * q))] }
        if DebugFlags.has("--bench-loop-jk") {   // for a profiler: j/k up and down the first 100 rows until killed
            var step = 1
            while true {
                for _ in 0..<100 {
                    let before = model.selection
                    _ = await timed("jk", { model.moveSelection(step) }, until: {
                        model.selection != before && model.messages.first?.threadId == model.selection
                    })
                }
                step = -step
            }
        }
        model.selection = nil
        _ = await until { model.messages.isEmpty }
        var jk: [Double] = [], jkBusy: [Double] = []
        for _ in 0..<60 {
            let before = model.selection
            busy = 0
            jk.append(await timed("jk", { model.moveSelection(1) }, until: {
                model.selection != before && model.messages.first?.threadId == model.selection
            }))
            jkBusy.append(busy)
        }
        results["jk_busy_ms"] = jkBusy.isEmpty ? 0 : p(jkBusy, 0.5)
        results["jk_busy_p95_ms"] = jkBusy.isEmpty ? 0 : p(jkBusy, 0.95)
        results["jk_idle_ms"] = p(jk, 0.5)
        results["jk_idle_p95_ms"] = p(jk, 0.95)

        // Opening a thread: the single message, then the 50-message one, first time and again.
        for (name, id) in [("open_small", "synthetic-thread-2"), ("open_long", "synthetic-thread-0")] {
            for pass in ["first", "repeat"] {
                model.selection = model.rows.first { $0.id != id }?.id
                _ = await until { model.messages.first?.threadId == model.selection }
                results["\(name)_\(pass)_ms"] = await timed(name, { model.selection = id }, until: {
                    model.messages.first?.threadId == id && model.bodies.count == model.messages.count
                })
            }
        }

        // Done on the selected thread: the row leaves and the next one is selected.
        var triage: [Double] = []
        for _ in 0..<10 {
            guard let id = model.selection else { break }
            triage.append(await timed("triage_done", { model.archiveSelection() }, until: {
                !model.rows.contains { $0.id == id } && model.selection != id
            }))
        }
        results["triage_done_ms"] = p(triage, 0.5)

        // Every inbox thread loaded into the list, then j/k at the bottom (spike C1: a long list).
        let t = Perf.now()
        while model.hasMore {
            model.loadMore()
            await idle()
        }
        results["load_all_ms"] = Perf.ms(since: t)
        results["load_all_rows"] = Double(model.rows.count)
        model.selection = model.rows.dropLast(70).last?.id
        _ = await until { model.messages.first?.threadId == model.selection }
        var jkBottom: [Double] = []
        for _ in 0..<60 {
            let before = model.selection
            jkBottom.append(await timed("jk_bottom", { model.moveSelection(1) }, until: {
                model.selection != before && model.messages.first?.threadId == model.selection
            }))
        }
        results["jk_bottom_idle_p95_ms"] = p(jkBottom, 0.95)

        // Bulk Done on 1,000 inbox threads: committed off the main thread, then the list patched.
        let ids = Array(model.rows.prefix(1000).map(\.id))
        let first = ids.first
        let tb = Perf.now()
        let context = model.context
        Task.detached { try? await context.archive(threadIds: ids) }
        _ = await until(30) { !model.rows.contains { $0.id == first } }
        results["bulk_1000_ms"] = Perf.ms(since: tb)

        results["main_stall_max_ms"] = stallMax
        results["footprint_end_mb"] = Perf.footprintMB()
        finish()
    }

    private func finish() {
        let rounded = results.mapValues { ($0 * 10).rounded() / 10 }
        if let data = try? JSONSerialization.data(withJSONObject: rounded, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: out)
        }
        for (k, v) in rounded.sorted(by: { $0.key < $1.key }) { print("\(k) \(v)") }
        exit(0)
    }
}
#endif
