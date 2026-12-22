import Foundation
import GRDB

/// A file attached to a message (design.md "Reading"). The bytes stay on the server until it is opened; an
/// opened file is kept in the account's `cache/files/` for 30 days from its last open.
public struct Attachment: Sendable, Hashable, Identifiable {
    public var emailId: String
    public var index: Int
    public var blobId: String
    public var name: String
    public var type: String
    public var size: Int
    /// An image the HTML places itself (`cid:`). Shown as a chip too, until the reader draws it in place.
    public var inline: Bool
    /// The downloaded file, relative to the account's files folder.
    public var file: String?
    public var openedAt: Date?

    public var id: String { "\(emailId)/\(index)" }
    public var isLocal: Bool { file != nil }

    /// Kinds courier never opens, on either platform: they are only previewed or shown in Finder.
    public var isExecutable: Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return Self.executable.contains(ext) || type.lowercased().hasPrefix("application/x-") && type.lowercased().contains("exec")
    }

    static let executable: Set<String> = [
        "app", "pkg", "mpkg", "dmg", "command", "tool", "sh", "zsh", "bash", "csh", "py", "pl", "rb", "js", "jar",
        "scpt", "scptd", "applescript", "workflow", "terminal", "exe", "msi", "bat", "cmd", "ps1", "vbs", "iso",
        "img", "dylib", "kext", "mobileconfig", "webloc", "inetloc", "fileloc", "url", "action", "prefpane", "osax",
        "plugin", "bundle", "ipa", "deb", "rpm",
        // Documents that run script or load remote content when opened in a browser or viewer.
        "html", "htm", "xhtml", "shtml", "mht", "mhtml", "svg", "svgz", "webarchive", "xml", "hta", "chm",
        "scr", "com", "lnk", "reg", "jse", "wsf", "wsh", "desktop", "appimage", "dotm", "docm", "xlsm", "pptm",
    ]
}

extension Database {
    /// Replaces a message's attachment list. Files already downloaded keep their place.
    func storeAttachments(_ emailId: String, _ parts: [BodyPartDTO], html: String?) throws {
        let kept = try Row.fetchAll(self, sql: "SELECT idx, blob_id, file, opened_at FROM attachment WHERE email_id = ? AND file IS NOT NULL",
                                    arguments: [emailId])
        // By part and blob: two parts with one blob each keep their own file and its last opening.
        var files: [String: (String, Double?)] = [:]
        for r in kept { files["\(r["idx"] as Int)/\(r["blob_id"] as String)"] = (r["file"], r["opened_at"]) }
        try execute(sql: "DELETE FROM attachment WHERE email_id = ?", arguments: [emailId])
        let lowered = html?.lowercased()
        for (i, p) in parts.enumerated() {
            guard let blob = p.blobId else { continue }
            let type = (p.type ?? "application/octet-stream").lowercased()
            // An empty `<>` is no id: it would match any `cid:` in the HTML.
            let cid = p.cid.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")) }.flatMap { $0.isEmpty ? nil : $0 }
            let inline = cid.map { c in p.disposition?.lowercased() != "attachment" && type.hasPrefix("image/")
                && lowered?.contains("cid:\(c.lowercased())") == true } ?? false
            let name = Self.displayName(p.name, type: type, index: i)
            try execute(sql: """
                INSERT INTO attachment (email_id, idx, blob_id, name, type, size, cid, inline, file, opened_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [emailId, i, blob, name, type, max(p.size ?? 0, 0), cid, inline,
                                 files["\(i)/\(blob)"]?.0, files["\(i)/\(blob)"]?.1])
        }
        try indexForSearch(emailId: emailId)
    }

    /// The sender's file name, reduced to one safe path component of at most 255 bytes (APFS's limit), keeping
    /// its extension when the name is cut, so a cut never changes what kind of file it looks like. It never
    /// starts or ends with a dot or a space, so it is never hidden, `.` or `..`.
    static func displayName(_ raw: String?, type: String, index: Int) -> String {
        let fallback = "attachment-\(index + 1)"
        var name = (raw ?? "").replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        name = String(String.UnicodeScalarView(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !Self.bidi.contains($0.value) }))
        name = name.trimmingCharacters(in: FileNames.edges)
        if name.isEmpty { return fallback }
        guard name.utf8.count > FileNames.limit else { return name }
        var ext = (name as NSString).pathExtension
        if ext.utf8.count > 16 { ext = "" }
        let tail = ext.isEmpty ? "" : "." + ext
        let stem = String(String.UnicodeScalarView(name.unicodeScalars.dropLast(tail.unicodeScalars.count)))
        let cut = FileNames.prefix(stem, bytes: FileNames.limit - tail.utf8.count).trimmingCharacters(in: FileNames.edges)
        return (cut.isEmpty ? fallback : cut) + tail
    }

    /// Bidirectional overrides and isolates, which can make `exe.pdf` read as `fdp.exe`.
    static let bidi: Set<UInt32> = [0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069, 0x200E, 0x200F]

    func attachments(_ emailId: String) throws -> [Attachment] {
        try Row.fetchAll(self, sql: "SELECT * FROM attachment WHERE email_id = ? ORDER BY idx", arguments: [emailId]).map(Attachment.init)
    }

    func attachments(inThread threadId: String) throws -> [Attachment] {
        try Row.fetchAll(self, sql: """
            SELECT a.* FROM attachment a JOIN email e ON e.id = a.email_id WHERE e.thread_id = ? ORDER BY a.email_id, a.idx
            """, arguments: [threadId]).map(Attachment.init)
    }
}

extension Attachment {
    init(_ r: Row) {
        self.init(emailId: r["email_id"], index: r["idx"], blobId: r["blob_id"], name: r["name"], type: r["type"], size: r["size"],
                  inline: r["inline"], file: r["file"], openedAt: (r["opened_at"] as Double?).map(Date.init(timeIntervalSince1970:)))
    }
}

extension AccountContext {
    /// Downloaded files are kept this long after their last open.
    public static let fileLifetime: TimeInterval = 30 * 86_400

    /// The attachment's file on this device, downloading it first if needed. Every open restarts its 30 days.
    /// On the Mac the file carries the quarantine attribute, so Gatekeeper checks it if it is ever run.
    public func open(_ a: Attachment) async throws -> URL {
        let fm = FileManager.default
        guard let current = try mail.read({ try $0.attachments(a.emailId).first { $0.index == a.index } }) else {
            throw JMAPError.badResponse("message removed")
        }
        if let rel = current.file, fm.fileExists(atPath: files.appending(path: rel).path) {
            try mail.write { try $0.execute(sql: "UPDATE attachment SET opened_at = ? WHERE email_id = ? AND idx = ?",
                                            arguments: [Date().timeIntervalSince1970, a.emailId, a.index]) }
            return files.appending(path: rel)
        }
        guard !closed else { throw CancellationError() }
        let key = UUID()
        let client = client
        // The stored row, not the caller's copy: its name is the one made safe when the list was stored.
        let task = Task { try await client.download(blobId: current.blobId, type: current.type, name: current.name) }
        downloads[key] = task
        defer { downloads[key] = nil }
        let temp = try await task.value
        defer { try? fm.removeItem(at: temp) }
        // The account closed while the file downloaded: its folder may already be gone, so write nothing.
        guard !closed, !Task.isCancelled else { throw CancellationError() }
        let folder = UUID().uuidString.lowercased()
        let dir = files.appending(path: folder, directoryHint: .isDirectory)
        // No intermediate folders: a missing files folder means the account was removed.
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var kept = false
        defer { if !kept { try? fm.removeItem(at: dir) } }
        let name = Database.displayName(current.name, type: current.type, index: current.index)
        let url = dir.appending(path: name)
        try fm.moveItem(at: temp, to: url)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try Quarantine.mark(url)
        let rel = "\(folder)/\(name)"
        let stored = try mail.write { db -> Bool in
            try db.execute(sql: "UPDATE attachment SET file = ?, opened_at = ? WHERE email_id = ? AND idx = ?",
                           arguments: [rel, Date().timeIntervalSince1970, a.emailId, a.index])
            return db.changesCount > 0
        }
        // The message went away while the file downloaded: nothing will clean the file up, so don't keep it.
        guard stored else { throw JMAPError.badResponse("message removed") }
        kept = true
        return url
    }

    /// Purges once a day at most.
    func purgeFilesIfDue(now: Date = Date()) {
        guard filesPurgedAt.map({ now.timeIntervalSince($0) >= 86_400 }) ?? true else { return }
        filesPurgedAt = now
        try? purgeFiles(now: now)
    }

    /// Deletes files not opened for 30 days, and folders no attachment row names (their message was removed).
    public func purgeFiles(now: Date = Date()) throws {
        let fm = FileManager.default
        let cutoff = now.timeIntervalSince1970 - Self.fileLifetime
        let expired = try mail.write { db -> [String] in
            let old = try String.fetchAll(db, sql: "SELECT file FROM attachment WHERE file IS NOT NULL AND opened_at < ?", arguments: [cutoff])
            try db.execute(sql: "UPDATE attachment SET file = NULL WHERE file IS NOT NULL AND opened_at < ?", arguments: [cutoff])
            return old
        }
        // An expired file's folder goes in the sweep below, unless another row still names it (a part sharing its blob).
        _ = expired
        let named = Set(try mail.read { try String.fetchAll($0, sql: "SELECT file FROM attachment WHERE file IS NOT NULL") }
            .compactMap { $0.split(separator: "/").first.map(String.init) })
        for dir in (try? fm.contentsOfDirectory(atPath: files.path)) ?? [] where !named.contains(dir) {
            try? fm.removeItem(at: files.appending(path: dir))
        }
    }
}

/// The quarantine attribute a browser sets on a download (Mac only).
enum Quarantine {
    /// The flags Safari sets on a download. A file that cannot be marked is not kept.
    static func mark(_ url: URL) throws {
        #if os(macOS)
        let value = String(format: "0083;%08lx;courier;", Int(Date().timeIntervalSince1970))
        let status = value.withCString { setxattr(url.path, "com.apple.quarantine", $0, strlen($0), 0, 0) }
        guard status == 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
        #endif
    }

    static func isMarked(_ url: URL) -> Bool {
        #if os(macOS)
        return getxattr(url.path, "com.apple.quarantine", nil, 0, 0, 0) > 0
        #else
        return true
        #endif
    }
}

/// File names on disk: APFS allows 255 bytes in one.
public enum FileNames {
    static let limit = 255
    /// Trimmed from both ends in one pass: trimming spaces and dots in turn can leave one of either.
    static let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))

    /// The longest start of `s` within `bytes` of UTF-8, cut between scalars: one character with many combining
    /// marks can be longer than the whole limit.
    static func prefix(_ s: String, bytes: Int) -> String {
        var out = String.UnicodeScalarView(), used = 0
        for u in s.unicodeScalars {
            used += UTF8.width(u)
            guard used <= bytes else { break }
            out.append(u)
        }
        return String(out)
    }

    /// `name 2.ext`: the `n`th copy of a file name, its stem cut so the whole stays within the limit.
    public static func numbered(_ filename: String, _ n: Int) -> String {
        var ext = (filename as NSString).pathExtension, base = (filename as NSString).deletingPathExtension
        // An extension too long to keep with the number is cut as part of the name.
        if ext.utf8.count + " \(n).".utf8.count >= limit { ext = ""; base = filename }
        let suffix = " \(n)" + (ext.isEmpty ? "" : "." + ext)
        return prefix(base, bytes: max(limit - suffix.utf8.count, 0)) + suffix
    }
}
