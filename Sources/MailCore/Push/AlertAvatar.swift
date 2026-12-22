import Foundation

/// The picture beside an alert (design.md "Push"): the sender's monogram for mail, a date tile for the calendar. The
/// notification extension draws it; nothing about it comes from the network or from the message's content.
public enum AlertAvatar: Sendable, Equatable {
    /// Monogram letters on a color picked from the address, so a sender always gets the same color.
    case monogram(letters: String, color: UInt32)
    /// Calendar icon with weekday over day of month in the calendar's color; gray and struck through when cancelled.
    case dateTile(weekday: String, day: String, color: UInt32, cancelled: Bool)
    /// Generic calendar icon when a calendar alert (such as an undated invitation) has no specific instant.
    case calendar(color: UInt32, cancelled: Bool)

    /// Monogram colors: mid-tone, so white letters read on each in light and dark.
    public static let palette: [UInt32] = [0x2f6fde, 0x1f9d8a, 0xc2410c, 0x7c3aed, 0xb91c5c, 0x0e7490, 0x4d7c0f, 0x9a6b16]
    /// The calendar icon's accent color when the calendar has none.
    public static let calendarDefault: UInt32 = 0x2f6fde
    public static let cancelledGray: UInt32 = 0x8a8f98

    public static func monogram(name: String?, email: String?) -> AlertAvatar {
        .monogram(letters: letters(name: name, email: email), color: color(for: (email ?? name ?? "").lowercased()))
    }

    public static func dateTile(start: Date, color hex: String?, cancelled: Bool = false, zone: TimeZone = .current) -> AlertAvatar {
        var weekday = Date.FormatStyle().weekday(.abbreviated)
        weekday.timeZone = zone
        var day = Date.FormatStyle().day()
        day.timeZone = zone
        return .dateTile(weekday: start.formatted(weekday).uppercased(), day: start.formatted(day),
                         color: cancelled ? cancelledGray : (hex.flatMap(rgb) ?? calendarDefault), cancelled: cancelled)
    }

    public static func calendar(color hex: String? = nil, cancelled: Bool = false) -> AlertAvatar {
        .calendar(color: cancelled ? cancelledGray : (hex.flatMap(rgb) ?? calendarDefault), cancelled: cancelled)
    }

    /// The first letters of the first two words of the name, else the address's first letter.
    static func letters(name: String?, email: String?) -> String {
        let words = (name ?? "").split { !$0.isLetter && !$0.isNumber }.filter { $0.first?.isLetter == true }
        let fromName = words.prefix(2).compactMap(\.first).map { String($0).uppercased() }.joined()
        if !fromName.isEmpty { return fromName }
        if let first = email?.first(where: \.isLetter) { return String(first).uppercased() }
        return "?"
    }

    /// FNV-1a over the address: stable across launches and devices, unlike `hashValue`.
    static func color(for key: String) -> UInt32 {
        var h: UInt32 = 2_166_136_261
        for b in key.utf8 { h = (h ^ UInt32(b)) &* 16_777_619 }
        return palette[Int(h % UInt32(palette.count))]
    }

    /// "#RRGGBB" or "#RRGGBBAA", as CalDAV calendar colors are written.
    public static func rgb(_ hex: String) -> UInt32? {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8, let v = UInt32(s.prefix(6), radix: 16) else { return nil }
        return v
    }

    /// Who the avatar stands for, as the communication notification names them: stable per sender, or per kind of
    /// calendar alert, so the system's grouping and suggestions see one person each.
    public var key: String {
        switch self {
        case .monogram(let l, let c): "m:\(l):\(String(c, radix: 16))"
        case .dateTile(let w, let d, let c, let x): "d:\(w)\(d):\(String(c, radix: 16))\(x ? ":x" : "")"
        case .calendar(let c, let x): "c:\(String(c, radix: 16))\(x ? ":x" : "")"
        }
    }
}
