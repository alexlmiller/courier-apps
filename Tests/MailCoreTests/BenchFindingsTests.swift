import Foundation
import GRDB
import Testing
@testable import MailCore

/// Regression tests for what the phase 0 harness found (docs/spikes/phase0-bench.md).
@Suite struct BenchFindingsTests {
    let dir = URL.temporaryDirectory.appending(path: "courier-bench-findings-\(UUID().uuidString)")

    /// Archiving 1,000 threads took 9.4 s at 50,000 messages: the per-thread select joined from
    /// `email_mailbox` and scanned the whole inbox each time.
    @Test func archiveFindsAThreadsMessagesByTheThreadIndex() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try MailStore(path: dir.appending(path: "mail.sqlite").path)
        let plan = try store.read { db in
            try Row.fetchAll(db, sql: """
                EXPLAIN QUERY PLAN SELECT e.id FROM email e WHERE e.thread_id = ?
                AND EXISTS (SELECT 1 FROM email_mailbox m WHERE m.email_id = e.id AND m.mailbox_id = ?)
                """, arguments: ["t", "mb-inbox"]).map { $0["detail"] as String }
        }
        #expect(plan.first?.contains("email_thread") == true)
        #expect(!plan.contains { $0.hasPrefix("SCAN") })
    }

    /// Review round 5: closing an account left the checkpoint connection open, racing the removal of its files.
    @Test func closeClosesTheCheckpointConnectionToo() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try MailStore(path: dir.appending(path: "mail.sqlite").path)
        try store.write { try $0.setMeta("k", "v") } // schedules a checkpoint for after the close
        try store.close()
        #expect(throws: (any Error).self) { try store.checkpointNow() }
        #expect(throws: (any Error).self) { try store.read { try $0.meta("k") } }
    }

    /// The automatic checkpoint ran inside the committing transaction, with a full fsync of the database:
    /// it took bulk archive at 300,000 messages from 200 ms to 880 ms.
    @Test func commitsNeverCheckpoint() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try MailStore(path: dir.appending(path: "mail.sqlite").path)
        let auto = try store.pool.write { try Int.fetchOne($0, sql: "PRAGMA wal_autocheckpoint") }
        #expect(auto == 0)
        try store.write { db in
            for i in 0..<3000 { try db.setMeta("k\(i)", String(repeating: "x", count: 2000)) }
        }
        // The main file alone, without its WAL, holds only what was checkpointed into it.
        func checkpointedRows() throws -> Int {
            let copy = dir.appending(path: "copy-\(UUID().uuidString).sqlite")
            try FileManager.default.copyItem(at: dir.appending(path: "mail.sqlite"), to: copy)
            let q = try DatabaseQueue(path: copy.path)
            defer { try? q.close() }
            return try q.read { db in
                // Not even the schema is there until a checkpoint.
                guard try db.tableExists("meta") else { return 0 }
                return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM meta WHERE key LIKE 'k%'") ?? 0
            }
        }
        #expect(try checkpointedRows() == 0)
        try store.checkpointNow()
        #expect(try checkpointedRows() == 3000)
    }

    /// Spike C6: Stalwart rate-limits with 429. Sync waits as asked and carries on, instead of failing.
    @Test func aBusyServerIsWaitedFor() async throws {
        let server = FakeJMAPServer()
        server.deliver(subject: "one", at: Date(timeIntervalSince1970: 1_780_000_000))
        let ctx = try AccountContext(id: "busy", directory: dir, client: JMAPClient(sessionURL: server.sessionURL, token: "synthetic", transport: server))
        server.with { $0.busyRequests = 1 }
        await ctx.requestSync()
        await ctx.waitForSync()
        #expect(await ctx.status == .syncing("Waiting for the server"))
        try await Task.sleep(for: .milliseconds(2300))
        await ctx.waitForSync()
        #expect(await ctx.status == .idle)
        #expect(try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM email") } == 1)
        try await ctx.close()
    }
}
