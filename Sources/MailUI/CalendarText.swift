import Foundation
import MailCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// How the calendar writes times, answers and links, the same on the Mac and the iPhone.
public enum CalendarText {
    /// A calendar's color.
    public static func color(_ hex: String?) -> Color { AgendaView.color(hex) }
    /// A calendar's color as RGB: `#RRGGBB` from the server, or the accent.
    public static func rgb(_ hex: String?) -> UInt32 {
        guard let h = hex?.trimmingCharacters(in: CharacterSet(charactersIn: "# ")), h.count >= 6,
              let v = UInt32(h.prefix(6), radix: 16) else { return Theme.S.accent.light }
        return v
    }

    /// A block's fill: its calendar's color faintly over the ground, stronger in dark so the block still shows.
    public static func fillRGB(_ base: UInt32, dark: Bool, ground: Swatch = Theme.S.ground) -> UInt32 {
        Contrast.blend(base, over: ground.rgb(dark: dark), dark ? 0.26 : 0.13)
    }

    /// A block's text in its calendar's color: darkened on light, lightened on dark, as far as it takes to read at
    /// 4.5 to 1 on the block's fill (7 to 1 with Increase Contrast).
    public static func inkRGB(_ base: UInt32, dark: Bool, high: Bool = false, ground: Swatch = Theme.S.ground) -> UInt32 {
        // An event you have not answered sits on the ground instead of its fill: the text reads on both.
        let fill = fillRGB(base, dark: dark, ground: ground)
        let background = ground.rgb(dark: dark), toward: UInt32 = dark ? 0xffffff : 0x000000
        let need = high ? 7.0 : 4.6
        var t = dark ? 0.45 : 0.35
        while t < 1 {
            let c = Contrast.blend(toward, over: base, t)
            if min(Contrast.ratio(c, fill), Contrast.ratio(c, background)) >= need { return c }
            t += 0.05
        }
        return toward
    }

    /// The text on a block filled solid with its calendar's color: white or black, whichever reads.
    public static func onSolidRGB(_ base: UInt32) -> UInt32 {
        Contrast.ratio(0xffffff, base) >= Contrast.ratio(0x111113, base) ? 0xffffff : 0x111113
    }

    public static func ink(_ hex: String?) -> Color {
        let b = rgb(hex), ground = Theme.S.ground
        return appearance { inkRGB(b, dark: $0, high: $1, ground: ground) }
    }
    public static func fill(_ hex: String?) -> Color {
        let b = rgb(hex), ground = Theme.S.ground
        return appearance { d, _ in fillRGB(b, dark: d, ground: ground) }
    }
    public static func onSolid(_ hex: String?) -> Color { let b = rgb(hex); return appearance { _, _ in onSolidRGB(b) } }

    /// A color worked out per appearance (dark, Increase Contrast).
    static func appearance(_ f: @escaping @Sendable (Bool, Bool) -> UInt32) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { a in
            let m = a.bestMatch(from: [.darkAqua, .aqua, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua])
            return NSColor(rgb: f(m == .darkAqua || m == .accessibilityHighContrastDarkAqua,
                                  m == .accessibilityHighContrastAqua || m == .accessibilityHighContrastDarkAqua))
        })
        #else
        Color(uiColor: UIColor { t in UIColor(rgb: f(t.userInterfaceStyle == .dark, t.accessibilityContrast == .high)) })
        #endif
    }

    /// The tints under the words quick add read, by kind: pastel on light, deep on dark, so the ink text reads on both.
    public static let tints: [String: Swatch] = [
        "guest": Swatch(0xdbf2e8, 0x1f3d32), "place": Swatch(0xfff0d6, 0x43331a),
        "other": Swatch(0xede8ff, 0x302a4d), "time": Swatch(0xe0ebff, 0x1f2e4a),
    ]

    /// The tint under a word quick add read, by its kind.
    public static func tint(_ k: QuickAdd.Kind) -> Color {
        switch k {
        case .guest: tints["guest"]!.color
        case .place: tints["place"]!.color
        case .calendar, .alert, .video: tints["other"]!.color
        default: tints["time"]!.color
        }
    }

    /// The typed line with the words read tinted.
    public static func tinted(_ r: QuickAdd.Result) -> AttributedString {
        var a = AttributedString(r.text)
        for t in r.tokens {
            guard let lo = AttributedString.Index(t.range.lowerBound, within: a), let hi = AttributedString.Index(t.range.upperBound, within: a) else { continue }
            a[lo..<hi].backgroundColor = tint(t.kind)
        }
        return a
    }

    /// A quick add problem in words.
    public static func problem(_ p: QuickAdd.Problem) -> String {
        switch p {
        case .past: "That time has passed"
        case .badLength: "Between 5 minutes and 12 hours"
        case .badDateRange: "Check the date range"
        case .unreadable: "No such date"
        }
    }

    /// The system's clock is 24-hour (System Settings › Date & Time, or the region's default).
    public static var uses24Hour: Bool {
        !(DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .autoupdatingCurrent) ?? "a").contains("a")
    }

    /// The hour as the clock writes it: 1 to 12, or 0 to 23 on a 24-hour clock.
    static func clockHour(_ hour: Int, twentyFour: Bool = uses24Hour) -> Int {
        twentyFour ? hour : (hour % 12 == 0 ? 12 : hour % 12)
    }

    /// "10", "12:30", "1" without AM or PM, as the blocks write times; "14", "14:30" on a 24-hour clock.
    public static func short(_ d: Date, _ cal: Calendar = .current, twentyFour: Bool = uses24Hour) -> String {
        let c = cal.dateComponents([.hour, .minute], from: d)
        let h = clockHour(c.hour ?? 0, twentyFour: twentyFour)
        return (c.minute ?? 0) == 0 ? "\(h)" : String(format: "%d:%02d", h, c.minute ?? 0)
    }

    /// "9:00", "12:30", "2:00"; "14:00" on a 24-hour clock.
    public static func clock(_ d: Date, _ cal: Calendar = .current, twentyFour: Bool = uses24Hour) -> String {
        let c = cal.dateComponents([.hour, .minute], from: d)
        return String(format: "%d:%02d", clockHour(c.hour ?? 0, twentyFour: twentyFour), c.minute ?? 0)
    }

    /// "9 AM", "Noon", "1 PM"; "09:00", "13:00" on a 24-hour clock.
    public static func hour(_ h: Int, twentyFour: Bool = uses24Hour) -> String {
        if twentyFour { return String(format: "%02d:00", h % 24) }
        switch h {
        case 0, 24: return "Midnight"
        case 12: return "Noon"
        default: return "\(h % 12) \(h < 12 ? "AM" : "PM")"
        }
    }

    /// "30m", "1h", "1h 15m".
    public static func length(_ seconds: TimeInterval) -> String {
        let m = Int((seconds / 60).rounded())
        return m < 60 ? "\(m)m" : m % 60 == 0 ? "\(m / 60)h" : "\(m / 60)h \(m % 60)m"
    }

    /// "Thu, Dec 10 · 3:00 – 3:45 PM Pacific".
    public static func whenLine(_ s: Date, _ e: Date, allDay: Bool, zone: TimeZone?) -> String {
        let day = s.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        if allDay {
            let last = e.addingTimeInterval(-1)
            let cal = Calendar.current
            let oneDay = cal.isDate(s, inSameDayAs: last)
            let crossesYear = !cal.isDate(s, equalTo: last, toGranularity: .year)
            let showYear = crossesYear || !cal.isDate(last, equalTo: Date(), toGranularity: .year)
            let first = crossesYear || (oneDay && showYear) ? s.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year()) : day
            if oneDay { return "\(first) · all day" }
            let end = showYear ? last.formatted(.dateTime.month(.abbreviated).day().year()) : last.formatted(.dateTime.month(.abbreviated).day())
            return "\(first) – \(end) · all day"
        }
        let f = DateIntervalFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        let z = zone ?? .current
        f.timeZone = z
        return "\(day) · \(f.string(from: s, to: e)) \(z.localizedName(for: .generic, locale: .current)?.components(separatedBy: " ").first ?? "")"
    }

    /// "Tue, Dec 8 · 11:00 AM – 12:00 PM", "Tue, Dec 8 · all day".
    public static func timeLine(_ i: CalendarItem) -> String {
        let day = i.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        let cal = Calendar.current
        if i.allDay {
            // The end of an all-day event is the morning after its last day.
            let last = cal.date(byAdding: .day, value: -1, to: i.end).map { max($0, i.start) } ?? i.start
            if cal.isDate(last, inSameDayAs: i.start) { return "\(day) · all day" }
            return "\(day) – \(last.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())) · all day"
        }
        if !cal.isDate(i.start, inSameDayAs: i.end.addingTimeInterval(-1)) {
            return "\(i.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())) – "
                + i.end.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
        }
        let f = DateIntervalFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return "\(day) · \(f.string(from: i.start, to: i.end))"
    }

    /// "in 1h 12m" before it starts on the day, "now" while it runs.
    public static func countdown(_ i: CalendarItem, now: Date) -> String? {
        guard !i.allDay, i.end > now else { return nil }
        if i.start <= now { return "now" }
        let m = Int(i.start.timeIntervalSince(now) / 60)
        guard m < 24 * 60 else { return nil }
        return m < 60 ? "in \(max(m, 1))m" : "in \(m / 60)h \(m % 60)m"
    }

    /// An attendee's answer: "yes", "maybe", "no", "no answer".
    public static func answer(_ partstat: String) -> String {
        switch partstat {
        case "ACCEPTED": "yes"
        case "DECLINED": "no"
        case "TENTATIVE": "maybe"
        default: "no answer"
        }
    }

    public static func host(_ url: URL) -> String { MeetingLink.service(url) ?? "Meeting" }

    public static let repeats: [(String, String?)] = [("Does not repeat", nil), ("Every day", "FREQ=DAILY"),
                                                      ("Every weekday", "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR"), ("Every week", "FREQ=WEEKLY"),
                                                      ("Every month", "FREQ=MONTHLY"), ("Every year", "FREQ=YEARLY")]
    public static let alerts: [(String, Int?)] = [
        ("None", nil), ("At start", 0), ("2 min before", 2),
        ("5 min before", 5), ("10 min before", 10), ("15 min before", 15),
        ("30 min before", 30), ("1 hour before", 60), ("1 day before", 1440),
    ]

    /// Human-readable label for an alert offset in minutes (e.g. "At start", "2 min before", "1 hour before").
    public static func alertLabel(_ minutes: Int) -> String {
        if let preset = alerts.first(where: { $0.1 == minutes }) { return preset.0 }
        if minutes <= 0 { return "At start" }
        if minutes % 1440 == 0 {
            let d = minutes / 1440
            return d == 1 ? "1 day before" : "\(d) days before"
        }
        if minutes % 60 == 0 {
            let h = minutes / 60
            return h == 1 ? "1 hour before" : "\(h) hours before"
        }
        return "\(minutes) min before"
    }

    /// Alert picker choices, keeping a custom offset (e.g. synced from Google) selectable in sorted order.
    public static func alertChoices(including selected: Int?) -> [(String, Int?)] {
        guard let selected, !alerts.contains(where: { $0.1 == selected }) else { return alerts }
        var out = alerts
        let entry: (String, Int?) = (alertLabel(selected), selected)
        let idx = out.firstIndex { ($0.1 ?? -1) > selected } ?? out.endIndex
        out.insert(entry, at: idx)
        return out
    }

    /// Alert text shown in Event Details: the event's explicit first alert, or the inherited default for timed events
    /// without a `VALARM` (`alerts == nil`). Nil when explicitly None (`[]`) or all-day with no alert.
    public static func effectiveAlertLabel(for fields: EventFields, defaultMinutes: Int?) -> String? {
        if let alerts = fields.alerts {
            guard let first = alerts.first else { return nil }
            return alertLabel(Int(first / 60))
        }
        guard !fields.allDay, let m = defaultMinutes else { return nil }
        return alertLabel(m)
    }

    /// Under the guests field: who was typed and matched no one, or more than one person.
    public static func unmatched(_ names: [String]) -> String {
        let list = names.map { "“\($0)”" }.joined(separator: ", ")
        return names.count == 1 ? "Who is \(list)? Type the address." : "Who are \(list)? Type their addresses."
    }
}

/// The same calendar control for a typed line and a draft opened from email.
public struct QuickAddCalendarMenu: View {
    private let calendars: [CalendarInfo]
    private let selected: CalendarInfo?
    private let choose: (CalendarInfo) -> Void

    public init(calendars: [CalendarInfo], selected: CalendarInfo?, choose: @escaping (CalendarInfo) -> Void) {
        self.calendars = calendars.filter { !$0.readOnly }
        self.selected = selected
        self.choose = choose
    }

    public var body: some View {
        Menu {
            ForEach(calendars) { calendar in
                Button { choose(calendar) } label: {
                    if selected?.href == calendar.href { Label(calendar.name, systemImage: "checkmark") }
                    else { Text(calendar.name) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                if let selected {
                    Circle().fill(CalendarText.color(selected.color)).frame(width: 9, height: 9)
                    Text(selected.name)
                } else {
                    Text(calendars.isEmpty ? "No writable calendars" : "Choose a calendar")
                }
                Image(systemName: "chevron.down").font(.caption)
            }
            .lineLimit(1)
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
        #endif
        .disabled(calendars.isEmpty)
        .accessibilityLabel("Calendar")
        .accessibilityValue(selected?.name ?? "Choose a calendar")
    }
}
