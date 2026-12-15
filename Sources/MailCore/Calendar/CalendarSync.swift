import Foundation
import GRDB

/// One occurrence as views draw it.
public struct CalendarItem: Sendable, Hashable, Identifiable {
    public var eventHref: String
    public var recurrenceId: String
    public var calendarHref: String
    public var calendarName: String
    public var color: String?
    public var uid: String
    public var start: Date
    public var end: Date
    public var allDay: Bool
    public var summary: String
    public var location: String?
    public var status: String?
    public var joinURL: URL?
    /// This account's answer, when it is a guest.
    public var myPartstat: String?
    /// The organizer's and attendees' addresses, lowercased: what tells two copies of a meeting apart from two meetings.
    public var people: Set<String> = []
    /// For a sync rule's copy, the UID of the event it copies.
    public var copyOf: String? = nil
    /// How much the event shows beyond time and title (`ICalEvent.detail`).
    public var detail: Int = 0
    public var workingLocation = false

    public var id: String { eventHref + "#" + recurrenceId }
    public var cancelled: Bool { status == "CANCELLED" }
    /// The title as shown: "(no title)" for an event without one.
    public var shownTitle: String { summary.isEmpty ? "(no title)" : summary }
    public var declined: Bool { myPartstat == "DECLINED" }
}

extension MailStore {
    static func registerCalendar(_ m: inout DatabaseMigrator) {
        m.registerMigration("v6") { db in
            // The calendar (design.md "Calendar"): collections, raw resources, and the occurrences views read.
            try db.execute(sql: """
                CREATE TABLE calendar (
                    href TEXT PRIMARY KEY, name TEXT NOT NULL, color TEXT, sync_token TEXT,
                    read_only INTEGER NOT NULL, position INTEGER NOT NULL
                );
                CREATE TABLE event (
                    href TEXT PRIMARY KEY,
                    calendar_href TEXT NOT NULL REFERENCES calendar(href) ON DELETE CASCADE,
                    etag TEXT, uid TEXT NOT NULL, ics TEXT NOT NULL, recurring INTEGER NOT NULL, fetched_at REAL NOT NULL
                );
                CREATE INDEX event_uid ON event(uid);
                CREATE TABLE occurrence (
                    event_href TEXT NOT NULL REFERENCES event(href) ON DELETE CASCADE,
                    recurrence_id TEXT NOT NULL,
                    calendar_href TEXT NOT NULL, uid TEXT NOT NULL,
                    start REAL NOT NULL, end REAL NOT NULL, all_day INTEGER NOT NULL,
                    summary TEXT NOT NULL, location TEXT, status TEXT, join_url TEXT, my_partstat TEXT,
                    PRIMARY KEY (event_href, recurrence_id)
                );
                CREATE INDEX occurrence_start ON occurrence(start);
                """)
        }
        m.registerMigration("v7") { db in
            // Listing a calendar's events, and the agenda's window, without scanning every row.
            try db.execute(sql: """
                CREATE INDEX event_calendar ON event(calendar_href);
                CREATE INDEX occurrence_end ON occurrence(end);
                """)
        }
        m.registerMigration("calendar.people") { db in
            // Space-separated lowercased addresses of the organizer and attendees (`CalendarItem.people`). Rows stored
            // before it have none until their event is stored again.
            try db.execute(sql: "ALTER TABLE occurrence ADD COLUMN people TEXT")
        }
        m.registerMigration("calendar.copies") { db in
            // A sync rule's copy names its source (`CalendarItem.copyOf`), and `detail` picks which copy of a meeting
            // shows. Filled from the stored resources, so copies already stored merge at once.
            try db.execute(sql: """
                ALTER TABLE occurrence ADD COLUMN copy_of TEXT;
                ALTER TABLE occurrence ADD COLUMN detail INTEGER NOT NULL DEFAULT 0;
                """)
            for r in try Row.fetchAll(db, sql: "SELECT href, ics FROM event") {
                guard let e = ICal.events(r["ics"]).first else { continue }
                try db.execute(sql: "UPDATE occurrence SET copy_of = ?, detail = ? WHERE event_href = ?",
                               arguments: [e.copyOf, e.detail, r["href"] as String])
            }
        }
        m.registerMigration("calendar.workingLocation") { db in
            try db.execute(sql: "ALTER TABLE event ADD COLUMN working_location INTEGER NOT NULL DEFAULT 0")
            // Already synced resources need no network refresh. Do not infer the type from titles like "Home".
            let candidates = try String.fetchAll(db, sql: "SELECT href FROM event WHERE ics LIKE '%X-GOOGLE-EVENT-TYPE%'")
            for href in candidates {
                guard let ics = try String.fetchOne(db, sql: "SELECT ics FROM event WHERE href = ?", arguments: [href]),
                      ICal.events(ics).first?.workingLocation == true else { continue }
                try db.execute(sql: "UPDATE event SET working_location = 1 WHERE href = ?", arguments: [href])
            }
        }
    }
}

extension Database {
    /// Occurrences overlapping `[from, to)`, by start time, with their calendar's name and color.
    public func occurrences(from: Date, to: Date) throws -> [CalendarItem] {
        try Row.fetchAll(self, sql: """
            SELECT o.*, c.name AS calendar_name, c.color, e.working_location
            FROM occurrence o JOIN calendar c ON c.href = o.calendar_href JOIN event e ON e.href = o.event_href
            WHERE \(Self.occurrenceWindowSQL)
            ORDER BY o.all_day DESC, o.start, o.summary
            """, arguments: [from.timeIntervalSince1970, to.timeIntervalSince1970, from.timeIntervalSince1970, from.timeIntervalSince1970]).map { r in
            CalendarItem(eventHref: r["event_href"], recurrenceId: r["recurrence_id"], calendarHref: r["calendar_href"],
                         calendarName: r["calendar_name"], color: r["color"], uid: r["uid"],
                         start: Date(timeIntervalSince1970: r["start"]), end: Date(timeIntervalSince1970: r["end"]),
                         allDay: r["all_day"], summary: r["summary"], location: r["location"], status: r["status"],
                         joinURL: (r["join_url"] as String?).flatMap(URL.init(string:)), myPartstat: r["my_partstat"],
                         people: Self.people(r["people"]), copyOf: r["copy_of"], detail: r["detail"] ?? 0,
                         workingLocation: r["working_location"])
        }
    }

    static func people(_ text: String?) -> Set<String> { Set((text ?? "").split(separator: " ").map(String.init)) }

    public func calendars() throws -> [CalendarInfo] {
        // A feed's collection is read-only whatever its privileges say (calendar.md, The collection).
        // Writable calendars precede read-only feeds so duplicate-event merging keeps the editable copy.
        let feeds = Set(try calendarFeeds().compactMap(\.calendarHref).map(CalDAVClient.key))
        let rows = try Row.fetchAll(self, sql: "SELECT * FROM calendar ORDER BY position").map {
            CalendarInfo(href: $0["href"], name: $0["name"], color: $0["color"], syncToken: $0["sync_token"], readOnly: $0["read_only"] || feeds.contains(CalDAVClient.key($0["href"])))
        }
        return rows.filter { !$0.readOnly } + rows.filter { $0.readOnly }
    }

    /// Stores one resource and replaces its occurrences.
    func storeEvent(_ p: PreparedEvent, calendar: String) throws {
        let r = p.resource, ics = p.ics
        guard let uid = p.uid else {
            try execute(sql: "DELETE FROM event WHERE href = ?", arguments: [r.href])
            return
        }
        let recurring = p.recurring
        try execute(sql: """
            INSERT INTO event (href, calendar_href, etag, uid, ics, recurring, fetched_at, working_location) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(href) DO UPDATE SET calendar_href = excluded.calendar_href, etag = excluded.etag, uid = excluded.uid,
                ics = excluded.ics, recurring = excluded.recurring, fetched_at = excluded.fetched_at, working_location = excluded.working_location
            """, arguments: [r.href, calendar, r.etag, uid, ics, recurring, Date().timeIntervalSince1970, p.workingLocation])
        try execute(sql: "DELETE FROM occurrence WHERE event_href = ?", arguments: [r.href])
        for (e, join, mine) in p.occurrences {
            try execute(sql: """
                INSERT OR REPLACE INTO occurrence (event_href, recurrence_id, calendar_href, uid, start, end, all_day, summary,
                    location, status, join_url, my_partstat, people, copy_of, detail) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [r.href, e.recurrenceId ?? "", calendar, e.uid, e.start.timeIntervalSince1970, e.end.timeIntervalSince1970,
                                 e.allDay, e.summary, e.location, e.status, join, mine, e.people, p.copyOf, p.detail])
        }
    }

    /// Occurrences overlapping `[from, to)`. The `end` index bounds the scan to rows still running at `from`,
    /// not the whole history before `to`.
    static let occurrenceWindowSQL = "o.end >= ? AND o.start < ? AND (o.end > ? OR o.start >= ?)"

    /// An RRULE or RDATE on a VEVENT itself. A VTIMEZONE's daylight rules don't count, and neither does a
    /// component nested in the VEVENT (a VALARM).
    static func isRecurring(_ ics: String) -> Bool {
        var stack: [String] = []
        for line in ICal.lines(ics) {
            switch line.name {
            case "BEGIN": stack.append(line.value.uppercased())
            case "END": if !stack.isEmpty { stack.removeLast() }
            case "RRULE", "RDATE": if stack.last == "VEVENT" { return true }
            default: break
            }
        }
        return false
    }
}

extension AccountContext {
    /// The account's CalDAV client: same origin, same credentials and transport as its JMAP client.
    func calendarClient() -> CalDAVClient {
        if let dav { return dav }
        let c = CalDAVClient(sessionURL: client.sessionURL, credentials: client.credentials, transport: client.transport)
        dav = c
        return c
    }

    /// Runs after each mail sync: when a change signal came, or 5 minutes after the last run (the poll for a
    /// server without the signal). A calendar failure never fails mail sync; it is tried again next time.
    /// A refused sign-in is the one failure that leaves: it signs the account out, as mail sync would.
    func syncCalendarsIfDue(now: Date = Date()) async throws {
        guard !calendarUnsupported else { return }
        // A new time zone moves all-day and floating events at once, not at the next poll.
        let zoneMoved = (try? mail.read { try $0.meta(Self.calendarZoneKey) }) != TimeZone.current.identifier
        guard calendarDirty || zoneMoved || calendarSyncedAt.map({ now.timeIntervalSince($0) >= 300 }) ?? true else { return }
        calendarDirty = false
        do {
            try await syncCalendars(now: now)
            calendarSyncedAt = now
        } catch CalDAVClient.Failure.unsupported {
            calendarUnsupported = true
        } catch JMAPError.unauthorized {
            calendarDirty = true
            throw JMAPError.unauthorized
        } catch {
            calendarDirty = true
        }
    }

    /// A `StateChange` for a calendar type, or a reconnect: the next sync run includes the calendar.
    func calendarChanged() {
        calendarDirty = true
        feedsSyncedAt = nil
    }

    /// How far recurring events are expanded: from a year back to two years ahead of this month's start.
    static func calendarWindow(now: Date = Date()) -> DateInterval {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let month = cal.date(from: cal.dateComponents([.year, .month], from: now))!
        return DateInterval(start: cal.date(byAdding: .year, value: -1, to: month)!, end: cal.date(byAdding: .year, value: 2, to: month)!)
    }

    /// The time zone all-day dates and floating times were stored in (`ICal.events`).
    static let calendarZoneKey = "calendar_zone"

    /// One calendar sync run (design.md "Sync" under Calendar): the collection list, then `sync-collection` per
    /// calendar and `calendar-multiget` for what changed. A refused token lists the calendar again in full.
    /// `zone` is the device's: when it differs from the one events were stored in, they are stored again in it.
    public func syncCalendars(now: Date = Date(), zone: TimeZone = .current) async throws {
        guard !isMailOnly else { throw CalDAVClient.Failure.unsupported }
        let dav = calendarClient()
        let (remote, unsure) = try await dav.listing()
        let window = Self.calendarWindow(now: now)
        let me = Set(try mail.read { try String.fetchAll($0, sql: "SELECT email FROM identity") }.map { $0.lowercased() }
            + [await client.sessionIfNeeded().username.lowercased()])
        // An event stored under another spelling of its href (a multiget's absolute URL) is dropped, and its calendar
        // listed again in full, so it comes back under the one spelling (`CalDAVClient.canonical`).
        try mail.write { db in
            guard try db.meta("calendar_hrefs") == nil else { return }
            var relist = Set<String>()
            for r in try Row.fetchAll(db, sql: "SELECT href, calendar_href FROM event") {
                let href: String = r["href"]
                guard CalDAVClient.canonical(href) != href else { continue }
                try db.execute(sql: "DELETE FROM event WHERE href = ?", arguments: [href])
                relist.insert(r["calendar_href"])
            }
            for c in relist { try db.execute(sql: "UPDATE calendar SET sync_token = NULL WHERE href = ?", arguments: [c]) }
            try db.setMeta("calendar_hrefs", "canonical")
        }
        let stored = Dictionary(uniqueKeysWithValues: try mail.read { try $0.calendars() }.map { ($0.href, $0) })
        let windowKey = CalDAVClient.utc(window.start)
        let windowMoved = try mail.read { try $0.meta("calendar_window") } != windowKey
        // All-day dates and floating times are instants in the zone they were read in: a new zone reads each stored
        // event again, and fetches each recurring one's expansion again.
        let zoneMoved = try mail.read { try $0.meta(Self.calendarZoneKey) } != zone.identifier
        try mail.write { db in
            for (i, c) in remote.enumerated() {
                try db.execute(sql: """
                    INSERT INTO calendar (href, name, color, read_only, position) VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(href) DO UPDATE SET name = excluded.name, color = excluded.color, read_only = excluded.read_only,
                        position = excluded.position
                    """, arguments: [c.href, c.name, c.color, c.readOnly, i])
            }
            // A calendar the listing answered with an error is kept, with its events, until a listing settles it.
            let keep = Set(remote.map(\.href))
            for href in stored.keys where !keep.contains(href) && !unsure.contains(CalDAVClient.key(href)) { try db.execute(sql: "DELETE FROM calendar WHERE href = ?", arguments: [href]) }
        }
        // A resource that failed keeps its calendar's old token, and the window unmoved, so the next run asks again.
        // So does a stored calendar the listing couldn't settle: it is skipped now and must still move with the window.
        var windowDone = !stored.keys.contains { href in !remote.contains { $0.href == href } && unsure.contains(CalDAVClient.key(href)) }
        let expandAgain = windowMoved || zoneMoved
        for c in remote {
            let token = stored[c.href]?.syncToken
            if zoneMoved {
                let own = try mail.read {
                    try Row.fetchAll($0, sql: "SELECT href, etag, ics FROM event WHERE calendar_href = ? AND recurring = 0", arguments: [c.href])
                }
                let prepared = own.map { r in
                    PreparedEvent(DAVResource(href: r["href"], etag: r["etag"], data: nil), ics: r["ics"], instances: nil, me: me, zone: zone)
                }
                try mail.write { db in for p in prepared { try db.storeEvent(p, calendar: c.href) } }
            }
            // Nothing changed since the last run: the collection's token is the same.
            if let token, token == c.syncToken, !expandAgain { continue }
            var result: (changed: [DAVResource], removed: [String], token: String?)
            var full = token == nil
            do {
                result = try await dav.changes(c.href, since: token)
            } catch CalDAVClient.Failure.tokenRejected {
                result = try await dav.changes(c.href, since: nil)
                full = true
            }
            let etags = Dictionary(uniqueKeysWithValues: try mail.read {
                try Row.fetchAll($0, sql: "SELECT href, etag FROM event WHERE calendar_href = ?", arguments: [c.href]).map { ($0["href"] as String, $0["etag"] as String?) }
            })
            var removed = result.removed
            if full {
                // A full listing names everything that exists: the rest went away.
                let listed = Set(result.changed.map(\.href))
                removed += etags.keys.filter { !listed.contains($0) }
            }
            var fetch = result.changed.filter { $0.etag == nil || etags[$0.href] != $0.etag }.map(\.href)
            if expandAgain {
                let recurring = try mail.read { try String.fetchAll($0, sql: "SELECT href FROM event WHERE calendar_href = ? AND recurring = 1", arguments: [c.href]) }
                // Not one the listing says is gone: asking for it would stall the token, or a fetch could store it
                // only for the removal below to delete it.
                let gone = Set(removed)
                fetch = Array(Set(fetch + recurring.filter { !gone.contains($0) }))
            }
            var complete = true
            for batch in fetch.chunked(50) {
                let raw = try await dav.multiget(c.href, hrefs: batch, expand: nil)
                let recurring: [String] = raw.resources.compactMap { r in r.data.map { Database.isRecurring($0) } == true ? r.href : nil }
                let (instances, refused) = try await expandEach(dav, c.href, recurring, window)
                var expanded: [String: [ICalEvent]] = [:]
                for r in instances.resources { expanded[CalDAVClient.key(r.href)] = r.data.map { ICal.events($0, local: zone) } ?? [] }
                // A recurring event the server expanded to nothing has no occurrence in the window: it stores none,
                // not its master. One it refused for too many instances keeps its own VEVENTs. One whose expansion
                // failed is kept as stored and asked for again.
                let unexpanded = recurring.filter { !refused.contains($0) && expanded[CalDAVClient.key($0)] == nil }
                let skip = raw.failed.union(unexpanded).subtracting(instances.gone)
                if !skip.isEmpty { complete = false }
                removed += raw.gone.union(instances.gone)
                // Parsing and link detection run here, outside the write transaction.
                let prepared = raw.resources.filter { !skip.contains($0.href) && !instances.gone.contains($0.href) }.compactMap { r in
                    r.data.map { PreparedEvent(r, ics: $0, instances: expanded[CalDAVClient.key(r.href)], me: me, zone: zone) }
                }
                try mail.write { db in
                    for p in prepared { try db.storeEvent(p, calendar: c.href) }
                }
            }
            if !complete { windowDone = false }
            try mail.write { db in
                for href in removed { try db.execute(sql: "DELETE FROM event WHERE href = ?", arguments: [href]) }
                if complete {
                    try db.execute(sql: "UPDATE calendar SET sync_token = ? WHERE href = ?", arguments: [result.token ?? c.syncToken, c.href])
                }
            }
        }
        if windowDone {
            try mail.write { db in
                try db.setMeta("calendar_window", windowKey)
                try db.setMeta(Self.calendarZoneKey, zone.identifier)
            }
        }
        // Changes not yet acknowledged stay shown over what the server sent.
        try reapplyCalendarChanges(zone: zone)
        emit(.calendarChanged)
    }

    /// Expands a batch of recurring events. A server that refuses the batch for too many instances
    /// (`CALDAV:max-instances`, RFC 4791 section 5.2.8) is asked one event at a time; an event it still refuses
    /// keeps only its own VEVENTs rather than stopping the calendar's sync.
    /// Returns what the expansion fetched and the hrefs the server refused.
    func expandEach(_ dav: CalDAVClient, _ calendar: String, _ hrefs: [String], _ window: DateInterval) async throws
        -> (fetched: CalDAVClient.Fetched, refused: Set<String>) {
        guard !hrefs.isEmpty else { return (CalDAVClient.Fetched(), []) }
        do {
            return (try await dav.multiget(calendar, hrefs: hrefs, expand: window), [])
        } catch CalDAVClient.Failure.tooManyInstances {
            guard hrefs.count > 1 else { return (CalDAVClient.Fetched(), Set(hrefs)) }
            var out = CalDAVClient.Fetched(), refused: Set<String> = []
            for href in hrefs {
                do { out.merge(try await dav.multiget(calendar, hrefs: [href], expand: window)) }
                catch CalDAVClient.Failure.tooManyInstances { refused.insert(href) }
            }
            return (out, refused)
        }
    }
}

/// One fetched resource, parsed and with its meeting links found, ready to store in a short write.
struct PreparedEvent: Sendable {
    var resource: DAVResource
    var ics: String
    var uid: String?
    var recurring: Bool
    /// Each occurrence with its join link and this account's answer.
    var occurrences: [(ICalEvent, String?, String?)]
    /// The resource's own `ICalEvent.copyOf` and `detail`, kept on each occurrence.
    var copyOf: String?
    var detail: Int
    var workingLocation: Bool

    /// `instances` are the expanded VEVENTs of a recurring event, or nil to use the resource's own. All-day dates and
    /// floating times are read in `zone`.
    init(_ r: DAVResource, ics: String, instances: [ICalEvent]?, me: Set<String>, zone: TimeZone = .current) {
        let own = ICal.events(ics, local: zone)
        resource = r
        self.ics = ics
        uid = own.first?.uid
        recurring = Database.isRecurring(ics)
        copyOf = own.first?.copyOf
        detail = own.first?.detail ?? 0
        workingLocation = own.first?.workingLocation ?? false
        occurrences = (instances ?? own).map { e in
            (e, e.joinURL?.absoluteString, e.attendees.first { me.contains($0.email.lowercased()) }?.partstat)
        }
    }
}
