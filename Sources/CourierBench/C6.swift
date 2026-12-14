#if DEBUG
import Foundation
import GRDB
import MailCore
import Synchronization

/// Spike C6: does the sync design hold on a real JMAP server? Drives a local test server (Stalwart in Docker,
/// docs/spikes/c6-sync.md) with the synthetic mailbox, and checks courier's store against the server's own
/// listing. Loopback servers only: the session URL must be http://127.0.0.1 or localhost.
///
///   courier-bench c6-import <session url> <user:password> <N>
///   courier-bench c6-sync   <session url> <user:password> <dir> [--churn] [--exit-after-ms T]
///   courier-bench c6-verify <session url> <user:password> <dir>
enum C6 {
    /// A minimal JMAP caller for the import and the check, with Basic auth.
    final class Server: @unchecked Sendable {
        let session: URL, auth: String
        var apiUrl: URL!, uploadUrl: String!, accountId: String!
        let http = URLSession(configuration: .ephemeral)

        init(_ session: URL, _ userPassword: String) {
            self.session = session
            auth = "Basic " + Data(userPassword.utf8).base64EncodedString()
        }

        func connect() async throws {
            var req = URLRequest(url: session)
            req.setValue(auth, forHTTPHeaderField: "Authorization")
            let (data, _) = try await http.data(for: req)
            let s = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            apiUrl = URL(string: s["apiUrl"] as! String)!
            uploadUrl = s["uploadUrl"] as? String
            accountId = (s["primaryAccounts"] as! [String: String])["urn:ietf:params:jmap:mail"]
        }

        func call(_ calls: [[Any]]) async throws -> [[Any]] {
            var req = URLRequest(url: apiUrl)
            req.httpMethod = "POST"
            req.setValue(auth, forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"], "methodCalls": calls,
            ], options: [.withoutEscapingSlashes])
            let (data, _) = try await http.data(for: req)
            let body = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            guard let responses = body["methodResponses"] as? [[Any]] else { throw C6Error("no methodResponses: \(body)") }
            for r in responses where (r[0] as? String) == "error" { throw C6Error("method error: \(r[1])") }
            return responses
        }

        func upload(_ data: Data) async throws -> String {
            var req = URLRequest(url: URL(string: uploadUrl.replacingOccurrences(of: "{accountId}", with: accountId))!)
            req.httpMethod = "POST"
            req.setValue(auth, forHTTPHeaderField: "Authorization")
            req.setValue("message/rfc822", forHTTPHeaderField: "Content-Type")
            let (out, _) = try await http.upload(for: req, from: data)
            guard let j = try? JSONSerialization.jsonObject(with: out) as? [String: Any], let blob = j["blobId"] as? String else {
                throw C6Error("upload refused: \(String(decoding: out, as: UTF8.self).prefix(300))")
            }
            return blob
        }

        /// The server's mailbox ids by role, creating Archive if the server has none.
        func mailboxes() async throws -> [String: String] {
            func list() async throws -> [String: String] {
                let r = try await call([["Mailbox/get", ["accountId": accountId!, "ids": NSNull()], "m"]])
                var byRole: [String: String] = [:]
                for m in (r[0][1] as! [String: Any])["list"] as! [[String: Any]] {
                    if let role = m["role"] as? String { byRole[role] = m["id"] as? String }
                }
                return byRole
            }
            var byRole = try await list()
            if byRole["archive"] == nil {
                _ = try await call([["Mailbox/set", ["accountId": accountId!, "create": ["a": ["name": "Archive", "role": "archive"]]], "c"]])
                byRole = try await list()
            }
            return byRole
        }

        /// Every Email on the server with its mailboxes and keywords, listed by position while nothing changes.
        func listing() async throws -> [String: (mailboxes: Set<String>, keywords: Set<String>)] {
            var out: [String: (Set<String>, Set<String>)] = [:]
            var position = 0
            while true {
                let r = try await call([
                    ["Email/query", ["accountId": accountId!, "sort": [["property": "receivedAt", "isAscending": false]],
                                     "position": position, "limit": 500], "q"],
                    ["Email/get", ["accountId": accountId!, "#ids": ["resultOf": "q", "name": "Email/query", "path": "/ids"],
                                   "properties": ["id", "mailboxIds", "keywords"]], "g"],
                ])
                let ids = (r[0][1] as! [String: Any])["ids"] as! [String]
                let list = (r[1][1] as! [String: Any])["list"] as! [[String: Any]]
                for e in list {
                    out[e["id"] as! String] = (Set(((e["mailboxIds"] as? [String: Bool]) ?? [:]).keys),
                                               Set(((e["keywords"] as? [String: Bool]) ?? [:]).keys))
                }
                if list.count != ids.count {
                    FileHandle.standardError.write(Data("  server listed \(ids.count - list.count) ids that Email/get does not find\n".utf8))
                }
                if ids.count < 500 { return out }
                position += ids.count
            }
        }
    }

    struct C6Error: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }

    /// The synthetic message as RFC 5322: plain text, with In-Reply-To and References so the server threads it.
    static func rfc5322(_ m: SeedMessage) -> Data {
        let e = m.email
        func addr(_ a: EmailAddress) -> String { a.name.map { "\"\($0)\" <\(a.email)>" } ?? a.email }
        let date = e.receivedAt ?? Date()
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        var h = "From: \(addr(e.from!.first!))\r\nTo: \(e.to!.map(addr).joined(separator: ", "))\r\n"
        if let cc = e.cc, !cc.isEmpty { h += "Cc: \(cc.map(addr).joined(separator: ", "))\r\n" }
        h += "Subject: \(e.subject ?? "")\r\nDate: \(f.string(from: date))\r\nMessage-ID: <\(e.messageId!.first!)>\r\n"
        if let r = e.inReplyTo?.first { h += "In-Reply-To: <\(r)>\r\nReferences: <\(r)>\r\n" }
        if let l = e.listId { h += "List-Id: \(l)\r\n" }
        h += "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: 8bit\r\n\r\n"
        return Data((h + (m.body ?? "").replacingOccurrences(of: "\n", with: "\r\n")).utf8)
    }

    /// Imports `n` synthetic messages: uploads in parallel, then `Email/import` 100 at a time.
    static func importMailbox(_ server: Server, count n: Int) async throws {
        try await server.connect()
        let roles = try await server.mailboxes()
        var messages: [SeedMessage] = []
        _ = try Synthetic.generate(count: n) { messages.append($0) }
        let t0 = Date()
        for start in stride(from: 0, to: messages.count, by: 100) {
            let chunk = Array(messages[start..<min(start + 100, messages.count)])
            let blobs = try await withThrowingTaskGroup(of: (Int, String).self) { g in
                for (i, m) in chunk.enumerated() { g.addTask { (i, try await server.upload(rfc5322(m))) } }
                var out = [String](repeating: "", count: chunk.count)
                for try await (i, b) in g { out[i] = b }
                return out
            }
            var emails: [String: Any] = [:]
            for (i, m) in chunk.enumerated() {
                let boxes = Dictionary(uniqueKeysWithValues: (m.email.mailboxIds ?? [:]).keys.compactMap { id -> (String, Bool)? in
                    roles[String(id.dropFirst(3))].map { ($0, true) }
                })
                emails["k\(i)"] = ["blobId": blobs[i], "mailboxIds": boxes, "keywords": m.email.keywords ?? [:],
                                   "receivedAt": JMAPDate.format(m.email.receivedAt!)]
            }
            let r = try await server.call([["Email/import", ["accountId": server.accountId!, "emails": emails], "i"]])
            if let notCreated = (r[0][1] as! [String: Any])["notCreated"] as? [String: Any], !notCreated.isEmpty {
                throw C6Error("import refused: \(notCreated.first!)")
            }
            if (start / 100) % 50 == 0 { FileHandle.standardError.write(Data("  imported \(start + chunk.count) of \(n)\n".utf8)) }
        }
        print("c6_import n=\(n) secs=\(String(format: "%.1f", Date().timeIntervalSince(t0)))")
    }

    /// Rewrites courier's Bearer header as Basic for the test server; nothing else differs from the app.
    struct BasicAuth: HTTPTransport {
        let inner = URLSessionTransport()
        let auth: String
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            var r = request
            r.setValue(auth, forHTTPHeaderField: "Authorization")
            let (data, http) = try await inner.send(r)
            if http.statusCode != 200 || String(decoding: data, as: UTF8.self).contains("[\"error\""),
               ProcessInfo.processInfo.environment["C6_TRACE"] != nil {
                FileHandle.standardError.write(Data("C6_TRACE \(http.statusCode) request: \(String(decoding: r.httpBody ?? Data(), as: UTF8.self).prefix(1500))\nresponse: \(String(decoding: data, as: UTF8.self).suffix(700))\n".utf8))
            }
            return (data, http)
        }
    }

    /// Changes on the server while a sync runs: arrivals, deletions, moves and flags, every 150 ms.
    static func churn(_ server: Server, until stop: @escaping @Sendable () -> Bool) async throws -> Int {
        let roles = try await server.mailboxes()
        var r = SyntheticRandom(state: 0xC6C6)
        var changes = 0, round = 0
        while !stop() {
            round += 1
            let ids = try await server.call([["Email/query", ["accountId": server.accountId!, "position": r.int(2000), "limit": 6], "q"]])
            let some = ((ids[0][1] as! [String: Any])["ids"] as! [String])
            if some.count >= 3 {
                _ = try await server.call([["Email/set", ["accountId": server.accountId!,
                    "destroy": [some[0]],
                    "update": [some[1]: ["mailboxIds": [roles["archive"]!: true]],
                               some[2]: ["keywords/$flagged": true]]], "s"]])
                changes += 3
            }
            let arrival = Synthetic.arrivals(1, seed: UInt64(round), at: Date())[0]
            let blob = try await server.upload(rfc5322(arrival))
            _ = try await server.call([["Email/import", ["accountId": server.accountId!, "emails": ["n": [
                "blobId": blob, "mailboxIds": [roles["inbox"]!: true], "receivedAt": JMAPDate.format(Date())]]], "i"]])
            changes += 1
            try await Task.sleep(for: .milliseconds(150))
        }
        return changes
    }

    static func context(_ session: URL, _ userPassword: String, _ dir: URL) throws -> AccountContext {
        let transport = BasicAuth(auth: "Basic " + Data(userPassword.utf8).base64EncodedString())
        return try AccountContext(id: "c6", directory: dir, client: JMAPClient(sessionURL: session, token: "unused", transport: transport))
    }

    /// First sync into `dir` (or resumes one), timed. `--exit-after-ms` ends the process abruptly mid-run, as a crash.
    static func sync(_ session: URL, _ userPassword: String, _ dir: URL, churn withChurn: Bool, exitAfter: Int?) async throws {
        if let ms = exitAfter {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(ms)) {
                FileHandle.standardError.write(Data("  exiting mid-run (simulated crash)\n".utf8))
                _exit(9)
            }
        }
        let ctx = try context(session, userPassword, dir)
        let server = Server(session, userPassword)
        try await server.connect()
        let done = Mutex(false)
        let churnTask = withChurn ? Task { try await churn(server, until: { done.withLock { $0 } }) } : nil
        let t0 = Date()
        let events = ctx.events()
        let firstRows = Task { () -> Double? in
            for await e in events {
                if case .threadsChanged = e { return Date().timeIntervalSince(t0) }
            }
            return nil
        }
        await ctx.requestSync()
        await ctx.waitForSync()
        let secs = Date().timeIntervalSince(t0)
        done.withLock { $0 = true }
        let changes = try await churnTask?.value ?? 0
        firstRows.cancel()
        // Pick up whatever the churn did after the last pass, as the next push would.
        await ctx.requestSync()
        await ctx.waitForSync()
        let n = try ctx.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM email") } ?? 0
        print("c6_sync secs=\(String(format: "%.1f", secs)) messages=\(n) churn_changes=\(changes) status=\(await ctx.status)")
        try await ctx.close()
    }

    /// Compares the store in `dir` with the server: every id, mailbox and keyword.
    static func verify(_ session: URL, _ userPassword: String, _ dir: URL) async throws -> Bool {
        let server = Server(session, userPassword)
        try await server.connect()
        let remote = try await server.listing()
        let store = try MailStore(path: dir.appending(path: "cache/mail.sqlite").path)
        let local = try store.read { db -> [String: (Set<String>, Set<String>)] in
            var out: [String: (Set<String>, Set<String>)] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, keywords FROM email") {
                let kw = (try? JSONDecoder().decode([String].self, from: Data((row["keywords"] as String).utf8))) ?? []
                out[row["id"]] = ([], Set(kw))
            }
            for row in try Row.fetchAll(db, sql: "SELECT email_id, mailbox_id FROM email_mailbox") {
                out[row["email_id"] as String]?.0.insert(row["mailbox_id"])
            }
            return out
        }
        let missing = Set(remote.keys).subtracting(local.keys)
        let extra = Set(local.keys).subtracting(remote.keys)
        let differ = Set(remote.keys).intersection(local.keys).filter { remote[$0]!.mailboxes != local[$0]!.0 || remote[$0]!.keywords != local[$0]!.1 }
        print("c6_verify server=\(remote.count) local=\(local.count) missing=\(missing.count) extra=\(extra.count) differ=\(differ.count)")
        return missing.isEmpty && extra.isEmpty && differ.isEmpty
    }
}
#endif
