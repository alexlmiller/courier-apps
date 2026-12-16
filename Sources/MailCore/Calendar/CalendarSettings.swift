import Foundation

/// The calendar's own choices, kept on the server as the plain Setting `courier.calendar.settings` so the Mac and the
/// iPhone match. The server stores it and never reads it. Views read the
/// local copy; a save writes it here first and then to the server.
public struct CalendarSettings: Codable, Sendable, Equatable {
    public static let settingKey = "courier.calendar.settings"
    /// The server's built-in fallback alert setting for events without a `VALARM` (cf-mail-server `docs/extensions/settings.md`).
    public static let serverAlertMinutesKey = "server.calendarAlertMinutes"
    /// Default alert lead time in minutes for new appointments and events without a `VALARM`.
    public static let defaultAlertMinutesStandard = 2

    /// Working hours by weekday (1 is Sunday, as `Calendar` counts), as hours from midnight: 9.0 to 17.5. A day
    /// missing from the map is not a working day.
    public var workingHours: [Int: WorkDay]
    /// Collection in this account for new events and imports. Nil keeps the server's writable order.
    public var defaultCalendarHref: String?
    /// Minutes, for an event with no length typed and for `C`'s next free slot.
    public var defaultLength: Int
    /// Minutes before start for a new timed event's alert (and the server fallback); nil for no default alert.
    public var defaultAlertMinutes: Int?
    /// Minutes by title word, lowercased: "lunch" 60.
    public var lengths: [String: Int]
    /// The link pasted once for video words ("zoom", "meet", "call"). Nil: those words are ordinary words.
    public var videoLink: String?
    /// A second time zone shown beside the hours, as a TimeZone identifier.
    public var secondZone: String?

    public struct WorkDay: Codable, Sendable, Equatable, Hashable {
        public var start: Double
        public var end: Double
        public init(start: Double, end: Double) { self.start = start; self.end = end }
        public var range: Range<Double> { start..<max(end, start) }
    }

    public static let videoWords: Set<String> = ["zoom", "meet", "call"]
    public static let standard = CalendarSettings()

    public init(workingHours: [Int: WorkDay] = Dictionary(uniqueKeysWithValues: (2...6).map { ($0, WorkDay(start: 9, end: 17.5)) }),
                defaultLength: Int = 30, defaultAlertMinutes: Int? = CalendarSettings.defaultAlertMinutesStandard,
                lengths: [String: Int] = ["lunch": 60, "dinner": 90, "coffee": 30],
                videoLink: String? = nil, secondZone: String? = nil, defaultCalendarHref: String? = nil) {
        self.workingHours = workingHours
        self.defaultCalendarHref = defaultCalendarHref
        self.defaultLength = defaultLength
        self.defaultAlertMinutes = defaultAlertMinutes
        self.lengths = lengths
        self.videoLink = videoLink
        self.secondZone = secondZone
    }

    /// Unknown or missing fields keep their defaults, so an older or newer device's copy still reads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.standard
        defaultCalendarHref = try? c.decode(String.self, forKey: .defaultCalendarHref)
        let hours = try c.decodeIfPresent([String: WorkDay].self, forKey: .workingHours)
        workingHours = hours.map { Dictionary(uniqueKeysWithValues: $0.compactMap { k, v in Int(k).flatMap { (1...7).contains($0) ? ($0, v) : nil } }) }
            ?? d.workingHours
        defaultLength = (try? c.decodeIfPresent(Int.self, forKey: .defaultLength)).flatMap { $0 } ?? d.defaultLength
        if c.contains(.defaultAlertMinutes) {
            defaultAlertMinutes = (try? c.decodeIfPresent(Int.self, forKey: .defaultAlertMinutes)).flatMap { $0 }
        } else {
            defaultAlertMinutes = d.defaultAlertMinutes
        }
        lengths = (try? c.decodeIfPresent([String: Int].self, forKey: .lengths)).flatMap { $0 } ?? d.lengths
        videoLink = (try? c.decodeIfPresent(String.self, forKey: .videoLink)).flatMap { $0 }
        secondZone = (try? c.decodeIfPresent(String.self, forKey: .secondZone)).flatMap { $0 }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(defaultCalendarHref, forKey: .defaultCalendarHref)
        try c.encode(Dictionary(uniqueKeysWithValues: workingHours.map { (String($0.key), $0.value) }), forKey: .workingHours)
        try c.encode(defaultLength, forKey: .defaultLength)
        if let defaultAlertMinutes {
            try c.encode(defaultAlertMinutes, forKey: .defaultAlertMinutes)
        } else {
            try c.encodeNil(forKey: .defaultAlertMinutes)
        }
        try c.encode(lengths, forKey: .lengths)
        try c.encodeIfPresent(videoLink, forKey: .videoLink)
        try c.encodeIfPresent(secondZone, forKey: .secondZone)
    }

    private enum CodingKeys: String, CodingKey { case workingHours, defaultCalendarHref, defaultLength, defaultAlertMinutes, lengths, videoLink, secondZone }

    /// A missing or newly read-only choice must never redirect a private event to another calendar.
    public func defaultCalendar(in calendars: [CalendarInfo]) -> CalendarInfo? {
        calendars.first { !$0.readOnly && (defaultCalendarHref == nil || $0.href == defaultCalendarHref) }
    }

    /// Seconds before start for a new timed event's alert; nil when default alerts are off.
    public var defaultAlertInterval: TimeInterval? { defaultAlertMinutes.map { TimeInterval($0 * 60) } }
    /// `EventFields.alerts` value for a new timed event (`[]` explicitly suppresses fallback alerts when set to None).
    public var defaultAlertIntervals: [TimeInterval] { defaultAlertInterval.map { [$0] } ?? [] }

    /// The working hours on a day, nil on a day off.
    public func hours(on day: Date, calendar cal: Calendar = .current) -> Range<Double>? {
        workingHours[cal.component(.weekday, from: day)]?.range
    }

    /// Quick add's reading of lengths, video words and the default alert.
    public var quickAdd: QuickAdd.Settings {
        QuickAdd.Settings(defaultLength: TimeInterval(defaultLength * 60),
                          wordLengths: lengths.reduce(into: [:]) { $0[$1.key.lowercased()] = TimeInterval($1.value * 60) },
                          videoWords: videoLink?.isEmpty == false ? Self.videoWords : [], videoLink: videoLink,
                          defaultAlert: defaultAlertInterval)
    }

    /// The second zone, when it is set and differs from `local`.
    public func second(besides local: TimeZone = .current) -> TimeZone? {
        guard let id = secondZone, let z = TimeZone(identifier: id), z.identifier != local.identifier else { return nil }
        return z
    }

    /// A pasted link as saved: trimmed, with https:// added when it has no scheme. Nil for an empty line.
    public static func link(_ typed: String) -> String? {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        return t.contains("://") ? t : "https://" + t
    }
}

extension MetaKey {
    static let calendarSettings = "calendar.settings"
    /// Set with a local change, cleared once the server has it: until then the local copy wins and each sync resends it.
    static let calendarSettingsPending = "calendar.settings.pending"
}

extension AccountContext {
    /// The local copy, or the defaults before any was saved or synced.
    public nonisolated func calendarSettings() -> CalendarSettings {
        guard let text = try? mail.read({ try $0.meta(MetaKey.calendarSettings) }),
              let s = try? JSONDecoder().decode(CalendarSettings.self, from: Data(text.utf8)) else { return .standard }
        return s
    }

    /// Saves the settings here and then on the server. Offline, the local copy stands and goes up with the next save
    /// or the next sync that finds the server without one.
    public func setCalendarSettings(_ s: CalendarSettings, sync: Bool = true) throws {
        let sync = sync && !isSample
        let text = String(decoding: try JSONEncoder().encode(s), as: UTF8.self)
        try mail.write { db in
            try db.setMeta(MetaKey.calendarSettings, text)
            if sync { try db.setMeta(MetaKey.calendarSettingsPending, "1") }
        }
        emit(.calendarSettingsChanged)
        if sync { Task { await self.pushCalendarSettings(s) } }
    }

    /// Reads the server's copy and takes it, or seeds the server with a local copy when it has none.
    public func syncCalendarSettingsFromServer() async {
        guard !closed, (try? await client.sessionIfNeeded().mailAccountHas(Capability.settings)) == true,
              let account = try? await client.accountId() else { return }
        guard let before = try? mail.read({ try SettingSnapshot($0, key: MetaKey.calendarSettings, pending: MetaKey.calendarSettingsPending) }) else { return }
        if before.pending {
            await pushCalendarSettings(calendarSettings())
            return
        }
        var b = RequestBuilder()
        let q = b.add("Setting/query", ["accountId": .string(account), "filter": ["key": .string(CalendarSettings.settingKey)]])
        let g = b.add("Setting/get", ["accountId": .string(account), "#ids": q.ref("/ids"), "properties": ["id", "key", "value"]])
        guard let list = try? await client.call(b).result(g)["list"]?.array, !closed else { return }
        if let row = list.first(where: { $0["key"]?.string == CalendarSettings.settingKey }) {
            guard let value = row["value"], let raw = try? JSONEncoder.jmap.encode(value),
                  let remote = try? JSONDecoder().decode(CalendarSettings.self, from: raw), remote != calendarSettings() else { return }
            if (try? mail.write({ try before.apply(raw, to: $0) })) == true { emit(.calendarSettingsChanged) }
        } else if let text = before.text, (try? mail.read { try $0.meta(MetaKey.calendarSettings) }) == text {
            await pushCalendarSettings(calendarSettings())
        }
    }

    func pushCalendarSettings(_ s: CalendarSettings) async {
        guard await sendCalendarSettings(s) else { return }
        await syncServerAlertMinutes(s.defaultAlertMinutes)
        // Compared as values: the stored text's key order (a dictionary's) need not match a fresh encode.
        try? mail.write { db in
            let stored = try db.meta(MetaKey.calendarSettings).flatMap { try? JSONDecoder().decode(CalendarSettings.self, from: Data($0.utf8)) }
            if stored == s { try db.setMeta(MetaKey.calendarSettingsPending, nil) }
        }
    }

    /// Best-effort sync of `server.calendarAlertMinutes` so the server's APNs fallback for events without a
    /// `VALARM` matches `CalendarSettings.defaultAlertMinutes`. Skips writes when already equal so unrelated
    /// settings edits don't trigger `event-alert-rebuild`.
    private func syncServerAlertMinutes(_ minutes: Int?) async {
        guard !closed, (try? await client.sessionIfNeeded().mailAccountHas(Capability.settings)) == true,
              let account = try? await client.accountId() else { return }
        let desired: JSONValue = minutes.map { .number(Double(max(0, min(40_320, $0)))) } ?? .null
        for attempt in 0..<2 {
            var qb = RequestBuilder()
            let q = qb.add("Setting/query", ["accountId": .string(account), "filter": ["key": .string(CalendarSettings.serverAlertMinutesKey)]])
            let g = qb.add("Setting/get", ["accountId": .string(account), "#ids": q.ref("/ids"), "properties": ["id", "key", "value"]])
            guard let list = try? await client.call(qb).result(g)["list"]?.array else { return }
            let existing = list.first(where: { $0["key"]?.string == CalendarSettings.serverAlertMinutesKey })
            if let existing, existing["value"] == desired { return }
            var args: [String: JSONValue] = ["accountId": .string(account)]
            if let id = existing?["id"]?.string {
                args["update"] = [id: ["value": desired]]
            } else {
                args["create"] = ["calAlert": ["key": .string(CalendarSettings.serverAlertMinutesKey), "value": desired]]
            }
            var sb = RequestBuilder()
            let set = sb.add("Setting/set", args)
            guard let result = try? await client.call(sb).result(set) else { return }
            let refusal = ["notCreated", "notUpdated"].lazy.compactMap { result[$0]?.object?.values.first }.first
            if let refusal, attempt == 0, ["alreadyExists", "notFound"].contains(refusal["type"]?.string ?? "") { continue }
            return
        }
    }

    private func sendCalendarSettings(_ s: CalendarSettings) async -> Bool {
        guard !closed, (try? await client.sessionIfNeeded().mailAccountHas(Capability.settings)) == true,
              let account = try? await client.accountId(),
              let value = try? JSONDecoder.jmap.decode(JSONValue.self, from: JSONEncoder().encode(s)) else { return false }
        for attempt in 0..<2 {
            var qb = RequestBuilder()
            let q = qb.add("Setting/query", ["accountId": .string(account), "filter": ["key": .string(CalendarSettings.settingKey)]])
            guard let ids = try? await client.call(qb).result(q)["ids"]?.array?.compactMap(\.string) else { return false }
            var args: [String: JSONValue] = ["accountId": .string(account)]
            if let id = ids.first { args["update"] = [id: ["value": value]] }
            else { args["create"] = ["c": ["key": .string(CalendarSettings.settingKey), "value": value]] }
            var sb = RequestBuilder()
            let set = sb.add("Setting/set", args)
            guard let result = try? await client.call(sb).result(set) else { return false }
            let refusal = ["notCreated", "notUpdated"].lazy.compactMap { result[$0]?.object?.values.first }.first
            if let refusal {
                if attempt == 0, ["alreadyExists", "notFound"].contains(refusal["type"]?.string ?? "") { continue }
                return false
            }
            return true
        }
        return false
    }
}
