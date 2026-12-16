import Foundation
import GRDB

/// A calendar the server subscribes to (cf-mail-server `docs/extensions/calendar.md`, Type: CalendarFeed). Its events
/// arrive over CalDAV in a read-only collection (`calendarHref`); this is only the subscription. `url` is write-only on
/// the server, so it is never read back.
public struct CalendarFeed: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var creationId: String? = nil
    public var urlHost: String?
    public var name: String
    public var color: String?
    public var calendarHref: String?
    public var intervalMinutes: Int?
    public var alerts: Bool?
    public var lastSuccessAt: Date?
    public var failingSince: Date?
    public var lastError: String?
    /// Added here and not yet answered by the server.
    public var pending: Bool? = nil
    /// The server refused to add it (`notCreated`'s type): shown until removed.
    public var refused: String? = nil

    /// The feed's status in a few plain words: when it last updated, or what is wrong.
    public func status(now: Date = Date()) -> String {
        if let refused {
            return switch refused {
            case "unknown": "Check subscriptions before adding again"
            case "overQuota": "Too many calendars"
            case "invalidProperties": "Address not allowed"
            default: "Not added"
            }
        }
        if pending == true { return "Adding" }
        if let lastError {
            switch lastError {
            case "http-0", "timeout": return "No response"
            case "http-401", "http-403": return "Refused by its server"
            case "http-404", "http-410": return "Not found"
            case "too-large": return "Too large"
            case "too-many-events": return "Too many events"
            case "unreadable": return "Not a calendar"
            case "blocked-address": return "Address not allowed"
            case "too-many-redirects": return "Too many redirects"
            case "sealed": return "Add the address again"
            default: return "Its server failed"
            }
        }
        guard let lastSuccessAt else { return "Not updated yet" }
        let seconds = now.timeIntervalSince(lastSuccessAt)
        if seconds < 60 { return "Updated just now" }
        return "Updated " + RelativeDateTimeFormatter().localizedString(for: lastSuccessAt, relativeTo: now)
    }
}

/// What the server allows (`accountCapabilities` calendar: `feeds`, `maxFeeds`, `minFeedIntervalMinutes`).
public struct FeedLimits: Sendable, Codable, Hashable {
    public var maxFeeds: Int
    public var minIntervalMinutes: Int

    /// The update intervals offered, in minutes.
    public var intervals: [Int] { [15, 30, 60, 180, 360, 720, 1440].filter { $0 >= minIntervalMinutes } }
}

/// One queued change to the subscriptions: an outbox command of kind `feed`.
struct FeedCommand: Codable, Hashable {
    enum Op: String, Codable { case create, update, destroy }
    var op: Op
    /// The feed's id: a local `new-…` one for a create.
    var id: String
    // Persist before I/O. Later edits must not rewrite a create that may have landed.
    var attemptedState: String? = nil
    var keyed: Bool? = nil
    var url: String? = nil
    var name: String? = nil
    var color: String? = nil
    var alerts: Bool? = nil
    var intervalMinutes: Int? = nil
}

extension MailStore {
    static func registerFeeds(_ m: inout DatabaseMigrator) {
        m.registerMigration("calendar.feeds") { db in
            try db.execute(sql: "CREATE TABLE calendar_feed (id TEXT PRIMARY KEY, json TEXT NOT NULL)")
        }
    }
}

extension MetaKey {
    /// `FeedLimits` as JSON while the server offers feeds.
    static let feedLimits = "calendar.feeds"
    static let cancelledFeed = "calendar.cancelledFeed."
}

extension Database {
    public func calendarFeeds() throws -> [CalendarFeed] {
        try String.fetchAll(self, sql: "SELECT json FROM calendar_feed").compactMap {
            try? JSONDecoder.jmap.decode(CalendarFeed.self, from: Data($0.utf8))
        }.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
    }

    /// The server offers feeds: what it allows. Nil hides them.
    public func feedLimits() throws -> FeedLimits? {
        try meta(MetaKey.feedLimits).flatMap { try? JSONDecoder().decode(FeedLimits.self, from: Data($0.utf8)) }
    }

    func putFeed(_ f: CalendarFeed) throws {
        try execute(sql: "INSERT OR REPLACE INTO calendar_feed (id, json) VALUES (?, ?)",
                    arguments: [f.id, String(decoding: try JSONEncoder.jmap.encode(f), as: UTF8.self)])
    }

    func feed(_ id: String) throws -> CalendarFeed? {
        try String.fetchOne(self, sql: "SELECT json FROM calendar_feed WHERE id = ?", arguments: [id])
            .flatMap { try? JSONDecoder.jmap.decode(CalendarFeed.self, from: Data($0.utf8)) }
    }

    // A confirmation dialog may still hold the temporary ID after the create was acknowledged.
    func displayedFeed(_ id: String) throws -> CalendarFeed? {
        if let f = try feed(id) { return f }
        guard id.hasPrefix("new-") else { return nil }
        return try calendarFeeds().first { $0.creationId == id }
    }

    func feedCommands() throws -> [(row: Int64, command: FeedCommand)] {
        try Row.fetchAll(self, sql: "SELECT id, payload FROM outbox WHERE kind = 'feed' ORDER BY id").compactMap { r in
            let text: String = r["payload"]
            return (try? JSONDecoder.jmap.decode(FeedCommand.self, from: Data(text.utf8))).map { (r["id"], $0) }
        }
    }

    func addFeedCommand(_ c: FeedCommand) throws {
        try execute(sql: "INSERT INTO outbox (kind, payload, created_at) VALUES ('feed', ?, ?)",
                    arguments: [String(decoding: try JSONEncoder.jmap.encode(c), as: UTF8.self), Date().timeIntervalSince1970])
    }

    func rewriteFeedCommand(_ row: Int64, _ c: FeedCommand) throws {
        try execute(sql: "UPDATE outbox SET payload = ? WHERE id = ?",
                    arguments: [String(decoding: try JSONEncoder.jmap.encode(c), as: UTF8.self), row])
    }
}

extension AccountContext {
    public nonisolated func calendarFeeds() -> [CalendarFeed] { (try? mail.read { try $0.calendarFeeds() }) ?? [] }
    public nonisolated func feedLimits() -> FeedLimits? { (try? mail.read { try $0.feedLimits() }) ?? nil }

    /// Subscribes to a calendar at `url` (`webcal:` is taken as `https:`). Listed at once; the server adds it at the
    /// next flush.
    public func addCalendarFeed(url: String, name: String, color: String?, alerts: Bool) throws {
        let id = "new-" + UUID().uuidString.lowercased()
        let host = URL(string: url)?.host
        try mail.write { db in
            try db.putFeed(CalendarFeed(id: id, urlHost: host, name: name, color: color, alerts: alerts, pending: true))
            try db.addFeedCommand(FeedCommand(op: .create, id: id, url: url, name: name, color: color, alerts: alerts))
        }
        emit(.calendarFeedsChanged)
        requestSync()
    }

    /// Changes how often the server reads the feed, or whether its events alert.
    public func updateCalendarFeed(_ id: String, intervalMinutes: Int? = nil, alerts: Bool? = nil) throws {
        try mail.write { db in
            guard var f = try db.displayedFeed(id) else { return }
            let id = f.id
            if let intervalMinutes { f.intervalMinutes = intervalMinutes }
            if let alerts { f.alerts = alerts }
            try db.putFeed(f)
            // After a state conflict, earlier edits may already follow the create.
            // Only coalesce into the last command so an older edit never wins.
            if let (row, create) = try db.feedCommands().last(where: { $0.command.id == id }),
               create.op == .create, create.attemptedState == nil {
                var c = create
                if let intervalMinutes { c.intervalMinutes = intervalMinutes }
                if let alerts { c.alerts = alerts }
                try db.rewriteFeedCommand(row, c)
            } else if f.refused == nil {
                try db.addFeedCommand(FeedCommand(op: .update, id: id, alerts: alerts, intervalMinutes: intervalMinutes))
            }
        }
        emit(.calendarFeedsChanged)
        requestSync()
    }

    /// Unsubscribes. The server removes the calendar and its events.
    public func removeCalendarFeed(_ id: String) throws {
        try mail.write { db in
            guard let f = try db.displayedFeed(id) else { return }
            let id = f.id
            try db.execute(sql: "DELETE FROM calendar_feed WHERE id = ?", arguments: [id])
            let queued = try db.feedCommands().filter { $0.command.id == id }
            if queued.contains(where: { $0.command.op == .create && $0.command.attemptedState == nil }) || f.refused != nil {
                // Never reached the server: nothing to remove there.
                for q in queued { try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [q.row]) }
            } else {
                try db.addFeedCommand(FeedCommand(op: .destroy, id: id))
            }
        }
        emit(.calendarFeedsChanged)
        requestSync()
    }

    /// Send creates before dependent changes, then refresh the list. Runs
    /// with each sync while changes wait, and otherwise with the calendar's 5-minute poll.
    func syncCalendarFeeds(force: Bool = false, now: Date = Date()) async throws {
        let session = try await client.sessionIfNeeded()
        let caps = session.mailAccountId.flatMap { session.accounts[$0]?.accountCapabilities[Capability.calendar] }
        let limits: FeedLimits? = session.mailAccountHas(Capability.calendar) && caps?["feeds"]?.bool == true
            ? FeedLimits(maxFeeds: caps?["maxFeeds"]?.int ?? 20, minIntervalMinutes: caps?["minFeedIntervalMinutes"]?.int ?? 15) : nil
        let commands = try mail.read { try $0.feedCommands() }
        let limitsChanged = try mail.write { db -> Bool in
            let text = try limits.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
            guard try db.meta(MetaKey.feedLimits) != text else { return false }
            try db.setMeta(MetaKey.feedLimits, text)
            return true
        }
        if limitsChanged { emit(.calendarFeedsChanged) }
        guard limits != nil else { return }
        guard force || !commands.isEmpty || limitsChanged || feedsSyncedAt.map({ now.timeIntervalSince($0) >= 300 }) ?? true else { return }
        let acct: JSONValue = .string(try await client.accountId())

        let supportsKey = caps?["feedCreationId"]?.bool == true
        for (row, c) in commands where c.op == .create {
            try await sendFeedCreate(row, account: acct, supportsKey: supportsKey)
        }

        // Re-read after resolving temporary IDs. A removal supersedes any queued edits.
        let pending = try mail.read { try $0.feedCommands() }.filter { !$0.command.id.hasPrefix("new-") }
        if !pending.isEmpty {
            var update: [String: JSONValue] = [:], destroy: Set<String> = []
            for (_, c) in pending {
                if c.op == .destroy { destroy.insert(c.id); update[c.id] = nil; continue }
                guard !destroy.contains(c.id) else { continue }
                var patch = update[c.id]?.object ?? [:]
                if let alerts = c.alerts { patch["alerts"] = .bool(alerts) }
                if let i = c.intervalMinutes { patch["intervalMinutes"] = .number(Double(i)) }
                update[c.id] = .object(patch)
            }
            var b = RequestBuilder()
            var args: [String: JSONValue] = ["accountId": acct]
            if !update.isEmpty { args["update"] = .object(update) }
            if !destroy.isEmpty { args["destroy"] = .strings(Array(destroy)) }
            let ref = b.add("CalendarFeed/set", args)
            let set: SetDTO?
            do {
                set = try await client.call(b).result(ref, as: SetDTO.self)
            } catch let e as JMAPError where e.isMethod && !e.isTransientMethod {
                // A definite refusal applies to the batch. Restore the server's values below.
                set = nil
            }
            try mail.write { db in
                for (row, c) in pending {
                    let removed = destroy.contains(c.id)
                    let error = removed ? set?.notDestroyed?[c.id] : set?.notUpdated?[c.id]
                    let done = removed ? set?.destroyed?.contains(c.id) : set?.updated?.keys.contains(c.id)
                    let permanent = error.map { !["serverFail", "serverUnavailable", "serverPartialFail", "rateLimit"].contains($0.type) } ?? false
                    if set == nil || done == true || permanent {
                        try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [row])
                    }
                }
            }
        }

        // A push arriving during readback must still invalidate the next poll.
        feedsSyncedAt = now
        var committed = false
        defer { if !committed { feedsSyncedAt = nil } }
        let snapshot = try await fetchFeeds(acct)
        let cleanup = try mail.write { db in
            // A timed-out create can commit after cancellation. Once the collection
            // advances, its original ifInState can no longer land. Keep no feed URL.
            var cleanup = false
            let keys = try String.fetchAll(db, sql: "SELECT key FROM meta WHERE key GLOB ? AND value != ?",
                                           arguments: [MetaKey.cancelledFeed + "*", snapshot.state])
            for key in keys {
                let id = String(key.dropFirst(MetaKey.cancelledFeed.count))
                if let late = snapshot.list.first(where: { $0.creationId == id }) {
                    try db.addFeedCommand(FeedCommand(op: .destroy, id: late.id))
                    cleanup = true
                }
                try db.setMeta(key, nil)
            }
            // A late /get must not undo an optimistic edit or resurrect a pending removal.
            let waiting = Set(try db.feedCommands().map(\.command.id))
            let cached = try db.calendarFeeds()
            let local = cached.filter { $0.id.hasPrefix("new-") || waiting.contains($0.id) }
            try db.execute(sql: "DELETE FROM calendar_feed")
            for var f in snapshot.list where !waiting.contains(f.id) {
                // Servers without feedCreationId cannot echo our local alias.
                if f.creationId == nil { f.creationId = cached.first { $0.id == f.id }?.creationId }
                try db.putFeed(f)
            }
            for f in local { try db.putFeed(f) }
            return cleanup
        }
        if cleanup { requestSync() }
        committed = true
        emit(.calendarFeedsChanged)
    }

    private func fetchFeeds(_ account: JSONValue) async throws -> GetDTO<CalendarFeed> {
        var b = RequestBuilder()
        let ref = b.add("CalendarFeed/get", ["accountId": account])
        return try await client.call(b).result(ref, as: GetDTO<CalendarFeed>.self)
    }

    private func sendFeedCreate(_ row: Int64, account: JSONValue, supportsKey: Bool, refreshOnce: Bool = true) async throws {
        let before = try await fetchFeeds(account)
        guard let (c, retrying) = try mail.write({ db -> (FeedCommand, Bool)? in
            guard var c = try db.feedCommands().first(where: { $0.row == row })?.command else { return nil }
            let retrying = c.attemptedState != nil
            if !retrying {
                c.attemptedState = before.state
                c.keyed = supportsKey
                try db.rewriteFeedCommand(row, c)
            }
            return (c, retrying)
        }), let state = c.attemptedState else { return }

        var remote = before.list.first { $0.creationId == c.id }?.id
        var refusal: String?
        if remote == nil {
            // A changed collection without a matching key cannot establish whether an
            // older server accepted this create, or another device already removed it.
            if try mail.read({ try $0.feed(c.id) == nil }) {
                // Never issue another create for a subscription the user already removed.
                refusal = "cancelled"
            } else if state != before.state || (c.keyed == true && !supportsKey) {
                refusal = "unknown"
            } else {
                var o: [String: JSONValue] = ["url": .string(c.url ?? ""), "name": .string(c.name ?? "")]
                if c.keyed == true { o["creationId"] = .string(c.id) }
                if let color = c.color { o["color"] = .string(color) }
                if let alerts = c.alerts { o["alerts"] = .bool(alerts) }
                if let i = c.intervalMinutes { o["intervalMinutes"] = .number(Double(i)) }
                var b = RequestBuilder()
                let ref = b.add("CalendarFeed/set", ["accountId": account, "ifInState": .string(state), "create": .object([c.id: .object(o)])])
                do {
                    let set = try await client.call(b).result(ref, as: SetDTO.self)
                    remote = set.created?[c.id]?["id"]?.string
                    refusal = set.notCreated?[c.id]?.type
                    if refusal == "alreadyExists" {
                        remote = try await fetchFeeds(account).list.first { $0.creationId == c.id }?.id
                        if remote == nil { refusal = "unknown" }
                    }
                    guard remote != nil || refusal != nil else { throw JMAPError.badResponse("Missing feed create result") }
                } catch JMAPError.method("stateMismatch", _) {
                    // A mismatch proves only this request failed. An earlier attempt
                    // could have landed since /get. Keep its original precondition.
                    if !retrying {
                        try mail.write { db in
                            var retry = c
                            retry.attemptedState = nil
                            try db.rewriteFeedCommand(row, retry)
                        }
                    }
                    if refreshOnce {
                        try await sendFeedCreate(row, account: account, supportsKey: supportsKey, refreshOnce: false)
                    } else {
                        scheduleRetry(atLeast: .seconds(30))
                    }
                    return
                } catch let e as JMAPError where e.isMethod && !e.isTransientMethod {
                    refusal = "forbidden"
                }
            }
        }

        // Retire the create, move local state and re-key dependent work in one commit.
        try mail.write { db in
            try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [row])
            if refusal == "cancelled", c.keyed == true, state == before.state {
                try db.setMeta(MetaKey.cancelledFeed + c.id, state)
            }
            for (other, queued) in try db.feedCommands() where queued.id == c.id {
                if let remote {
                    var command = queued
                    command.id = remote
                    try db.rewriteFeedCommand(other, command)
                } else {
                    try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [other])
                }
            }
            if var f = try db.feed(c.id) {
                try db.execute(sql: "DELETE FROM calendar_feed WHERE id = ?", arguments: [c.id])
                f.pending = nil
                f.refused = remote == nil ? refusal : nil
                f.id = remote ?? c.id
                if remote != nil { f.creationId = c.id }
                try db.putFeed(f)
            }
        }
        if remote != nil { calendarChanged() }
        emit(.calendarFeedsChanged)
    }
}
