// courier-bench: the phase 0 timing harness (PLAN.md › Porting the performance work). Debug builds only, built
// with -O (see README › Benchmarks). Synthetic profiles only: it never opens a real account's folder.
//
//   courier-bench make-profile <dir> <N> [inbox share, default 0.1]
//   courier-bench make-mockup <dir>          the mailbox the design mockups show, for screenshots
//   courier-bench run <dir> --out <file.json> [--runs 5]
//   courier-bench c6-import | c6-sync | c6-verify …   spike C6 against a local test server (C6.swift)
//
// A profile folder is laid out like an account folder (`cache/mail.sqlite`, `work/`), so the Mac app can open it
// with `--profile <dir>`. `run` works on an APFS clone of the profile, so every run starts from the same mailbox.

import Foundation
import MailCore

#if DEBUG
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

let args = CommandLine.arguments
guard args.count >= 3 else {
    fail("usage: courier-bench make-profile <dir> <N> [inbox share] | run <dir> --out <file.json> [--runs N]")
}
let dir = URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath).standardizedFileURL   // unused by c6-*

func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }

switch args[1] {
case "make-profile":
    guard args.count >= 4, let n = Int(args[3]), n > 0 else { fail("usage: courier-bench make-profile <dir> <N> [inbox share]") }
    let share = args.count > 4 ? Double(args[4]) ?? 0.1 : 0.1
    let cache = dir.appending(path: "cache")
    guard !FileManager.default.fileExists(atPath: cache.path) else { fail("\(dir.path) already holds a profile") }
    for d in [dir, cache, dir.appending(path: "work")] {
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    try Data("synthetic profile for courier-bench and --profile\n".utf8).write(to: dir.appending(path: "PROFILE"))
    let t0 = Date()
    let store = try MailStore(path: cache.appending(path: "mail.sqlite").path)
    let s = try Synthetic.make(store, count: n, inboxShare: share)
    let mb = ((try? FileManager.default.attributesOfItem(atPath: cache.appending(path: "mail.sqlite").path)[.size] as? Int) ?? 0) / 1_000_000
    print("profile \(dir.path): messages=\(s.messages) threads=\(s.threads) inbox_threads=\(s.inboxThreads) body_mb=\(s.bodyBytes / 1_000_000) db_mb=\(mb) secs=\(String(format: "%.1f", Date().timeIntervalSince(t0)))")

case "make-mockup":
    // The mockups' synthetic mailbox (MailCore's SampleMail), for screenshots beside docs/mockups.
    guard !FileManager.default.fileExists(atPath: dir.appending(path: "cache").path) else { fail("\(dir.path) already holds a profile") }
    print("mockup profile \(dir.path): messages=\(try SampleMail.makeProfile(at: dir))")

case "run":
    guard FileManager.default.fileExists(atPath: dir.appending(path: "PROFILE").path) else {
        fail("\(dir.path) is not a synthetic profile: make one with make-profile")
    }
    guard let out = value("--out") else { fail("run needs --out <file.json>") }
    let runs = value("--runs").flatMap(Int.init) ?? 5
    Perf.collect = true
    var all: [[String: Double]] = []
    for i in 0..<runs {
        all.append(try await Scenarios.run(profile: dir))
        FileHandle.standardError.write(Data("  run \(i + 1) of \(runs)\n".utf8))
    }
    let names = Set(all.flatMap(\.keys)).sorted()
    var medians: [String: Double] = [:]
    for name in names {
        let v = all.compactMap { $0[name] }.sorted()
        medians[name] = (v[v.count / 2] * 10).rounded() / 10
    }
    let report: [String: Any] = ["runs": runs, "median": medians, "each": all]
    let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: URL(fileURLWithPath: (out as NSString).expandingTildeInPath))
    for name in names { print("\(name) \(medians[name]!)") }

case "c6-import", "c6-sync", "c6-verify":
    let session = URL(string: args[2])!
    guard ["127.0.0.1", "localhost"].contains(session.host() ?? ""), args.count >= 4 else {
        fail("C6 runs against a local test server only: c6-* <http://127.0.0.1:port/.well-known/jmap> <user:password> …")
    }
    let credentials = args[3]
    switch args[1] {
    case "c6-import":
        guard args.count >= 5, let n = Int(args[4]) else { fail("usage: c6-import <session url> <user:password> <N>") }
        try await C6.importMailbox(C6.Server(session, credentials), count: n)
    case "c6-sync":
        guard args.count >= 5 else { fail("usage: c6-sync <session url> <user:password> <dir> [--churn] [--exit-after-ms T]") }
        let dir = URL(fileURLWithPath: (args[4] as NSString).expandingTildeInPath)
        try await C6.sync(session, credentials, dir, churn: args.contains("--churn"), exitAfter: value("--exit-after-ms").flatMap(Int.init))
    default:
        guard args.count >= 5 else { fail("usage: c6-verify <session url> <user:password> <dir>") }
        let ok = try await C6.verify(session, credentials, URL(fileURLWithPath: (args[4] as NSString).expandingTildeInPath))
        exit(ok ? 0 : 1)
    }

default:
    fail("unknown command \(args[1])")
}
#else
FileHandle.standardError.write(Data("courier-bench is debug-only: build it with `swift build -Xswiftc -O --product courier-bench`\n".utf8))
exit(2)
#endif
