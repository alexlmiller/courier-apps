// Timing instrumentation, adapted from the work app's `Sources/Perf.swift` (ADR-0001). Debug builds only: in a
// release build every call is an empty inline function. Content-free by construction: fixed names, counts and
// milliseconds, never subjects, addresses, queries or ids.
//
// Line format: `TIMING <wall clock> +<seconds since process start> <name> key=value …`

import Foundation

public enum Perf {
    #if DEBUG
    nonisolated(unsafe) private static var file: FileHandle?
    nonisolated(unsafe) public private(set) static var on = false
    /// Collects every measurement by name (the benchmark driver reads them).
    nonisolated(unsafe) public static var collect = false
    private static let lock = NSLock()
    nonisolated(unsafe) private static var records: [String: [Double]] = [:]
    nonisolated(unsafe) private static var counters: [String: Int] = [:]

    /// Turns timing lines on: to `log` (created mode 600) when given, else to stderr.
    public static func configure(timing: Bool, log: URL? = nil) {
        if let log {
            let fm = FileManager.default
            if !fm.fileExists(atPath: log.path) { fm.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
            file = FileHandle(forWritingAtPath: log.path)
            _ = try? file?.seekToEnd()
        }
        on = timing || log != nil
    }

    /// When this process started (the kernel's record), as seconds since 1970: launch phases count from it.
    public static let processStart: Double = {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date().timeIntervalSince1970 }
        return Double(info.kp_proc.p_starttime.tv_sec) + Double(info.kp_proc.p_starttime.tv_usec) / 1e6
    }()
    public static var sinceStart: Double { Date().timeIntervalSince1970 - processStart }

    public static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    public static func ms(since t: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6 }
    private static func f(_ v: Double) -> String { String(format: v < 10 ? "%.2f" : "%.1f", v) }
    private static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()

    public static func line(_ text: @autoclosure () -> String) {
        guard on else { return }
        let out = Data("TIMING \(clock.string(from: Date())) +\(String(format: "%.3f", sinceStart)) \(text())\n".utf8)
        lock.lock(); defer { lock.unlock() }
        if let file { file.write(out) } else { FileHandle.standardError.write(out) }
    }

    public static func record(_ name: String, _ ms: Double) {
        guard collect else { return }
        lock.lock(); records[name, default: []].append(ms); lock.unlock()
    }

    public static func count(_ name: String) {
        guard collect else { return }
        lock.lock(); counters[name, default: 0] += 1; lock.unlock()
    }
    public static func counted(_ name: String) -> Int { lock.lock(); defer { lock.unlock() }; return counters[name] ?? 0 }
    public static func recorded(_ name: String) -> [Double] { lock.lock(); defer { lock.unlock() }; return records[name] ?? [] }
    public static func clearRecorded(_ name: String) { lock.lock(); records[name] = nil; lock.unlock() }

    /// Times `body`; logs `<name> ms= n= main=`.
    @discardableResult
    public static func measure<T>(_ name: StaticString, n: @autoclosure () -> Int = -1, _ body: () throws -> T) rethrows -> T {
        guard on || collect else { return try body() }
        let t = now()
        defer { let d = ms(since: t); record("\(name)", d); line("\(name) ms=\(f(d)) n=\(n()) main=\(Thread.isMainThread)") }
        return try body()
    }

    /// A duration measured by the caller.
    public static func report(_ name: StaticString, since t: UInt64, _ extra: @autoclosure () -> String = "") {
        guard on || collect else { return }
        let d = ms(since: t)
        record("\(name)", d)
        line("\(name) ms=\(f(d)) main=\(Thread.isMainThread) \(extra())")
    }

    /// A point in the launch: `mark <name>` with the time since process start.
    public static func mark(_ name: StaticString) {
        guard on || collect else { return }
        record("mark_\(name)", sinceStart * 1000)
        line("mark \(name)")
    }

    /// The process's physical footprint in MB, as Activity Monitor's Memory column shows it.
    public static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_000_000 : -1
    }
    #else
    public static let on = false
    @inline(__always) public static func now() -> UInt64 { 0 }
    @inline(__always) public static func line(_ text: @autoclosure () -> String) {}
    @inline(__always) @discardableResult
    public static func measure<T>(_ name: StaticString, n: @autoclosure () -> Int = -1, _ body: () throws -> T) rethrows -> T { try body() }
    @inline(__always) public static func report(_ name: StaticString, since t: UInt64, _ extra: @autoclosure () -> String = "") {}
    @inline(__always) public static func mark(_ name: StaticString) {}
    @inline(__always) public static func count(_ name: String) {}
    #endif
}
