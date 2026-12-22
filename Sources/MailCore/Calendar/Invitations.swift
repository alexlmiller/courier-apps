import Foundation
import GRDB

/// An invitation in the thread (design.md "Invitations"): the stored event an email's calendar part names, read from
/// the local store only. The email names it through the server's `Email.calendarEvent`; without that fact, no card.
public struct Invitation: Sendable, Hashable {
    public var emailId: String
    /// `REQUEST`, `CANCEL`, `REPLY`, …, as the server read it.
    public var method: String
    /// The occurrence shown: the next one, else the last. Nil when no stored event has the UID.
    public var item: CalendarItem?
    /// Timed events of the user's that overlap it.
    public var conflicts: [CalendarItem]
    /// Organizer first, then the guests, with the user as nil.
    public var people: [String?]
    /// The user's answer, when the user is a guest.
    public var myAnswer: String?
    /// The organizer's name or address, when it isn't the user.
    public var from: String?
    /// The calendar can be written: answers are offered.
    public var writable: Bool

    /// Yes, Maybe and No are offered: the user is a guest on a writable calendar and the event still stands.
    public var answerable: Bool {
        writable && myAnswer != nil && item.map { !$0.cancelled } == true && method != "CANCEL"
    }
}

/// The email an event links to, for its details: "Re: Northwind intro and deck · Maya Chen · Dec 3".
public struct LinkedEmail: Sendable, Hashable {
    public var emailId: String
    public var threadId: String
    public var subject: String
    public var from: String?
    public var date: Date
}

extension MailStore {
    static func registerInvitations(_ m: inout DatabaseMigrator) {
        m.registerMigration("v20") { db in
            // The server's `Email.calendarEvent`: which event an invitation email is about.
            try db.execute(sql: """
                ALTER TABLE email ADD COLUMN calendar_uid TEXT;
                ALTER TABLE email ADD COLUMN calendar_method TEXT;
                CREATE INDEX email_calendar_uid ON email (calendar_uid) WHERE calendar_uid IS NOT NULL;
                """)
        }
    }
}

extension Database {
    /// Stores the server's `calendarEvent` fact. Null means "not yet", so it never clears one.
    func noteCalendarEvent(_ e: EmailDTO) throws {
        guard let fact = e.calendarEvent, let uid = fact.uid else { return }
        try cachedStatement(sql: "UPDATE email SET calendar_uid = ?, calendar_method = ? WHERE id = ?")
            .execute(arguments: [uid, fact.method?.uppercased(), e.id])
    }

    /// The invitations among these emails, keyed by email id. `me`: this account's addresses, lowercased.
    /// `hidden`: calendar hrefs excluded from selection and conflict checks; sync-rule `copyOf` mirrors are deduplicated.
    public func invitations(_ emailIds: [String], me: Set<String>, hidden: Set<String> = [], now: Date = Date()) throws -> [String: Invitation] {
        guard !emailIds.isEmpty else { return [:] }
        let cals = try calendars()
        let rows = try Row.fetchAll(self, sql: """
            SELECT id, calendar_uid, calendar_method FROM email
            WHERE calendar_uid IS NOT NULL AND id IN (\(emailIds.map { _ in "?" }.joined(separator: ",")))
            """, arguments: StatementArguments(emailIds))
        var out: [String: Invitation] = [:]
        for r in rows {
            let id: String = r["id"], uid: String = r["calendar_uid"]
            let all = try occurrences(uid: uid, calendars: cals, hidden: hidden)
            let item = all.first { $0.end > now } ?? all.last
            var inv = Invitation(emailId: id, method: (r["calendar_method"] as String?) ?? "REQUEST", item: item, conflicts: [], people: [],
                                 myAnswer: item?.myPartstat, from: nil, writable: false)
            if let item {
                if !item.allDay {
                    let around = CalendarGrid.merge(try occurrences(from: item.start, to: item.end), calendars: cals, hidden: hidden).map(\.item)
                    inv.conflicts = around.filter { (o: CalendarItem) -> Bool in
                        let same = o.uid == uid || o.copyOf == uid || (item.copyOf != nil && (o.uid == item.copyOf || o.copyOf == item.copyOf))
                        let other = !same && !o.allDay && !o.declined && !o.cancelled
                        return other && o.start < item.end && o.end > item.start
                    }
                }
                inv.writable = try Bool.fetchOne(self, sql: "SELECT read_only = 0 FROM calendar WHERE href = ?", arguments: [item.calendarHref]) ?? false
                if let ics = try String.fetchOne(self, sql: "SELECT ics FROM event WHERE href = ?", arguments: [item.eventHref]),
                   let e = ICal.events(ics).first(where: { $0.recurrenceId == nil }) ?? ICal.events(ics).first {
                    let organizer = e.organizer?.lowercased()
                    func name(_ email: String) -> String? {
                        me.contains(email.lowercased()) ? nil : e.attendees.first { $0.email.lowercased() == email.lowercased() }?.name ?? email
                    }
                    if let organizer { inv.people.append(name(organizer)); inv.from = name(organizer) }
                    for a in e.attendees where a.email.lowercased() != organizer { inv.people.append(name(a.email)) }
                }
            }
            out[id] = inv
        }
        return out
    }

    /// The stored email with this Message-ID (an event's `mid:` LINK), with or without angle brackets.
    public func email(messageId: String) throws -> LinkedEmail? {
        let bare = messageId.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        guard !bare.isEmpty, let r = try Row.fetchOne(self, sql: """
            SELECT id, thread_id, subject, from_name, from_email, received_at FROM email WHERE message_id IN (?, ?) LIMIT 1
            """, arguments: [bare, "<\(bare)>"]) else { return nil }
        return LinkedEmail(emailId: r["id"], threadId: r["thread_id"], subject: r["subject"],
                           from: (r["from_name"] as String?) ?? r["from_email"], date: Date(timeIntervalSince1970: r["received_at"]))
    }

    /// Every stored occurrence of one UID (including sync-rule copies), deduplicated with hidden calendars respected.
    func occurrences(uid: String, calendars cals: [CalendarInfo]? = nil, hidden: Set<String> = []) throws -> [CalendarItem] {
        let cals = try cals ?? calendars()
        let raw = try Row.fetchAll(self, sql: """
            SELECT o.*, c.name AS calendar_name, c.color, e.working_location
            FROM occurrence o
            JOIN calendar c ON c.href = o.calendar_href
            JOIN event e ON e.href = o.event_href
            WHERE o.uid = ? OR o.copy_of = ?
            ORDER BY o.start, c.read_only, c.position
            """, arguments: [uid, uid]).map { r in
            CalendarItem(eventHref: r["event_href"], recurrenceId: r["recurrence_id"], calendarHref: r["calendar_href"],
                         calendarName: r["calendar_name"], color: r["color"], uid: r["uid"],
                         start: Date(timeIntervalSince1970: r["start"]), end: Date(timeIntervalSince1970: r["end"]),
                         allDay: r["all_day"], summary: r["summary"], location: r["location"], status: r["status"],
                         joinURL: (r["join_url"] as String?).flatMap(URL.init(string:)), myPartstat: r["my_partstat"],
                         people: Self.people(r["people"]), copyOf: r["copy_of"], detail: r["detail"] ?? 0,
                         workingLocation: r["working_location"])
        }
        return CalendarGrid.merge(raw, calendars: cals, hidden: hidden).map(\.item).sorted { $0.start < $1.start }
    }
}
