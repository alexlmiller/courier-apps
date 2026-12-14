import Foundation

/// An iCalendar resource as a tree of components whose untouched lines are written back exactly as read, so an edit
/// changes only the properties it means to ([RFC 5545](https://www.rfc-editor.org/rfc/rfc5545)).
struct ICalDoc: Sendable, Hashable {
    struct Prop: Sendable, Hashable {
        var name: String
        var params: [String: String]
        var value: String
        /// The unfolded line as read. nil once changed: the line is written from the parts.
        var raw: String?

        init(_ name: String, _ value: String, params: [String: String] = [:]) {
            self.name = name.uppercased()
            self.params = params
            self.value = value
        }
    }

    struct Component: Sendable, Hashable {
        var name: String
        var props: [Prop] = []
        var children: [Component] = []

        init(_ name: String, props: [Prop] = [], children: [Component] = []) {
            self.name = name.uppercased()
            self.props = props
            self.children = children
        }

        func first(_ n: String) -> Prop? { props.first { $0.name == n } }
        func all(_ n: String) -> [Prop] { props.filter { $0.name == n } }
        mutating func remove(_ n: String) { props.removeAll { $0.name == n } }

        /// Replaces every `n` with one property, in the place of the first, or at the end.
        mutating func set(_ n: String, _ value: String, params: [String: String] = [:]) {
            let p = Prop(n, value, params: params)
            if let i = props.firstIndex(where: { $0.name == p.name }) {
                props.removeAll { $0.name == p.name }
                props.insert(p, at: i)
            } else {
                props.append(p)
            }
        }

        mutating func setText(_ n: String, _ text: String?) {
            if let text, !text.isEmpty { set(n, ICalWrite.escape(text)) } else { remove(n) }
        }
    }

    var root: Component

    var events: [Component] { root.children.filter { $0.name == "VEVENT" } }

    /// The VEVENT without RECURRENCE-ID: the series, or the only event.
    var masterIndex: Int? {
        root.children.firstIndex { $0.name == "VEVENT" && $0.first("RECURRENCE-ID") == nil }
            ?? root.children.firstIndex { $0.name == "VEVENT" }
    }

    static func parse(_ ics: String) -> ICalDoc? {
        var stack: [Component] = []
        var done: Component?
        for raw in unfold(ics) {
            guard let line = ICal.parse(raw) else { continue }
            switch line.name {
            case "BEGIN":
                stack.append(Component(line.value))
            case "END":
                guard var c = stack.popLast() else { continue }
                c.name = c.name.uppercased()
                if stack.isEmpty { done = c } else { stack[stack.count - 1].children.append(c) }
            default:
                guard !stack.isEmpty else { continue }
                var p = Prop(line.name, line.value, params: line.params)
                p.raw = raw
                stack[stack.count - 1].props.append(p)
            }
        }
        guard let root = done, root.name == "VCALENDAR" else { return nil }
        return ICalDoc(root: root)
    }

    /// A create replay must match the entire calendar, including alarms and exceptions.
    /// Ignore wire formatting and scheduling parameters the server consumes on PUT.
    static func matchesCreate(_ sent: String, stored: String) -> Bool {
        guard let a = parse(sent), let b = parse(stored), !a.events.isEmpty,
              a.events.allSatisfy({ $0.first("UID")?.value.isEmpty == false && $0.first("DTSTART") != nil }) else { return false }
        func normalized(_ input: Component) -> Component {
            var c = input
            c.props = c.props.compactMap { property -> Prop? in
                if c.name == "VEVENT", property.name == "SEQUENCE" { return nil }
                var p = property
                p.raw = nil
                if p.name == "ATTENDEE" || p.name == "ORGANIZER" { p.params["SCHEDULE-FORCE-SEND"] = nil }
                return p
            }.sorted { line($0) < line($1) }
            c.children = c.children.map(normalized).sorted {
                ICalDoc(root: $0).serialized() < ICalDoc(root: $1).serialized()
            }
            return c
        }
        func revisions(_ doc: ICalDoc) -> [String: Int]? {
            var result: [String: Int] = [:]
            for event in doc.events {
                let key = event.first("RECURRENCE-ID").map(line) ?? ""
                guard result[key] == nil, event.all("SEQUENCE").count <= 1,
                      let seq = Int(event.first("SEQUENCE")?.value ?? "0"), seq >= 0 else { return nil }
                result[key] = seq
            }
            return result
        }
        guard let expected = revisions(a), let actual = revisions(b),
              expected.allSatisfy({ (actual[$0.key] ?? -1) >= $0.value }) else { return false }
        return normalized(a.root) == normalized(b.root)
    }

    static func unfold(_ ics: String) -> [String] {
        var out: [String] = []
        for raw in ics.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            if let c = raw.first, c == " " || c == "\t", !out.isEmpty {
                out[out.count - 1] += raw.dropFirst()
            } else if !raw.isEmpty {
                out.append(String(raw))
            }
        }
        return out
    }

    func serialized() -> String {
        var out = ""
        func write(_ c: Component) {
            out += Self.fold("BEGIN:\(c.name)")
            for p in c.props { out += Self.fold(p.raw ?? Self.line(p)) }
            for child in c.children { write(child) }
            out += Self.fold("END:\(c.name)")
        }
        write(root)
        return out
    }

    static func line(_ p: Prop) -> String {
        var s = p.name
        for k in p.params.keys.sorted() {
            let v = p.params[k]!
            let quoted = v.contains(where: { $0 == ":" || $0 == ";" || $0 == "," }) ? "\"\(v.replacingOccurrences(of: "\"", with: ""))\"" : v
            s += ";\(k)=\(quoted)"
        }
        return s + ":" + p.value
    }

    /// Folds at 75 octets without splitting a UTF-8 character (RFC 5545 section 3.1), with CRLF line ends.
    static func fold(_ line: String) -> String {
        var out = "", count = 0
        for ch in line {
            let n = String(ch).utf8.count
            if count + n > 75 {
                out += "\r\n "
                count = 1
            }
            out.append(ch)
            count += n
        }
        return out + "\r\n"
    }
}

/// Builds the values courier writes.
enum ICalWrite {
    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ";", with: "\\;")
            .replacingOccurrences(of: ",", with: "\\,").replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    static func utc(_ d: Date) -> String { CalDAVClient.utc(d) }

    static func wall(_ d: Date, _ zone: TimeZone) -> String {
        let c = ICal.gregorian(zone).dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        return String(format: "%04d%02d%02dT%02d%02d%02d", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!)
    }

    static func day(_ d: Date, _ zone: TimeZone) -> String {
        let c = ICal.gregorian(zone).dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d%02d%02d", c.year!, c.month!, c.day!)
    }

    /// A DTSTART-like property: a DATE for all-day (read in `local`), a wall time with TZID, or UTC.
    static func dateProp(_ name: String, _ d: Date, allDay: Bool, zone: TimeZone?, local: TimeZone) -> ICalDoc.Prop {
        if allDay { return ICalDoc.Prop(name, day(d, local), params: ["VALUE": "DATE"]) }
        if let zone, zone.identifier != "UTC", zone.identifier != "GMT" {
            return ICalDoc.Prop(name, wall(d, zone), params: ["TZID": zone.identifier])
        }
        return ICalDoc.Prop(name, utc(d))
    }

    /// A VTIMEZONE for `zone` from its transitions around `year`: one STANDARD and, with DST, one DAYLIGHT, each with
    /// a yearly BYDAY rule, the way most calendar apps write them. A zone with no DST gets one fixed STANDARD.
    static func vtimezone(_ zone: TimeZone, around date: Date) -> ICalDoc.Component {
        var tz = ICalDoc.Component("VTIMEZONE", props: [ICalDoc.Prop("TZID", zone.identifier)])
        let cal = ICal.gregorian(TimeZone(identifier: "UTC")!)
        let year = cal.component(.year, from: date)
        let start = cal.date(from: DateComponents(year: year, month: 1, day: 1))!
        var transitions: [Date] = []
        var t = start
        while transitions.count < 2, let next = zone.nextDaylightSavingTimeTransition(after: t), next < cal.date(byAdding: .year, value: 1, to: start)! {
            transitions.append(next)
            t = next
        }
        func offset(_ seconds: Int) -> String {
            let sign = seconds < 0 ? "-" : "+", a = abs(seconds)
            return String(format: "%@%02d%02d", sign, a / 3600, (a % 3600) / 60)
        }
        guard transitions.count == 2 else {
            let o = offset(zone.secondsFromGMT(for: date))
            tz.children.append(ICalDoc.Component("STANDARD", props: [
                ICalDoc.Prop("DTSTART", "19700101T000000"), ICalDoc.Prop("TZOFFSETFROM", o), ICalDoc.Prop("TZOFFSETTO", o),
            ]))
            return tz
        }
        for at in transitions {
            let before = zone.secondsFromGMT(for: at.addingTimeInterval(-1)), after = zone.secondsFromGMT(for: at)
            let kind = zone.isDaylightSavingTime(for: at) ? "DAYLIGHT" : "STANDARD"
            // The rule names the wall time the change happens at, on the clock before it.
            let wallZone = TimeZone(secondsFromGMT: before)!
            let wc = ICal.gregorian(wallZone).dateComponents([.month, .day, .weekday, .hour, .minute], from: at)
            let days = ICal.gregorian(wallZone).range(of: .day, in: .month, for: at)!.count
            let nth = wc.day! + 7 > days ? -1 : (wc.day! - 1) / 7 + 1
            let weekday = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"][wc.weekday! - 1]
            tz.children.append(ICalDoc.Component(kind, props: [
                ICalDoc.Prop("DTSTART", String(format: "1970%02d%02dT%02d%02d00", wc.month!, min(wc.day!, 28), wc.hour!, wc.minute!)),
                ICalDoc.Prop("TZOFFSETFROM", offset(before)), ICalDoc.Prop("TZOFFSETTO", offset(after)),
                ICalDoc.Prop("RRULE", "FREQ=YEARLY;BYMONTH=\(wc.month!);BYDAY=\(nth)\(weekday)"),
            ]))
        }
        return tz
    }

    /// Adds a VTIMEZONE for every TZID the resource names and doesn't define.
    static func addZones(_ doc: inout ICalDoc, around date: Date) {
        let defined = Set(doc.root.children.filter { $0.name == "VTIMEZONE" }.compactMap { $0.first("TZID")?.value })
        var named: [String] = []
        func walk(_ c: ICalDoc.Component) {
            for p in c.props { if let id = p.params["TZID"], !named.contains(id) { named.append(id) } }
            c.children.forEach(walk)
        }
        doc.root.children.filter { $0.name != "VTIMEZONE" }.forEach(walk)
        let missing = named.filter { !defined.contains($0) }.compactMap { TimeZone(identifier: $0) }
        doc.root.children.insert(contentsOf: missing.map { vtimezone($0, around: date) }, at: 0)
    }

    /// The time zone a stored DTSTART was written in, when it names one Foundation knows.
    static func zone(of p: ICalDoc.Prop?) -> TimeZone? {
        guard let p else { return nil }
        if p.value.hasSuffix("Z") { return TimeZone(identifier: "UTC") }
        return p.params["TZID"].flatMap { ICal.timeZone($0) }
    }
}
