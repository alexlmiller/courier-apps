import Foundation

/// Prepare personal copies for review. Never give a dropped file control of scheduling, alarms,
/// resource IDs or the outbox. Only the explicitly selected fields reach the new-event writer.
public enum ICalImport {
    public static let maxBytes = 2 * 1024 * 1024
    static let maxEvents = 100

    public enum Failure: LocalizedError {
        case tooLarge, tooMany, tooComplex, invalid, noEvents, scheduling, date, zone, recurrence

        public var errorDescription: String? {
            switch self {
            case .tooLarge: "Choose an .ics file up to 2 MB."
            case .tooMany: "Import up to \(ICalImport.maxEvents) events at a time."
            case .tooComplex: "This calendar has too much data to import. Try exporting fewer event details."
            case .invalid: "This file isn’t a valid iCalendar file."
            case .noEvents: "This calendar contains no events."
            case .scheduling: "Courier can’t import cancellations or responses as new events."
            case .date: "An event has a missing or invalid date or duration."
            case .zone: "Courier can’t determine the time zone for an event."
            case .recurrence: "Courier can’t copy this repeat pattern or its exceptions."
            }
        }
    }

    /// A file is one unit. Unlike sync, never silently omit a broken event or an exception to a series.
    public static func parse(_ data: Data) throws -> [EventFields] {
        guard data.count <= maxBytes else { throw Failure.tooLarge }
        // Limit the number of allocations during line unfolding, even in a tiny file.
        guard data.count(where: { $0 == 10 }) <= 32_768 else { throw Failure.tooComplex }
        guard var text = String(data: data, encoding: .utf8) else { throw Failure.invalid }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard text.utf8.allSatisfy({ $0 >= 32 || $0 == 9 || $0 == 10 }) else { throw Failure.invalid }

        var stack: [String] = [], zoneLines: [ICal.Line] = [], events: [[ICal.Line]] = []
        var started = false
        for raw in ICalDoc.unfold(text) {
            guard let line = ICal.parse(raw) else { throw Failure.invalid }
            switch line.name {
            case "BEGIN":
                let kind = line.value.uppercased()
                switch (stack.last, kind) {
                case (nil, "VCALENDAR") where !started: started = true
                case ("VCALENDAR", "VEVENT"):
                    guard events.count < maxEvents else { throw Failure.tooMany }
                    events.append([])
                case ("VCALENDAR", "VTIMEZONE"), ("VTIMEZONE", "STANDARD"), ("VTIMEZONE", "DAYLIGHT"), ("VEVENT", "VALARM"): break
                default: throw Failure.invalid
                }
                stack.append(kind)
            case "END":
                guard stack.last == line.value.uppercased() else { throw Failure.invalid }
            default:
                guard let parent = stack.last else { throw Failure.invalid }
                if parent == "VCALENDAR", line.name == "METHOD", !["PUBLISH", "REQUEST"].contains(line.value.uppercased()) {
                    throw Failure.scheduling
                }
                if parent == "VEVENT" { events[events.count - 1].append(line) }
            }
            if stack.contains("VTIMEZONE") { zoneLines.append(line) }
            if line.name == "END" { stack.removeLast() }
        }
        guard started, stack.isEmpty else { throw Failure.invalid }
        guard !events.isEmpty else { throw Failure.noEvents }
        let zones = ICal.customZones(zoneLines)

        // Track masters by UID so RECURRENCE-ID overrides in the same file don't fail as duplicate UIDs and
        // exclude their original instant from the imported master via EXDATE (avoiding double-booking).
        var masterIndexByUID: [String: Int] = [:]
        var out: [EventFields] = []
        var pendingOverrideExdates: [String: [Date]] = [:]

        for lines in events {
            let uid = lines.first(where: { $0.name == "UID" })?.value
            let ridLine = lines.first(where: { $0.name == "RECURRENCE-ID" })
            if let ridLine {
                _ = try validate(ridLine, zones: zones, repeating: false)
                guard let (ridInstant, _) = ICal.date(ridLine, zones: zones) else { throw Failure.date }
                if let uid {
                    pendingOverrideExdates[uid, default: []].append(ridInstant)
                }
                let status = lines.first(where: { $0.name == "STATUS" })?.value.trimmingCharacters(in: .whitespaces).uppercased()
                if status == "CANCELLED" {
                    // A cancelled exception only removes that occurrence from its series.
                    continue
                }
                var standalone = try fields(lines, zones: zones, allowRecurrenceId: true)
                standalone.recurrence = nil
                standalone.exdates = []
                out.append(standalone)
            } else {
                if let uid, masterIndexByUID[uid] != nil { throw Failure.recurrence }
                let parsed = try fields(lines, zones: zones, allowRecurrenceId: false)
                if let uid { masterIndexByUID[uid] = out.count }
                out.append(parsed)
            }
        }

        for (uid, instants) in pendingOverrideExdates {
            guard let idx = masterIndexByUID[uid] else { continue }
            var merged = Set(out[idx].exdates)
            merged.formUnion(instants)
            out[idx].exdates = merged.sorted()
        }

        guard !out.isEmpty else { throw Failure.scheduling }
        return out
    }

    private static func fields(_ lines: [ICal.Line], zones: [String: CustomZone], allowRecurrenceId: Bool) throws -> EventFields {
        var props: [String: ICal.Line] = [:]
        var exdateLines: [ICal.Line] = []
        for line in lines {
            switch line.name {
            case "RDATE", "EXRULE": throw Failure.recurrence
            case "RECURRENCE-ID":
                guard allowRecurrenceId else { throw Failure.recurrence }
            case "EXDATE":
                exdateLines.append(line)
            case "UID", "DTSTART", "DTEND", "DURATION", "STATUS", "RRULE", "SUMMARY", "LOCATION", "DESCRIPTION", "URL":
                guard props.updateValue(line, forKey: line.name) == nil else { throw Failure.invalid }
            default: break
            }
        }
        // Allow room for escaping, folding and the generated VTIMEZONE in a CalDAV resource.
        guard props.values.reduce(0, { $0 + $1.value.utf8.count }) <= 256 * 1024 else { throw Failure.tooComplex }
        if let status = props["STATUS"]?.value.trimmingCharacters(in: .whitespaces).uppercased(),
           !["TENTATIVE", "CONFIRMED"].contains(status) { throw Failure.scheduling }
        guard let start = props["DTSTART"] else { throw Failure.date }
        let zone = try validate(start, zones: zones, repeating: props["RRULE"] != nil)
        let allDay = start.value.count == 8
        if let end = props["DTEND"] {
            guard props["DURATION"] == nil, (end.value.count == 8) == allDay else { throw Failure.date }
            _ = try validate(end, zones: zones, repeating: false)
        } else if let duration = props["DURATION"]?.value.uppercased() {
            guard duration.wholeMatch(of: #/\+?P(?:[0-9]+W|(?:[0-9]+D)?(?:T(?:[0-9]+H)?(?:[0-9]+M)?(?:[0-9]+S)?)?)/#) != nil,
                  !duration.hasSuffix("T"), !(allDay && duration.contains("T")) else { throw Failure.date }
        }

        var exdates: Set<Date> = []
        for line in exdateLines {
            for part in line.value.split(separator: ",", omittingEmptySubsequences: false) {
                let single = ICal.Line(name: "EXDATE", params: line.params, value: String(part).trimmingCharacters(in: .whitespaces))
                _ = try validate(single, zones: zones, repeating: false)
                guard let (date, _) = ICal.date(single, zones: zones) else { throw Failure.date }
                exdates.insert(date)
            }
        }

        // A new UID is generated on save. Some exporters omit the original altogether.
        props["UID"] = ICal.Line(name: "UID", params: [:], value: "import")
        guard let e = ICal.event(Array(props.values), zones: zones) else { throw Failure.date }
        let end = !allDay && props["DTEND"] == nil && props["DURATION"] == nil
            ? e.start.addingTimeInterval(TimeInterval(CalendarSettings.standard.defaultLength * 60)) : e.end
        guard end > e.start, end.timeIntervalSince(e.start) <= TimeInterval(ICal.maxDurationDays * 86_400) else { throw Failure.date }
        let rule = props["RRULE"]?.value.uppercased()
        if let rule, !supported(rule, event: e) { throw Failure.recurrence }
        var url: String?
        if let raw = e.url, let link = URL(string: raw), case .browser = Links.action(link) { url = link.absoluteString }
        return EventFields(summary: e.summary.isEmpty ? "Untitled event" : e.summary, start: e.start, end: end,
                           allDay: e.allDay, timeZone: zone, location: e.location, notes: e.description,
                           url: url, recurrence: rule, alerts: [], exdates: exdates.sorted())
    }

    private static func validDate(_ value: String) -> Bool {
        guard value.wholeMatch(of: #/[0-9]{8}(?:T[0-9]{6}Z?)?/#) != nil, let c = ICal.components(value) else { return false }
        return c.isValidDate(in: CustomZone.utc)
    }

    /// Prevent Calendar from rolling a malformed date forward, or treating an unknown TZID as local.
    private static func validate(_ line: ICal.Line, zones: [String: CustomZone], repeating: Bool) throws -> TimeZone? {
        let value = line.value, type = line.params["VALUE"]?.uppercased()
        guard validDate(value), type == nil || type == (value.count == 8 ? "DATE" : "DATE-TIME") else { throw Failure.date }
        let id = line.params["TZID"]
        if id != nil, value.count == 8 || value.hasSuffix("Z") { throw Failure.zone }
        switch ICal.clock(line, zones: zones) {
        case .date: return nil
        case .utc: return CustomZone.utc.timeZone
        case .zone(let zone): return zone
        case .floating:
            guard id == nil else { throw Failure.zone }
            return nil
        case .custom(let zone):
            guard !zone.observances.isEmpty else { throw Failure.zone }
            // A single instant can be copied as UTC. A repeating wall clock needs its original zone.
            guard !repeating else { throw Failure.recurrence }
            return CustomZone.utc.timeZone
        }
    }

    /// Accept common calendar rules, without forwarding raw extensions or high-frequency rules to the server.
    private static func supported(_ rule: String, event: ICalEvent) -> Bool {
        guard rule.utf8.count <= 512 else { return false }
        var parts: [Substring: String] = [:]
        for part in rule.split(separator: ";", omittingEmptySubsequences: false) {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, parts[pair[0]] == nil else { return false }
            let value = String(pair[1])
            parts[pair[0]] = value
            switch pair[0] {
            case "FREQ":
                guard ["DAILY", "WEEKLY", "MONTHLY", "YEARLY"].contains(value) else { return false }
            case "COUNT", "INTERVAL":
                guard let n = Int(value), (1...10_000).contains(n) else { return false }
            case "UNTIL":
                let date = ICal.Line(name: "UNTIL", params: [:], value: value)
                guard validDate(value), event.allDay ? value.count == 8 : value.hasSuffix("Z"),
                      let (end, _) = ICal.date(date), end >= event.start else { return false }
            case "BYDAY":
                guard value.split(separator: ",", omittingEmptySubsequences: false).allSatisfy({
                    $0.wholeMatch(of: #/(?:-?[1-5])?(?:MO|TU|WE|TH|FR|SA|SU)/#) != nil
                }) else { return false }
            case "BYMONTHDAY":
                guard let d = Int(value), (-31...31).contains(d), d != 0 else { return false }
            case "BYMONTH":
                guard let m = Int(value), (1...12).contains(m) else { return false }
            case "WKST":
                guard ICal.weekdays[value] != nil else { return false }
            default: return false
            }
        }
        guard let freq = parts["FREQ"], parts["COUNT"] == nil || parts["UNTIL"] == nil else { return false }
        if freq == "WEEKLY", parts["BYMONTHDAY"] != nil { return false }
        if freq == "DAILY" || freq == "WEEKLY", parts["BYDAY"]?.contains(where: \.isNumber) == true { return false }
        if let m = parts["BYMONTH"].flatMap(Int.init), let d = parts["BYMONTHDAY"].flatMap(Int.init) {
            return DateComponents(year: 2000, month: m, day: abs(d)).isValidDate(in: CustomZone.utc)
        }
        return true
    }
}
