#if DEBUG
import Foundation
import GRDB
import MailCore

/// The store-level scenarios. Names match the work app's `--bench` JSON where they measure the same thing, so
/// the two compare line by line; `store_` names have no counterpart there. The app-level ones (key presses,
/// window, launch to first rows on screen) run in the Mac app's `--profile … --bench`.
enum Scenarios {
    /// A transport that is always offline: nothing a run does reaches a network.
    struct Offline: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
    }

    static func run(profile: URL) async throws -> [String: Double] {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appending(path: "courier-bench-\(UUID().uuidString.lowercased())")
        try fm.copyItem(at: profile, to: scratch)   // a clone on APFS: instant, and the profile stays as made
        defer { try? fm.removeItem(at: scratch) }
        var out: [String: Double] = [:]
        func time(_ body: () throws -> Void) rethrows -> Double { let t = Perf.now(); try body(); return Perf.ms(since: t) }
        func p95(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * 0.95))] }
        func median(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }

        // Cold: the first rows from a file not yet in the page cache, as after a reboot.
        out["store_first_rows_cold_ms"] = try time {
            let cold = try MailStore(path: scratch.appending(path: "cache/mail.sqlite").path)
            let mb = try cold.read { try $0.resolve(.role("inbox")) } ?? ""
            _ = try cold.read { try $0.threads(in: mb) }
        }

        // A clone is a new file with a cold page cache. The app's own database is warm after its first use, so
        // read the clone once (timed: about what a launch after a reboot adds) before the warm scenarios.
        out["store_warm_file_ms"] = try time {
            for name in ["mail.sqlite", "mail.sqlite-wal"] {
                let url = scratch.appending(path: "cache/\(name)")
                guard let h = try? FileHandle(forReadingFrom: url) else { continue }
                while try autoreleasepool(invoking: { try h.read(upToCount: 8 << 20).map { !$0.isEmpty } ?? false }) {}
                try h.close()
            }
        }

        // Open and the first page of the inbox: the store's part of launch to first rows.
        var store: MailStore!
        out["store_open_ms"] = try time { store = try MailStore(path: scratch.appending(path: "cache/mail.sqlite").path) }
        var inbox = "", firstPage: [ThreadSummary] = []
        out["store_first_rows_ms"] = try time {
            inbox = try store.read { try $0.resolve(.role("inbox")) } ?? ""
            firstPage = try store.read { try $0.threads(in: inbox) }
        }
        out["store_first_rows_n"] = Double(firstPage.count)

        // Paging: the whole inbox, then the first 10,000 threads of the archive, 200 at a time.
        for (name, role, cap) in [("inbox", "inbox", Int.max), ("archive", "archive", 50)] {
            guard let mb = try store.read({ try $0.resolve(.role(role)) }) else { continue }
            var key: ListKey?, times: [Double] = [], pages = 0
            while pages < cap {
                var page: [ThreadSummary] = []
                times.append(try time { page = try store.read { try $0.threads(in: mb, after: key) } })
                guard let last = page.last else { break }
                key = last.listKey
                pages += 1
            }
            out["store_page_\(name)_ms"] = median(times)
            out["store_page_\(name)_p95_ms"] = p95(times)
        }

        // Opening a thread: its messages and every stored body, decoded (before any rendering).
        for (name, thread) in [("small", Synthetic.smallThread), ("long", Synthetic.longThread)] {
            out["store_open_\(name)_ms"] = try time {
                let messages = try store.read { try $0.messages(inThread: thread) }
                let bodies = try store.read { try $0.storedBodies(inThread: thread) }
                var chars = 0
                for m in messages { chars += bodies[m.id].map { $0.decode().text.utf8.count } ?? 0 }
                precondition(chars > 0, "fixture thread \(thread) has no bodies")
            }
        }

        // Lane tabs and counts, read 300 ms after every change (off the main actor in the app).
        var laneTimes: [Double] = []
        for _ in 0..<5 { laneTimes.append(try time { _ = try store.read { try $0.laneSummaries() } }) }
        out["store_lane_summaries_ms"] = median(laneTimes)

        // The whole index built again, as after the update that adds it; a profile made before the index existed has none.
        out["store_index_all_ms"] = try time { try store.rebuildSearchIndex() }
        try store.checkpointNow()
        out["store_fts_mb"] = try store.read { try Double.fetchOne($0, sql: "SELECT SUM(length(block)) FROM email_fts_data") ?? 0 } / 1_000_000

        // Search (design.md "Search"): each keystroke of a subject word to its first page of rows, then the first
        // page and every hit of a subject word and of a word only in bodies. A page is what the list reads.
        func searchPage(_ text: String, all: Bool = false) throws -> Int {
            let q = SearchQuery(text)
            return try store.read { db in
                let hits = try db.search(q)
                return try db.searchRows(all ? hits[...] : hits.prefix(100), terms: q.highlights).count
            }
        }
        // Each keystroke of a word in some subjects, and of one in about half the messages (every reply quotes
        // "someone wrote").
        for (name, word) in [("word", Synthetic.subjectWord), ("dense", "someone")] {
            var keys: [Double] = []
            for n in 1...word.count { keys.append(try time { _ = try searchPage(String(word.prefix(n))) }) }
            out["search_key_\(name)_ms"] = median(keys)
            out["search_key_\(name)_max_ms"] = keys.max()
        }
        for (name, w) in [("word", Synthetic.subjectWord), ("body", Synthetic.bodyWord)] {
            var n = 0
            out["search_\(name)_first_ms"] = try time { n = try searchPage(w) }
            out["search_\(name)_ms"] = try time { n = try searchPage(w, all: true) }
            out["search_\(name)_n"] = Double(n)
            precondition(n > 0, "the search for \(w) finds nothing")
        }

        // A change touching 1,000 threads, read back for the list patch.
        let ids = try store.read { try String.fetchAll($0, sql: "SELECT thread_id FROM thread_row ORDER BY latest_at DESC LIMIT 1000") }
        out["store_threads_ids_1000_ms"] = try time { _ = try store.read { try $0.threads(ids: ids, in: inbox) } }

        // Arrivals: 25 batches of 20 new messages, stored and their threads rebuilt, as delta sync applies them.
        var inserts: [Double] = []
        for b in 0..<25 {
            let batch = Synthetic.arrivals(20, seed: UInt64(1000 + b), at: Date().addingTimeInterval(Double(b * 20)))
            inserts.append(try time { try store.seed(batch) })
        }
        out["store_insert_20_ms"] = median(inserts)
        out["store_insert_20_p95_ms"] = p95(inserts)

        // Bulk archive of 1,000 inbox threads through the outbox, offline: the local effect and the command,
        // in one transaction, as the app commits it before the action counts as done.
        let context = try AccountContext(id: "bench", directory: scratch,
                                         client: JMAPClient(sessionURL: URL(string: "https://jmap.example.test/.well-known/jmap")!,
                                                            token: "synthetic", transport: Offline()))
        let inboxThreads = try context.mail.read { db in
            try String.fetchAll(db, sql: "SELECT thread_id FROM thread_mailbox WHERE mailbox_id = ? ORDER BY latest_at DESC LIMIT 1000",
                                arguments: [inbox])
        }
        out["bulk_1000_n"] = Double(inboxThreads.count)
        let t = Perf.now()
        try await context.archive(threadIds: inboxThreads)
        out["bulk_1000_ms"] = Perf.ms(since: t)
        try context.mail.checkpointNow()
        try await context.close()

        for name in ["archive_write_wait", "archive_select", "enqueue_apply", "enqueue_record", "rebuild_threads", "archive_committed", "wal_checkpoint"] {
            out["\(name)_ms"] = Perf.recorded(name).last
            Perf.clearRecorded(name)
        }
        out["footprint_end_mb"] = Perf.footprintMB()
        return out
    }
}
#endif
