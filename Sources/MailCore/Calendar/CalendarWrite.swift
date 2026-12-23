import Foundation
import GRDB

/// An event as the editor and quick add give it.
public struct EventFields: Sendable, Hashable {
    public struct Guest: Sendable, Hashable {
        public var email: String
        public var name: String?
        public init(email: String, name: String? = nil) { self.email = email; self.name = name }
    }

    public var summary: String
    public var start: Date
    /// Exclusive. For an all-day event, the first moment of the day after the last one.
    public var end: Date
    public var allDay: Bool
    /// The zone a timed event is written in. nil: the device's.
    public var timeZone: TimeZone?
    public var location: String?
    public var notes: String?
    /// A video link, written as the event's URL.
    public var url: String?
    public var guests: [Guest]
    /// An RRULE value, without the "RRULE:" name.
    public var recurrence: String?
    /// Seconds before the start. nil on an edit: leave the alerts as they are.
    public var alerts: [TimeInterval]?
    /// The Message-ID, without angle brackets, of the email the event came from: a `LINK;LINKREL=related` to a `mid:`
    /// URI (RFC 9253, RFC 2392). The server strips it from invitations, so guests never see it.
    public var emailLink: String?
    /// Excluded instants (`EXDATE`) for a repeating event, preserved across `.ics` imports and edits.
    public var exdates: [Date]

    public init(summary: String, start: Date, end: Date, allDay: Bool = false, timeZone: TimeZone? = nil, location: String? = nil,
                notes: String? = nil, url: String? = nil, guests: [Guest] = [], recurrence: String? = nil, alerts: [TimeInterval]? = nil,
                emailLink: String? = nil, exdates: [Date] = []) {
        self.emailLink = emailLink
        self.summary = summary
        self.start = start
        self.end = end
        self.allDay = allDay
        self.timeZone = timeZone
        self.location = location
        self.notes = notes
        self.url = url
        self.guests = guests
        self.recurrence = recurrence
        self.alerts = alerts
        self.exdates = exdates
    }
}

/// Which events of a series a change applies to (design.md "Calendar writes").
public enum EventScope: Sendable, Hashable {
    /// The whole series, or the only event.
    case all
    /// The one occurrence: an override.
    case this
    /// This occurrence and the ones after it: the series ends and a new one starts.
    case following
}

public enum CalendarWriteError: Error, Equatable, Sendable {
    case noCalendar
    case readOnly
    case notFound
    /// The stored event can't be read back into fields: it is left as it is.
    case unreadable
}

/// An event as the store held it, or as a change makes it: laid over the cache until the server acknowledges the
/// change, and put back when the change is refused.
struct EventSnapshot: Codable, Sendable, Hashable {
    struct Occurrence: Codable, Sendable, Hashable {
        var recurrenceId: String
        var uid: String
        var start: Double
        var end: Double
        var allDay: Bool
        var summary: String
        var location: String?
        var status: String?
        var joinURL: String?
        var myPartstat: String?
        var people: String? = nil
    }

    var href: String
    var calendar: String
    var etag: String?
    /// nil: no such event.
    var ics: String?
    /// nil: the resource's own VEVENTs. A series lists them, since courier doesn't expand rules itself.
    var occurrences: [Occurrence]?
}

/// One queued write. Rows for the same event go out in order; a later one waits for the earlier one's ETag.
struct CalendarChange: Sendable {
    var id: Int64
    var href: String
    var calendar: String
    /// PUT or DELETE.
    var method: String
    var ics: String?
    /// The ETag the change was made against. nil and not `isNew`: waiting for an earlier change's ETag.
    var ifMatch: String?
    var isNew: Bool
    /// "Don't send": guests are told nothing (`Schedule-Send: none`). Otherwise their messages wait out the server's hold.
    var quiet: Bool
    var before: EventSnapshot
    var after: EventSnapshot
    var summary: String
    var attempts: Int
    var nextAt: Date?
    var waitsFor: Int64? = nil
}

extension WorkStore {
    static func registerCalendarChanges(_ m: inout DatabaseMigrator) {
        m.registerMigration("v4") { db in
            // Calendar edits not yet acknowledged (design.md "Calendar writes").
            try db.execute(sql: """
                CREATE TABLE calendar_change (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, href TEXT NOT NULL, calendar_href TEXT NOT NULL,
                    method TEXT NOT NULL, ics TEXT, if_match TEXT, is_new INTEGER NOT NULL, quiet INTEGER NOT NULL,
                    before_json TEXT NOT NULL, after_json TEXT NOT NULL, summary TEXT NOT NULL,
                    attempts INTEGER NOT NULL DEFAULT 0, next_at REAL, created_at REAL NOT NULL);
                CREATE INDEX calendar_change_href ON calendar_change(href, id);
                """)
        }
        m.registerMigration("calendarMoveDependency") { db in
            try db.execute(sql: "ALTER TABLE calendar_change ADD COLUMN waits_for INTEGER")
            // Older builds queued a move as adjacent writes sharing the same file name.
            try db.execute(sql: """
                UPDATE calendar_change AS d SET waits_for = d.id - 1
                WHERE d.method = 'DELETE' AND d.quiet = 1 AND EXISTS (
                    SELECT 1 FROM calendar_change p WHERE p.id = d.id - 1 AND p.method = 'PUT' AND p.is_new = 1
                    AND p.calendar_href != d.calendar_href
                    AND substr(p.href, length(p.calendar_href)+1) = substr(d.href, length(d.calendar_href)+1))
                """)
        }
    }

    func calendarChanges() throws -> [CalendarChange] {
        try pool.read { db in try Row.fetchAll(db, sql: "SELECT * FROM calendar_change ORDER BY id").compactMap(Self.change) }
    }

    func calendarChange(_ id: Int64) throws -> CalendarChange? {
        try pool.read { db in try Row.fetchOne(db, sql: "SELECT * FROM calendar_change WHERE id = ?", arguments: [id]).flatMap(Self.change) }
    }

    /// Records a change. One still waiting to go out for the same event takes this one's body instead, keeping what
    /// it was made against, so an event edited twice offline is written once. Deleting an event not yet created
    /// drops both.
    func enqueue(_ c: CalendarChange, notMerging inFlight: Int64?) throws {
        try enqueue([c], notMerging: inFlight)
    }

    /// A move and its dependency must survive a crash together. Do not fold either leg into an earlier edit.
    func enqueue(_ changes: [CalendarChange], notMerging inFlight: Int64?) throws {
        let move = changes.count == 2 && changes[0].method == "PUT" && changes[1].method == "DELETE"
        try pool.write { db in
            var parent: Int64?
            for c in changes {
                try Self.enqueue(c, db, inFlight, move)
                if move {
                    if let parent {
                        try db.execute(sql: "UPDATE calendar_change SET waits_for = ? WHERE id = ?", arguments: [parent, db.lastInsertedRowID])
                    } else { parent = db.lastInsertedRowID }
                }
            }
        }
    }

    private static func enqueue(_ c: CalendarChange, _ db: Database, _ inFlight: Int64?, _ move: Bool) throws {
        let enc = JSONEncoder()
        let before = String(decoding: try enc.encode(c.before), as: UTF8.self)
        let after = String(decoding: try enc.encode(c.after), as: UTF8.self)
        if let last = try Row.fetchOne(db, sql: "SELECT * FROM calendar_change WHERE href = ? ORDER BY id DESC LIMIT 1", arguments: [c.href]).flatMap(Self.change) {
            // A timed-out request may have committed. Keep its exact body for reconciliation.
            if !move, last.attempts == 0, last.id != inFlight, last.waitsFor == nil,
               try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM calendar_change WHERE waits_for = ?)", arguments: [last.id]) == false {
                if c.method == "DELETE", last.isNew {
                    try db.execute(sql: "DELETE FROM calendar_change WHERE id = ?", arguments: [last.id])
                    return
                }
                try db.execute(sql: """
                    UPDATE calendar_change SET method = ?, ics = ?, quiet = ?, after_json = ?, summary = ?, attempts = 0, next_at = NULL
                    WHERE id = ?
                    """, arguments: [c.method, c.ics, c.quiet, after, c.summary, last.id])
                return
            }
            // The earlier change is on the wire: this one waits for its ETag.
            try db.execute(sql: """
                INSERT INTO calendar_change (href, calendar_href, method, ics, if_match, is_new, quiet, before_json, after_json, summary, created_at)
                VALUES (?, ?, ?, ?, NULL, 0, ?, ?, ?, ?, ?)
                """, arguments: [c.href, c.calendar, c.method, c.ics, c.quiet, before, after, c.summary, Date().timeIntervalSince1970])
            return
        }
        try db.execute(sql: """
            INSERT INTO calendar_change (href, calendar_href, method, ics, if_match, is_new, quiet, before_json, after_json, summary, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [c.href, c.calendar, c.method, c.ics, c.ifMatch, c.isNew, c.quiet, before, after, c.summary, Date().timeIntervalSince1970])
    }

    /// The change was acknowledged: later changes to the event are made against `etag` (or as a fresh create after a DELETE).
    func calendarChangeLanded(_ c: CalendarChange, etag: String?) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE calendar_change SET waits_for = NULL WHERE waits_for = ?", arguments: [c.id])
            try db.execute(sql: "DELETE FROM calendar_change WHERE id = ?", arguments: [c.id])
            if c.method == "DELETE" {
                try db.execute(sql: "UPDATE calendar_change SET if_match = NULL, is_new = 1 WHERE href = ? AND id > ? AND method = 'PUT'",
                               arguments: [c.href, c.id])
                try db.execute(sql: "UPDATE calendar_change SET if_match = NULL, is_new = 0 WHERE href = ? AND id > ? AND method != 'PUT'",
                               arguments: [c.href, c.id])
            } else {
                try db.execute(sql: "UPDATE calendar_change SET if_match = ?, is_new = 0 WHERE href = ? AND id > ?", arguments: [etag, c.href, c.id])
            }
        }
    }

    /// Drops a change and every later one to the same event, which were made on top of it.
    func dropCalendarChanges(from c: CalendarChange) throws {
        try pool.write { db in
            try db.execute(sql: """
                DELETE FROM calendar_change WHERE waits_for IN
                (SELECT id FROM calendar_change WHERE href = ? AND id >= ?)
                """, arguments: [c.href, c.id])
            try db.execute(sql: "DELETE FROM calendar_change WHERE href = ? AND id >= ?", arguments: [c.href, c.id])
        }
    }

    func setCalendarChange(_ id: Int64, ifMatch: String) throws {
        try pool.write { db in try db.execute(sql: "UPDATE calendar_change SET if_match = ? WHERE id = ?", arguments: [ifMatch, id]) }
    }

    func deferCalendarChange(_ id: Int64, attempts: Int, until: Date) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE calendar_change SET attempts = ?, next_at = ? WHERE id = ?", arguments: [attempts, until.timeIntervalSince1970, id])
        }
    }

    private static func change(_ r: Row) -> CalendarChange? {
        let dec = JSONDecoder()
        guard let before = try? dec.decode(EventSnapshot.self, from: Data((r["before_json"] as String).utf8)),
              let after = try? dec.decode(EventSnapshot.self, from: Data((r["after_json"] as String).utf8)) else { return nil }
        return CalendarChange(id: r["id"], href: r["href"], calendar: r["calendar_href"], method: r["method"], ics: r["ics"], ifMatch: r["if_match"],
                              isNew: r["is_new"], quiet: r["quiet"], before: before, after: after, summary: r["summary"], attempts: r["attempts"],
                              nextAt: (r["next_at"] as Double?).map { Date(timeIntervalSince1970: $0) }, waitsFor: r["waits_for"])
    }
}

extension Database {
    func eventSnapshot(_ href: String) throws -> EventSnapshot? {
        guard let r = try Row.fetchOne(self, sql: "SELECT calendar_href, etag, ics FROM event WHERE href = ?", arguments: [href]) else { return nil }
        let occurrences = try Row.fetchAll(self, sql: "SELECT * FROM occurrence WHERE event_href = ? ORDER BY start", arguments: [href]).map { o in
            EventSnapshot.Occurrence(recurrenceId: o["recurrence_id"], uid: o["uid"], start: o["start"], end: o["end"], allDay: o["all_day"],
                                     summary: o["summary"], location: o["location"], status: o["status"], joinURL: o["join_url"], myPartstat: o["my_partstat"],
                                     people: o["people"])
        }
        return EventSnapshot(href: href, calendar: r["calendar_href"], etag: r["etag"], ics: r["ics"], occurrences: occurrences)
    }

    /// Puts a snapshot in the cache. One for a calendar no longer stored is skipped.
    func apply(_ s: EventSnapshot, me: Set<String>, zone: TimeZone) throws {
        guard let ics = s.ics else {
            try execute(sql: "DELETE FROM event WHERE href = ?", arguments: [s.href])
            return
        }
        guard try Bool.fetchOne(self, sql: "SELECT 1 FROM calendar WHERE href = ?", arguments: [s.calendar]) == true else { return }
        try storeEvent(PreparedEvent(DAVResource(href: s.href, etag: s.etag, data: nil), ics: ics, instances: nil, me: me, zone: zone), calendar: s.calendar)
        guard let list = s.occurrences else { return }
        try execute(sql: "DELETE FROM occurrence WHERE event_href = ?", arguments: [s.href])
        let own = ICal.events(ics, local: zone).first
        for o in list {
            try execute(sql: """
                INSERT OR REPLACE INTO occurrence (event_href, recurrence_id, calendar_href, uid, start, end, all_day, summary,
                    location, status, join_url, my_partstat, people, copy_of, detail) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [s.href, o.recurrenceId, s.calendar, o.uid, o.start, o.end, o.allDay, o.summary, o.location, o.status, o.joinURL,
                                 o.myPartstat, o.people, own?.copyOf, own?.detail ?? 0])
        }
    }
}

// MARK: - Reading and writing fields

extension ICalDoc.Prop {
    var line: ICal.Line { ICal.Line(name: name, params: params, value: value) }
}

enum EventText {
    /// The fields of one VEVENT.
    static func fields(_ c: ICalDoc.Component, zones: [String: CustomZone], local: TimeZone) -> EventFields? {
        guard let e = ICal.event(c.props.map(\.line), zones: zones, local: local) else { return nil }
        let valarms = c.children.filter { $0.name == "VALARM" }
        // No VALARM in the event means inherit the calendar/server default; an ACTION:NONE sentinel
        // (or non-display alarm list with no triggers) decodes as `[]` (explicitly no alert).
        let alerts: [TimeInterval]? = valarms.isEmpty ? nil : valarms.compactMap { a -> TimeInterval? in
            let action = a.first("ACTION")?.value.trimmingCharacters(in: .whitespaces).uppercased()
            guard action != "NONE" else { return nil }
            guard let t = a.first("TRIGGER")?.value else { return nil }
            if t == "PT0S" || t == "-PT0S" { return 0 }
            return t.hasPrefix("-") ? ICal.duration(String(t.dropFirst())) : nil
        }
        var exdates: Set<Date> = []
        for p in c.all("EXDATE") {
            for part in p.value.split(separator: ",") {
                let single = ICal.Line(name: "EXDATE", params: p.params, value: String(part).trimmingCharacters(in: .whitespaces))
                if let (d, _) = ICal.date(single, zones: zones, local: local) { exdates.insert(d) }
            }
        }
        return EventFields(summary: e.summary, start: e.start, end: e.end, allDay: e.allDay, timeZone: e.allDay ? nil : ICalWrite.zone(of: c.first("DTSTART")),
                           location: e.location, notes: e.description, url: c.first("URL")?.value,
                           guests: e.attendees.map { EventFields.Guest(email: $0.email, name: $0.name) }, recurrence: c.first("RRULE")?.value, alerts: alerts,
                           emailLink: emailLink(c), exdates: exdates.sorted())
    }

    /// The first `mid:` LINK's Message-ID, without angle brackets.
    static func emailLink(_ c: ICalDoc.Component) -> String? {
        c.all("LINK").lazy.compactMap { p -> String? in
            guard p.value.lowercased().hasPrefix("mid:") else { return nil }
            let id = String(p.value.dropFirst(4)).removingPercentEncoding ?? String(p.value.dropFirst(4))
            return id.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        }.first
    }

    /// Writes `f` into a VEVENT, changing only what differs from `old` (nil: a new event). A change to the time, rule,
    /// title, place or notes raises SEQUENCE, so guests' calendars take it (RFC 5546 section 2.1.4).
    static func write(_ f: EventFields, over old: EventFields?, into c: inout ICalDoc.Component, organizer: (name: String?, email: String)?,
                      isMaster: Bool, local: TimeZone, now: Date) {
        var significant = false
        if old?.summary != f.summary { c.setText("SUMMARY", f.summary); significant = true }
        if old?.location != f.location { c.setText("LOCATION", f.location); significant = true }
        if old?.notes != f.notes { c.setText("DESCRIPTION", f.notes); significant = true }
        if old?.url != f.url {
            if let u = f.url, !u.isEmpty { c.set("URL", u) } else { c.remove("URL") }
        }
        if old?.emailLink != f.emailLink {
            c.props.removeAll { $0.name == "LINK" && $0.value.lowercased().hasPrefix("mid:") }
            if let id = f.emailLink?.trimmingCharacters(in: CharacterSet(charactersIn: "<>")), !id.isEmpty {
                // RFC 2392: the addr-spec, with "%" and characters outside a URI percent-encoded.
                let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "%/?#"))
                c.props.append(ICalDoc.Prop("LINK", "mid:" + (id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id),
                                            params: ["LINKREL": "related", "VALUE": "URI"]))
            }
        }
        if old == nil || old!.start != f.start || old!.end != f.end || old!.allDay != f.allDay || old!.timeZone?.identifier != f.timeZone?.identifier {
            let zone = f.allDay ? nil : (f.timeZone ?? local)
            let start = ICalWrite.dateProp("DTSTART", f.start, allDay: f.allDay, zone: zone, local: local)
            let end = ICalWrite.dateProp("DTEND", f.end, allDay: f.allDay, zone: zone, local: local)
            c.set("DTSTART", start.value, params: start.params)
            c.remove("DURATION")
            c.set("DTEND", end.value, params: end.params)
            significant = true
        }
        if isMaster, old?.recurrence != f.recurrence {
            if let r = f.recurrence, !r.isEmpty { c.set("RRULE", r) } else { c.remove("RRULE"); c.remove("RDATE"); c.remove("EXDATE") }
            significant = true
        }
        if isMaster, (old?.exdates ?? []) != f.exdates {
            c.remove("EXDATE")
            for ex in f.exdates {
                c.props.append(EventText.instanceProp("EXDATE", ex, like: c.first("DTSTART"), local: local))
            }
            significant = true
        }
        if (old?.guests ?? []) != f.guests {
            let existing = Dictionary(c.all("ATTENDEE").map { (ICal.mailto($0.value).lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
            c.remove("ATTENDEE")
            for g in f.guests {
                if let kept = existing[g.email.lowercased()] { c.props.append(kept); continue }
                var params = ["ROLE": "REQ-PARTICIPANT", "PARTSTAT": "NEEDS-ACTION", "RSVP": "TRUE"]
                if let n = g.name, !n.isEmpty { params["CN"] = n }
                c.props.append(ICalDoc.Prop("ATTENDEE", "mailto:\(g.email)", params: params))
            }
            if !f.guests.isEmpty, c.first("ORGANIZER") == nil, let organizer {
                c.set("ORGANIZER", "mailto:\(organizer.email)", params: organizer.name.flatMap { $0.isEmpty ? nil : ["CN": $0] } ?? [:])
            }
        }
        if let alerts = f.alerts, old?.alerts != alerts {
            c.children.removeAll { $0.name == "VALARM" }
            if alerts.isEmpty {
                // Suppress the server's default fallback alert on timed events with an explicit ACTION:NONE VALARM.
                if !f.allDay {
                    c.children.append(ICalDoc.Component("VALARM", props: [
                        ICalDoc.Prop("ACTION", "NONE"),
                        ICalDoc.Prop("TRIGGER", "19760401T005545Z", params: ["VALUE": "DATE-TIME"]),
                    ]))
                }
            } else {
                for a in alerts {
                    let trigger = a <= 0 ? "PT0S" : "-PT\(Int(a / 60))M"
                    c.children.append(ICalDoc.Component("VALARM", props: [
                        ICalDoc.Prop("ACTION", "DISPLAY"), ICalDoc.Prop("DESCRIPTION", "Reminder"), ICalDoc.Prop("TRIGGER", trigger),
                    ]))
                }
            }
        }
        if old != nil, significant { c.set("SEQUENCE", "\((Int(c.first("SEQUENCE")?.value ?? "") ?? 0) + 1)") }
        c.set("DTSTAMP", ICalWrite.utc(now))
        if old != nil { c.set("LAST-MODIFIED", ICalWrite.utc(now)) }
    }

    /// A RECURRENCE-ID or EXDATE for `instant`, in the form of the series' DTSTART.
    static func instanceProp(_ name: String, _ instant: Date, like dtstart: ICalDoc.Prop?, local: TimeZone) -> ICalDoc.Prop {
        if dtstart?.params["VALUE"]?.uppercased() == "DATE" { return ICalDoc.Prop(name, ICalWrite.day(instant, local), params: ["VALUE": "DATE"]) }
        if let id = dtstart?.params["TZID"], let zone = ICal.timeZone(id) { return ICalDoc.Prop(name, ICalWrite.wall(instant, zone), params: ["TZID": id]) }
        return ICalDoc.Prop(name, ICalWrite.utc(instant))
    }

    /// The instant an occurrence's stored recurrence id names (the server's expansion writes it in UTC or as a DATE).
    static func instant(_ recurrenceId: String, local: TimeZone) -> Date? {
        guard !recurrenceId.isEmpty else { return nil }
        let line = ICal.Line(name: "RECURRENCE-ID", params: recurrenceId.count == 8 ? ["VALUE": "DATE"] : [:], value: recurrenceId)
        return ICal.date(line, local: local)?.0
    }

    /// Ends a series before `split`: UNTIL in place of COUNT, and no override at or after it.
    static func endSeries(_ doc: inout ICalDoc, master m: Int, before split: Date, zones: [String: CustomZone], local: TimeZone) {
        var c = doc.root.children[m]
        let parts = (c.first("RRULE")?.value ?? "").split(separator: ";").map(String.init).filter { !$0.hasPrefix("COUNT=") && !$0.hasPrefix("UNTIL=") }
        let until = c.first("DTSTART")?.params["VALUE"]?.uppercased() == "DATE"
            ? ICalWrite.day(split.addingTimeInterval(-86_400), local) : ICalWrite.utc(split.addingTimeInterval(-1))
        c.set("RRULE", (parts + ["UNTIL=\(until)"]).joined(separator: ";"))
        doc.root.children[m] = c
        let uid = c.first("UID")?.value
        doc.root.children.removeAll { o in
            guard o.name == "VEVENT", o.first("UID")?.value == uid, let rid = o.first("RECURRENCE-ID"),
                  let at = ICal.date(rid.line, zones: zones, local: local)?.0 else { return false }
            return at >= split
        }
    }

    /// The override VEVENT for an occurrence, made from the series when there is none.
    static func override(_ doc: inout ICalDoc, master m: Int, instant: Date, item: CalendarItem, zones: [String: CustomZone], local: TimeZone) -> Int {
        let master = doc.root.children[m]
        if let i = doc.root.children.firstIndex(where: { o in
            o.name == "VEVENT" && o.first("RECURRENCE-ID").flatMap { ICal.date($0.line, zones: zones, local: local)?.0 } == instant
        }) { return i }
        var o = master
        for n in ["RRULE", "RDATE", "EXDATE", "RECURRENCE-ID", "DURATION"] { o.remove(n) }
        let rid = instanceProp("RECURRENCE-ID", instant, like: master.first("DTSTART"), local: local)
        o.set("RECURRENCE-ID", rid.value, params: rid.params)
        let zone = item.allDay ? nil : (ICalWrite.zone(of: master.first("DTSTART")) ?? local)
        let s = ICalWrite.dateProp("DTSTART", item.start, allDay: item.allDay, zone: zone, local: local)
        let e = ICalWrite.dateProp("DTEND", item.end, allDay: item.allDay, zone: zone, local: local)
        o.set("DTSTART", s.value, params: s.params)
        o.set("DTEND", e.value, params: e.params)
        doc.root.children.insert(o, at: m + 1)
        return m + 1
    }

    /// Sets PARTSTAT on this account's ATTENDEE line.
    static func setPartstat(_ c: inout ICalDoc.Component, _ partstat: String, me: Set<String>) -> Bool {
        var found = false
        for i in c.props.indices where c.props[i].name == "ATTENDEE" && me.contains(ICal.mailto(c.props[i].value).lowercased()) {
            c.props[i].params["PARTSTAT"] = partstat
            c.props[i].params["RSVP"] = nil
            c.props[i].raw = nil
            found = true
        }
        return found
    }
}

// MARK: - The account's write API

extension AccountContext {
    /// This account's addresses, from the store alone, so a change shows at once offline.
    nonisolated func localCalendarMe() -> Set<String> {
        Set(((try? mail.read { try String.fetchAll($0, sql: "SELECT email FROM identity") }) ?? []).map { $0.lowercased() })
    }

    /// Explicit destinations (including edits and moves) always take precedence over the account default.
    func writableCalendar(_ href: String?) throws -> String {
        guard !isMailOnly else { throw CalendarWriteError.noCalendar }
        let all = try mail.read { try $0.calendars() }
        if let href {
            guard let c = all.first(where: { $0.href == href }) else { throw CalendarWriteError.noCalendar }
            guard !c.readOnly else { throw CalendarWriteError.readOnly }
            return c.href
        }
        guard let c = calendarSettings().defaultCalendar(in: all) else { throw CalendarWriteError.noCalendar }
        return c.href
    }

    /// The fields of the event an occurrence belongs to: its override's, or the series' with this occurrence's times.
    public func eventFields(_ item: CalendarItem) throws -> EventFields {
        let (snap, doc, zones) = try loadEvent(item.eventHref, writable: false)
        let local = TimeZone.current
        guard let m = doc.masterIndex else { throw CalendarWriteError.unreadable }
        if let at = EventText.instant(item.recurrenceId, local: local),
           let o = doc.events.first(where: { $0.first("RECURRENCE-ID").flatMap { ICal.date($0.line, zones: zones, local: local)?.0 } == at }),
           let f = EventText.fields(o, zones: zones, local: local) {
            return f
        }
        guard var f = EventText.fields(doc.root.children[m], zones: zones, local: local) else { throw CalendarWriteError.unreadable }
        if Database.isRecurring(snap.ics ?? "") {
            f.start = item.start
            f.end = item.end
        }
        return f
    }

    func loadEvent(_ href: String, writable: Bool = true) throws -> (EventSnapshot, ICalDoc, [String: CustomZone]) {
        guard let snap = try mail.read({ try $0.eventSnapshot(href) }), let ics = snap.ics else { throw CalendarWriteError.notFound }
        if writable { _ = try writableCalendar(snap.calendar) }
        guard let doc = ICalDoc.parse(ics) else { throw CalendarWriteError.unreadable }
        return (snap, doc, ICal.customZones(ICal.lines(ics)))
    }

    /// A new event on `calendar` or the account default. Returns its href.
    @discardableResult
    public func createEvent(_ f: EventFields, calendar: String? = nil, notify: Bool = true, now: Date = Date()) throws -> String {
        let change = try newChange(f, calendar: writableCalendar(calendar), notify: notify, now: now)
        try queue([change])
        return change.href
    }

    /// Import reviewed copies as one local change and one Undo. Never replay the source's UID or invitees.
    /// When `useDefaultAlert` is true (default), timed events inherit the calendar/user default alert (`alerts = nil`)
    /// rather than stamping `ACTION:NONE`.
    public func importEvents(_ events: [EventFields], calendar: String, useDefaultAlert: Bool = true) throws {
        guard !events.isEmpty else { throw ICalImport.Failure.noEvents }
        guard events.count <= ICalImport.maxEvents else { throw ICalImport.Failure.tooMany }
        let cal = try writableCalendar(calendar), now = Date()
        let changes = try events.map { event in
            var copy = event
            copy.guests = []
            copy.alerts = useDefaultAlert ? nil : []
            copy.emailLink = nil
            return try newChange(copy, calendar: cal, notify: false, now: now)
        }
        try queue(changes)
    }

    private func newChange(_ f: EventFields, calendar cal: String, notify: Bool, now: Date) throws -> CalendarChange {
        let uid = UUID().uuidString
        let href = CalDAVClient.canonical(cal + (cal.hasSuffix("/") ? "" : "/") + uid + ".ics")
        let ics = try newEventText(f, uid: uid, now: now)
        return CalendarChange(id: 0, href: href, calendar: cal, method: "PUT", ics: ics, ifMatch: nil, isNew: true, quiet: !notify,
                              before: EventSnapshot(href: href, calendar: cal), after: EventSnapshot(href: href, calendar: cal, ics: ics),
                              summary: f.summary, attempts: 0, nextAt: nil)
    }

    func newEventText(_ f: EventFields, uid: String, now: Date, base: ICalDoc.Component? = nil) throws -> String {
        var doc = ICalDoc(root: ICalDoc.Component("VCALENDAR", props: [ICalDoc.Prop("VERSION", "2.0"), ICalDoc.Prop("PRODID", "-//courier//EN")]))
        var e = base ?? ICalDoc.Component("VEVENT")
        e.set("UID", uid)
        let organizer = f.guests.isEmpty ? nil : try mail.read { try Row.fetchOne($0, sql: "SELECT name, email FROM identity ORDER BY rowid LIMIT 1") }
            .map { (name: $0["name"] as String?, email: $0["email"] as String) }
        EventText.write(f, over: base == nil ? nil : EventText.fields(e, zones: [:], local: .current), into: &e, organizer: organizer,
                        isMaster: true, local: .current, now: now)
        doc.root.children.append(e)
        ICalWrite.addZones(&doc, around: f.start)
        return doc.serialized()
    }

    /// Changes an event, or the occurrences `scope` names. Times are the occurrence's: a change to the whole series moves
    /// every occurrence by as much as this one moved. `notify` false is "Don't send": guests are told nothing.
    /// `moveTo`, another calendar of the account: the whole event moves there with the change applied to all of it,
    /// whatever `scope` says, as one change with one Undo.
    public func updateEvent(_ item: CalendarItem, scope: EventScope = .all, to f: EventFields, notify: Bool = true, moveTo: String? = nil,
                            now: Date = Date()) throws {
        let (snap, original, zones) = try loadEvent(item.eventHref)
        let target = try moveTo.map { try writableCalendar($0) }.flatMap { $0 == snap.calendar ? nil : $0 }
        // A calendar move takes the whole event, series included: the change applies to all of it, as one change set
        // with one Undo (the editors don't ask which occurrences when the calendar changed).
        let asked = target == nil ? scope : .all
        let local = TimeZone.current
        guard let m = original.masterIndex, let ics = snap.ics else { throw CalendarWriteError.unreadable }
        let recurring = Database.isRecurring(ics)
        var doc = original
        let occurrences = snap.occurrences ?? []
        let old = try eventFields(item)
        let delta = f.start.timeIntervalSince(item.start), length = f.end.timeIntervalSince(f.start)
        func moved(_ o: EventSnapshot.Occurrence) -> EventSnapshot.Occurrence {
            var o = o
            o.start += delta
            o.end = o.start + length
            o.allDay = f.allDay
            if old.summary != f.summary { o.summary = f.summary }
            if old.location != f.location { o.location = f.location }
            return o
        }
        let scope = recurring ? asked : .all
        let instant = EventText.instant(item.recurrenceId, local: local) ?? item.start
        if scope == .following, !occurrences.contains(where: { $0.start < instant.timeIntervalSince1970 }) {
            return try updateEvent(item, scope: .all, to: f, notify: notify, now: now)
        }
        let organizer = f.guests.isEmpty ? nil : try mail.read { try Row.fetchOne($0, sql: "SELECT name, email FROM identity ORDER BY rowid LIMIT 1") }
            .map { (name: $0["name"] as String?, email: $0["email"] as String) }
        switch scope {
        case .all:
            guard var masterOld = EventText.fields(doc.root.children[m], zones: zones, local: local) else { throw CalendarWriteError.unreadable }
            var nf = f
            if recurring {
                nf.start = masterOld.start.addingTimeInterval(delta)
                nf.end = nf.start.addingTimeInterval(length)
            } else {
                masterOld.start = old.start
                masterOld.end = old.end
            }
            EventText.write(nf, over: masterOld, into: &doc.root.children[m], organizer: organizer, isMaster: true, local: local, now: now)
            ICalWrite.addZones(&doc, around: nf.start)
            let body = doc.serialized()
            if let target {
                try queue(moveChanges(snap, body, recurring ? occurrences.map(moved) : nil, to: target, summary: f.summary, quiet: !notify))
            } else {
                try queue([put(snap, body, recurring ? occurrences.map(moved) : nil, summary: f.summary, quiet: !notify)])
            }
        case .this:
            let i = EventText.override(&doc, master: m, instant: instant, item: item, zones: zones, local: local)
            EventText.write(f, over: old, into: &doc.root.children[i], organizer: organizer, isMaster: false, local: local, now: now)
            ICalWrite.addZones(&doc, around: f.start)
            let list = occurrences.map { $0.recurrenceId == item.recurrenceId ? moved($0) : $0 }
            try queue([put(snap, doc.serialized(), list, summary: f.summary, quiet: !notify)])
        case .following:
            var series = doc.root.children[m]
            EventText.endSeries(&doc, master: m, before: instant, zones: zones, local: local)
            let kept = occurrences.filter { $0.start < instant.timeIntervalSince1970 }
            // The new series starts at this occurrence, with what was left of a COUNT.
            if let rule = series.first("RRULE")?.value {
                var parts = rule.split(separator: ";").map(String.init)
                if let i = parts.firstIndex(where: { $0.hasPrefix("COUNT=") }), let n = Int(parts[i].dropFirst(6)) {
                    parts[i] = "COUNT=\(max(1, n - kept.count))"
                }
                series.set("RRULE", parts.joined(separator: ";"))
            }
            for n in ["EXDATE", "RDATE"] { series.remove(n) }
            series.remove("SEQUENCE")
            var nf = f
            nf.recurrence = f.recurrence == old.recurrence ? series.first("RRULE")?.value : f.recurrence
            let base = EventText.fields(series, zones: zones, local: local).map { b -> ICalDoc.Component in
                var c = series
                // Its own start is this occurrence, so `write` sees the edit against it.
                let zone = b.allDay ? nil : (b.timeZone ?? local)
                let s = ICalWrite.dateProp("DTSTART", item.start, allDay: item.allDay, zone: zone, local: local)
                let e = ICalWrite.dateProp("DTEND", item.end, allDay: item.allDay, zone: zone, local: local)
                c.set("DTSTART", s.value, params: s.params)
                c.remove("DURATION")
                c.set("DTEND", e.value, params: e.params)
                return c
            } ?? series
            let uid = UUID().uuidString
            let href = CalDAVClient.canonical(snap.calendar + (snap.calendar.hasSuffix("/") ? "" : "/") + uid + ".ics")
            let newText = try newEventText(nf, uid: uid, now: now, base: base)
            let newOccurrences = occurrences.filter { $0.start >= instant.timeIntervalSince1970 }.map { o -> EventSnapshot.Occurrence in
                var n = moved(o)
                n.uid = uid
                n.recurrenceId = ICalWrite.utc(Date(timeIntervalSince1970: n.start))
                return n
            }
            try queue([
                put(snap, doc.serialized(), kept, summary: f.summary, quiet: !notify),
                CalendarChange(id: 0, href: href, calendar: snap.calendar, method: "PUT", ics: newText, ifMatch: nil, isNew: true, quiet: !notify,
                               before: EventSnapshot(href: href, calendar: snap.calendar),
                               after: EventSnapshot(href: href, calendar: snap.calendar, ics: newText, occurrences: newOccurrences),
                               summary: f.summary, attempts: 0, nextAt: nil),
            ])
        }
    }

    /// Moves a whole event to another calendar of the account, as it is.
    public func moveEvent(_ href: String, to calendar: String) throws {
        let (snap, _, _) = try loadEvent(href)
        let target = try writableCalendar(calendar)
        guard target != snap.calendar, let ics = snap.ics else { return }
        try queue(moveChanges(snap, ics, Database.isRecurring(ics) ? snap.occurrences : nil, to: target,
                              summary: snap.occurrences?.first?.summary ?? "", quiet: true))
    }

    /// A move between calendars: the event is put in the new one first, under its own UID, then taken out of the old
    /// one, so a failure between the two leaves it in both, never in neither. Guests hear nothing of the move itself:
    /// the delete is always quiet, and the copy is quiet unless what it changed is to be sent.
    private func moveChanges(_ snap: EventSnapshot, _ ics: String, _ occurrences: [EventSnapshot.Occurrence]?, to target: String,
                             summary: String, quiet: Bool) -> [CalendarChange] {
        let name = snap.href.split(separator: "/").last.map(String.init) ?? (UUID().uuidString + ".ics")
        let href = CalDAVClient.canonical(target + (target.hasSuffix("/") ? "" : "/") + name)
        return [
            CalendarChange(id: 0, href: href, calendar: target, method: "PUT", ics: ics, ifMatch: nil, isNew: true, quiet: quiet,
                           before: EventSnapshot(href: href, calendar: target),
                           after: EventSnapshot(href: href, calendar: target, ics: ics, occurrences: occurrences),
                           summary: summary, attempts: 0, nextAt: nil),
            CalendarChange(id: 0, href: snap.href, calendar: snap.calendar, method: "DELETE", ics: nil, ifMatch: snap.etag, isNew: false,
                           quiet: true, before: snap, after: EventSnapshot(href: snap.href, calendar: snap.calendar),
                           summary: summary, attempts: 0, nextAt: nil),
        ]
    }

    /// Deletes an event, or the occurrences `scope` names. `notify` false is "Don't send": no cancel or decline goes out.
    public func deleteEvent(_ item: CalendarItem, scope: EventScope = .all, notify: Bool = true, now: Date = Date()) throws {
        let (snap, original, zones) = try loadEvent(item.eventHref)
        let local = TimeZone.current
        guard let m = original.masterIndex, let ics = snap.ics else { throw CalendarWriteError.unreadable }
        let recurring = Database.isRecurring(ics)
        let occurrences = snap.occurrences ?? []
        let instant = EventText.instant(item.recurrenceId, local: local) ?? item.start
        var scope = recurring ? scope : .all
        if scope == .following, !occurrences.contains(where: { $0.start < instant.timeIntervalSince1970 }) { scope = .all }
        var doc = original
        switch scope {
        case .all:
            try queue([CalendarChange(id: 0, href: snap.href, calendar: snap.calendar, method: "DELETE", ics: nil, ifMatch: snap.etag, isNew: false,
                                      quiet: !notify, before: snap, after: EventSnapshot(href: snap.href, calendar: snap.calendar),
                                      summary: item.summary, attempts: 0, nextAt: nil)])
        case .this:
            let ex = EventText.instanceProp("EXDATE", instant, like: doc.root.children[m].first("DTSTART"), local: local)
            doc.root.children[m].props.append(ex)
            doc.root.children[m].set("DTSTAMP", ICalWrite.utc(now))
            doc.root.children.removeAll { o in
                o.name == "VEVENT" && o.first("RECURRENCE-ID").flatMap { ICal.date($0.line, zones: zones, local: local)?.0 } == instant
            }
            try queue([put(snap, doc.serialized(), occurrences.filter { $0.recurrenceId != item.recurrenceId }, summary: item.summary, quiet: !notify)])
        case .following:
            EventText.endSeries(&doc, master: m, before: instant, zones: zones, local: local)
            doc.root.children[m].set("DTSTAMP", ICalWrite.utc(now))
            try queue([put(snap, doc.serialized(), occurrences.filter { $0.start < instant.timeIntervalSince1970 }, summary: item.summary, quiet: !notify)])
        }
    }

    /// Answers an invitation: Yes (ACCEPTED), Maybe (TENTATIVE) or No (DECLINED). The server sends the REPLY.
    /// For recurring events with `scope == .following`, RFC 5545 attendees do not own the organizer's `RRULE` and
    /// must not mutate past occurrences or split the UID; instead, overrides are updated/materialized for occurrences
    /// at or after `item.start` (falling back to `.all` only when no earlier occurrence exists).
    public func respond(_ item: CalendarItem, scope: EventScope = .all, partstat: String, now: Date = Date()) throws {
        let (snap, original, zones) = try loadEvent(item.eventHref)
        let local = TimeZone.current
        guard let m = original.masterIndex, let ics = snap.ics else { throw CalendarWriteError.unreadable }
        let me = localCalendarMe()
        var doc = original
        let recurring = Database.isRecurring(ics)
        let occurrences = snap.occurrences ?? []
        let instant = EventText.instant(item.recurrenceId, local: local) ?? item.start
        var effectiveScope: EventScope = recurring ? scope : .all
        if effectiveScope == .following, !occurrences.contains(where: { $0.start < instant.timeIntervalSince1970 }) {
            effectiveScope = .all
        }

        var found = false
        switch effectiveScope {
        case .this:
            let i = EventText.override(&doc, master: m, instant: instant, item: item, zones: zones, local: local)
            found = EventText.setPartstat(&doc.root.children[i], partstat, me: me)
            doc.root.children[i].set("DTSTAMP", ICalWrite.utc(now))
        case .following:
            // Update existing overrides at or after `instant`, leaving the master and earlier overrides intact.
            var handled = Set<Date>()
            for i in doc.root.children.indices where doc.root.children[i].name == "VEVENT" {
                guard let rid = doc.root.children[i].first("RECURRENCE-ID"),
                      let at = ICal.date(rid.line, zones: zones, local: local)?.0,
                      at >= instant else { continue }
                handled.insert(at)
                if EventText.setPartstat(&doc.root.children[i], partstat, me: me) {
                    found = true
                    doc.root.children[i].set("DTSTAMP", ICalWrite.utc(now))
                }
            }
            // Materialize overrides for remaining known occurrences at or after `instant`.
            let followingOccurrences = occurrences.filter { $0.start >= instant.timeIntervalSince1970 }
            let targets: [(instant: Date, item: CalendarItem)] = followingOccurrences.isEmpty
                ? [(instant, item)]
                : followingOccurrences.map { o in
                    let at = EventText.instant(o.recurrenceId, local: local) ?? Date(timeIntervalSince1970: o.start)
                    let occItem = CalendarItem(
                        eventHref: item.eventHref, recurrenceId: o.recurrenceId, calendarHref: item.calendarHref,
                        calendarName: item.calendarName, color: item.color, uid: o.uid,
                        start: Date(timeIntervalSince1970: o.start), end: Date(timeIntervalSince1970: o.end),
                        allDay: o.allDay, summary: o.summary, location: o.location, status: o.status,
                        joinURL: o.joinURL.flatMap(URL.init(string:)), myPartstat: o.myPartstat)
                    return (at, occItem)
                }
            for target in targets where !handled.contains(target.instant) {
                handled.insert(target.instant)
                let i = EventText.override(&doc, master: m, instant: target.instant, item: target.item, zones: zones, local: local)
                if EventText.setPartstat(&doc.root.children[i], partstat, me: me) {
                    found = true
                    doc.root.children[i].set("DTSTAMP", ICalWrite.utc(now))
                }
            }
        case .all:
            for i in doc.root.children.indices where doc.root.children[i].name == "VEVENT" {
                if EventText.setPartstat(&doc.root.children[i], partstat, me: me) {
                    found = true
                    doc.root.children[i].set("DTSTAMP", ICalWrite.utc(now))
                }
            }
        }
        guard found else { throw CalendarWriteError.notFound }
        let list = occurrences.map { o -> EventSnapshot.Occurrence in
            var o = o
            switch effectiveScope {
            case .all: o.myPartstat = partstat
            case .this: if o.recurrenceId == item.recurrenceId { o.myPartstat = partstat }
            case .following: if o.start >= instant.timeIntervalSince1970 { o.myPartstat = partstat }
            }
            return o
        }
        try queue([put(snap, doc.serialized(), list, summary: item.summary)])
    }

    private func put(_ snap: EventSnapshot, _ ics: String, _ occurrences: [EventSnapshot.Occurrence]?, summary: String, quiet: Bool = false) -> CalendarChange {
        // The cache keeps the ETag the change was made against, so a sync meanwhile still sees the event as unchanged.
        CalendarChange(id: 0, href: snap.href, calendar: snap.calendar, method: "PUT", ics: ics, ifMatch: snap.etag, isNew: false, quiet: quiet,
                       before: snap, after: EventSnapshot(href: snap.href, calendar: snap.calendar, etag: snap.etag, ics: ics, occurrences: occurrences),
                       summary: summary, attempts: 0, nextAt: nil)
    }

    /// Records changes, shows them at once, and starts a sync to send them.
    func queue(_ changes: [CalendarChange], undoable: Bool = true) throws {
        if !isSample { try work.enqueue(changes, notMerging: calendarInFlight) }
        if undoable { lastCalendarUndo = CalendarUndo(steps: changes.map { ($0.before, $0.summary, $0.quiet) }, at: Date()) }
        let me = localCalendarMe()
        try mail.write { db in for c in changes { try db.apply(c.after, me: me, zone: .current) } }
        emit(.calendarChanged)
        requestSync()
    }

    /// Lays every waiting change over the cache again, after a sync stored the server's copy.
    func reapplyCalendarChanges(zone: TimeZone) throws {
        let changes = try work.calendarChanges()
        guard !changes.isEmpty else { return }
        let me = localCalendarMe()
        try mail.write { db in for c in changes { try db.apply(c.after, me: me, zone: zone) } }
    }

    // MARK: Sending

    /// Sends waiting calendar changes in order (design.md "Calendar writes"). A change with no answer stays for the next
    /// run; preconditions make sending it again safe.
    func flushCalendarChanges(now: Date = Date()) async throws {
        guard !calendarFlushing, !calendarUnsupported else { return }
        calendarFlushing = true
        defer { calendarFlushing = false }
        let ids = try work.calendarChanges().map(\.id)
        guard !ids.isEmpty else { return }
        let dav = calendarClient()
        var waiting = Set<String>()
        var wake: Date?
        defer { if let wake { scheduleCalendarRetry(at: wake) } }
        for id in ids {
            guard var c = try work.calendarChange(id), !waiting.contains(c.href) else { continue }
            if c.waitsFor != nil { waiting.insert(c.href); continue }
            if let at = c.nextAt, at > now {
                waiting.insert(c.href)
                wake = min(wake ?? at, at)
                continue
            }
            calendarInFlight = c.id
            defer { calendarInFlight = nil }
            if !c.isNew, c.ifMatch == nil {
                // The change before it landed but its ETag wasn't read: read it now.
                guard let etag = try await refetchEvent(c.calendar, c.href) else { waiting.insert(c.href); continue }
                try work.setCalendarChange(c.id, ifMatch: etag)
                c.ifMatch = etag
            }
            // Mark the attempt before I/O so even a relaunch cannot fold an edit into an unconfirmed write.
            let retryAt = now.addingTimeInterval(min(5 * pow(2, Double(min(c.attempts, 6))), 300))
            try work.deferCalendarChange(c.id, attempts: min(c.attempts, 6) + 1, until: retryAt)
            var retry = true
            defer {
                if retry {
                    waiting.insert(c.href)
                    wake = min(wake ?? retryAt, retryAt)
                }
            }
            let status: Int, etag: String?
            if c.method == "DELETE" {
                status = try await dav.delete(c.href, ifMatch: c.ifMatch, quiet: c.quiet)
                etag = nil
            } else {
                (status, etag) = try await dav.put(c.href, ics: c.ics ?? "", ifMatch: c.isNew ? nil : c.ifMatch, quiet: c.quiet)
            }
            switch status {
            case 200..<300:
                try await landed(c, etag: etag)
            case 404 where c.method == "DELETE":
                try await landed(c, etag: nil)
            case 404, 412:
                // The original create or update may have landed before a timeout.
                let result = try await dav.multiget(c.calendar, hrefs: [c.href], expand: nil)
                if result.failed.contains(where: { CalDAVClient.same($0, c.href) }) { continue }
                let remote = result.resources.first { CalDAVClient.same($0.href, c.href) }
                if status == 412, let data = remote?.data, let sent = c.ics, ICalDoc.matchesPut(sent, stored: data) {
                    c.after.ics = data
                    try await landed(c, etag: remote?.etag)
                } else if c.isNew {
                    try undo(c)
                    _ = try await storeRefetchedEvent(c.calendar, c.href, result)
                } else {
                    // A different remote edit wins. Never overwrite it using a newer ETag.
                    _ = try await storeRefetchedEvent(c.calendar, c.href, result)
                    try work.dropCalendarChanges(from: c)
                    emit(.calendarChangeUndone("“\(c.summary)” changed elsewhere"))
                }
            case 408, 425, 429, 500...:
                continue
            default:
                try undo(c)
            }
            retry = false
        }
    }

    private func landed(_ c: CalendarChange, etag: String?) async throws {
        var tag = etag
        if c.method == "DELETE" {
            try mail.write { db in try db.apply(c.after, me: [], zone: .current) }
        } else if etag == nil || Database.isRecurring(c.ics ?? "") {
            // No ETag: the server changed what was sent. A series: the server expands it. Either way, read it back.
            tag = (try? await refetchEvent(c.calendar, c.href)) ?? nil
        } else {
            var after = c.after
            after.etag = etag
            let me = localCalendarMe()
            try mail.write { db in try db.apply(after, me: me, zone: .current) }
        }
        try work.calendarChangeLanded(c, etag: tag)
        try reapplyCalendarChanges(zone: .current)
        emit(.calendarChanged)
    }

    /// A refusal: the event goes back to how it was before this change, and later changes made on top of it go too.
    private func undo(_ c: CalendarChange) throws {
        let blocked = try work.calendarChanges().filter { $0.waitsFor == c.id }
        if !blocked.isEmpty { lastCalendarUndo = nil }
        try work.dropCalendarChanges(from: c)
        let me = localCalendarMe()
        try mail.write { db in
            for change in blocked { try db.apply(change.before, me: me, zone: .current) }
            try db.apply(c.before, me: me, zone: .current)
        }
        try reapplyCalendarChanges(zone: .current)
        emit(.calendarChangeUndone("Couldn’t save “\(c.summary)”"))
        emit(.calendarChanged)
    }

    private func scheduleCalendarRetry(at: Date) {
        calendarRetryTask?.cancel()
        calendarRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, at.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            await self?.requestSync()
        }
    }

    /// Reads one event back from the server and stores it, expanded when it recurs. Returns its ETag; nil when it is
    /// gone or wasn't answered.
    func refetchEvent(_ calendar: String, _ href: String) async throws -> String? {
        guard !isMailOnly else { throw CalDAVClient.Failure.unsupported }
        let raw = try await calendarClient().multiget(calendar, hrefs: [href], expand: nil)
        return try await storeRefetchedEvent(calendar, href, raw)
    }

    private func storeRefetchedEvent(_ calendar: String, _ href: String, _ raw: CalDAVClient.Fetched) async throws -> String? {
        let zone = TimeZone.current
        if raw.gone.contains(where: { CalDAVClient.same($0, href) }) {
            try mail.write { db in try db.execute(sql: "DELETE FROM event WHERE href = ?", arguments: [href]) }
            return nil
        }
        guard let r = raw.resources.first(where: { CalDAVClient.same($0.href, href) }), let data = r.data else { return nil }
        var instances: [ICalEvent]?
        if Database.isRecurring(data) {
            let (x, _) = try await expandEach(calendarClient(), calendar, [r.href], Self.calendarWindow())
            if let d = x.resources.first?.data { instances = ICal.events(d, local: zone) }
        }
        let p = PreparedEvent(r, ics: data, instances: instances, me: localCalendarMe(), zone: zone)
        try mail.write { db in try db.storeEvent(p, calendar: calendar) }
        return r.etag
    }
}

extension EventSnapshot {
    init(href: String, calendar: String, etag: String? = nil, ics: String? = nil) {
        self.init(href: href, calendar: calendar, etag: etag, ics: ics, occurrences: nil)
    }
}

extension EventFields {
    /// A quick add line's event, ready for `createEvent`. nil while the line has a problem, no time, or a guest to pick.
    /// Meeting links are written to `location` (compatible with Google Calendar and other CalDAV clients).
    public init?(_ r: QuickAdd.Result, videoLink: String? = nil) {
        guard r.problem == nil, let start = r.start, let end = r.end, !r.guests.contains(where: \.isAmbiguous) else { return nil }
        let alert = r.alert ?? (r.isAllDay ? nil : r.defaultAlert)
        var location = r.place
        if let extra = videoLink, !extra.isEmpty, r.video != nil {
            if let existing = location, !existing.isEmpty {
                if !existing.contains(extra) { location = "\(existing) · \(extra)" }
            } else {
                location = extra
            }
        }
        self.init(summary: r.title, start: start, end: end, allDay: r.isAllDay, timeZone: r.timeZone, location: location,
                  url: nil,
                  guests: r.guests.compactMap { g in g.chosen.map { Guest(email: $0.email, name: $0.name) } },
                  recurrence: r.recurrence, alerts: alert.map { [$0] })
    }
}
