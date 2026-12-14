import Foundation
import GRDB

/// A calendar the server subscribes to (cf-mail-server `docs/extensions/calendar.md`, Type: CalendarFeed). Its events
/// arrive over CalDAV in a read-only collection (`calendarHref`); this is only the subscription. `url` is write-only on
/// the server, so it is never read back.
public struct CalendarFeed: Sendable, Codable, Hashable, Identifiable {
    public var id: String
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
            guard var f = try db.feed(id) else { return }
            if let intervalMinutes { f.intervalMinutes = intervalMinutes }
            if let alerts { f.alerts = alerts }
            try db.putFeed(f)
            // A feed not on the server yet carries the change in its create.
            if let (row, create) = try db.feedCommands().first(where: { $0.command.op == .create && $0.command.id == id }) {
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
            let f = try db.feed(id)
            try db.execute(sql: "DELETE FROM calendar_feed WHERE id = ?", arguments: [id])
            let queued = try db.feedCommands().filter { $0.command.id == id }
            if queued.contains(where: { $0.command.op == .create }) || f?.refused != nil {
                // Never reached the server: nothing to remove there.
                for q in queued { try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [q.row]) }
            } else {
                try db.addFeedCommand(FeedCommand(op: .destroy, id: id))
            }
        }
        emit(.calendarFeedsChanged)
        requestSync()
    }

    /// Notes what the server allows, sends queued changes in one `CalendarFeed/set`, and reads every feed again. Runs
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

        var refused: [String: String] = [:]
        var created = false
        if !commands.isEmpty {
            var create: [String: JSONValue] = [:], update: [String: JSONValue] = [:], destroy: [String] = []
            for (_, c) in commands {
                switch c.op {
                case .create:
                    var o: [String: JSONValue] = ["url": .string(c.url ?? ""), "name": .string(c.name ?? "")]
                    if let color = c.color { o["color"] = .string(color) }
                    if let alerts = c.alerts { o["alerts"] = .bool(alerts) }
                    if let i = c.intervalMinutes { o["intervalMinutes"] = .number(Double(i)) }
                    create[c.id] = .object(o)
                case .update:
                    var patch = update[c.id]?.object ?? [:]
                    if let alerts = c.alerts { patch["alerts"] = .bool(alerts) }
                    if let i = c.intervalMinutes { patch["intervalMinutes"] = .number(Double(i)) }
                    update[c.id] = .object(patch)
                case .destroy:
                    destroy.append(c.id)
                    update[c.id] = nil
                }
            }
            var b = RequestBuilder()
            var args: [String: JSONValue] = ["accountId": acct]
            if !create.isEmpty { args["create"] = .object(create) }
            if !update.isEmpty { args["update"] = .object(update) }
            if !destroy.isEmpty { args["destroy"] = .strings(destroy) }
            let s = b.add("CalendarFeed/set", args)
            do {
                let set = try await client.call(b).result(s, as: SetDTO.self)
                for (id, e) in set.notCreated ?? [:] { refused[id] = e.type }
                created = !(set.created ?? [:]).isEmpty
            } catch let e as JMAPError where e.isMethod && !e.isTransientMethod {
                // A request the server can't take is dropped, and the list below shows what it has.
                for (_, c) in commands where c.op == .create { refused[c.id] = "forbidden" }
            }
            let last = commands.last!.row
            try mail.write { db in try db.execute(sql: "DELETE FROM outbox WHERE kind = 'feed' AND id <= ?", arguments: [last]) }
        }

        var b = RequestBuilder()
        let g = b.add("CalendarFeed/get", ["accountId": acct])
        let list = try await client.call(b).result(g, as: GetDTO<CalendarFeed>.self).list
        let failed = refused
        try mail.write { db in
            // Kept: adds still waiting and adds the server refused, so the list says what happened to them.
            let local = try db.calendarFeeds().filter { $0.id.hasPrefix("new-") }
            try db.execute(sql: "DELETE FROM calendar_feed")
            for f in list { try db.putFeed(f) }
            let waiting = Set(try db.feedCommands().map(\.command.id))
            for var f in local {
                if let type = failed[f.id] {
                    f.pending = nil
                    f.refused = type
                    try db.putFeed(f)
                } else if f.refused != nil || waiting.contains(f.id) {
                    try db.putFeed(f)
                }
            }
        }
        feedsSyncedAt = now
        emit(.calendarFeedsChanged)
        // A new feed's collection shows in the next calendar listing.
        if created { calendarChanged() }
    }
}
