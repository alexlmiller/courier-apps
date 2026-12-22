import CoreGraphics
import Foundation

/// A trailing safe-area inset reserves the column's width. It doesn't tell us how much
/// vertical space iOS needs for status, Back and More on the current display.
public struct PhoneRailLayout: Equatable, Sendable {
    public static let target: CGFloat = 48
    public static let primary: CGFloat = 52
    public static let spacing: CGFloat = 4
    public let top: CGFloat
    public let bottom: CGFloat

    public init(statusColumn: Bool, wide: Bool, sideways: Bool, safeTop: CGFloat, height: CGFloat, searching: Bool) {
        bottom = statusColumn ? 6 : 8
        let start: CGFloat
        if !statusColumn {
            start = 72
        } else {
            // Leave two 60 pt system toolbar slots on every page, including pages with a hidden
            // navigation bar. A pushed event can add both controls without changing the route.
            let status: CGFloat = wide ? 148 : sideways ? 32 : 196
            let reserved = status + 2 * 60
            // Search has no system toolbar. With the keyboard up, keep the account and switch
            // reachable above it while leaving space for status.
            let available = height + safeTop - bottom - 2 * (Self.target + Self.spacing)
            start = searching ? max(status, min(reserved, available)) : reserved
        }
        top = max(0, start - safeTop)
    }

    /// The account, service, both conversation arrows, search, compose and a small flexible gap.
    public static func fitsBothArrows(height: CGFloat) -> Bool {
        height >= 5 * target + primary + 7 * spacing
    }
}

/// Horizontal geometry for the iPhone / iPhone Duo shell, accounting for asymmetric safe-area cutouts
/// (e.g. closed Duo trailing status column, medium 30..<56pt cutouts, and landscape left/right cutouts)
/// so content + rail never overflow `size.width` or double-pad cutout sides.
public struct PhoneRailGeometry: Equatable, Sendable {
    public let inColumn: Bool
    public let sideways: Bool
    public let showsRail: Bool
    public let railWidth: CGFloat
    /// Negative trailing outset pushing the rail into the trailing safe-area column when `inColumn == true`.
    public let railTrailingOutset: CGFloat
    /// Horizontal space consumed by the rail inside the safe-area width.
    public let railContentDeduction: CGFloat
    public let leadingMargin: CGFloat
    public let trailingMargin: CGFloat
    public let marginTop: CGFloat
    public let marginBottom: CGFloat
    public let contentWidth: CGFloat

    public init(size: CGSize, safeLeading: CGFloat, safeTrailing: CGFloat, wide: Bool, screenSize: CGSize = .zero) {
        let effective = screenSize == .zero ? size : screenSize
        inColumn = safeTrailing - safeLeading > 30
        sideways = effective.width > effective.height
        showsRail = inColumn || sideways
        railWidth = inColumn ? max(56, safeTrailing) : (showsRail ? 68 : 0)
        railTrailingOutset = inColumn ? safeTrailing : 0
        railContentDeduction = showsRail ? max(0, railWidth - railTrailingOutset) : 0

        let baseH: CGFloat = showsRail && wide ? 20 : (wide ? 12 : 0)
        if wide {
            leadingMargin = safeLeading > 0 ? min(baseH, max(4, baseH - safeLeading)) : baseH
            trailingMargin = showsRail ? 0 : (safeTrailing > 0 ? min(baseH, max(4, baseH - safeTrailing)) : baseH)
        } else {
            leadingMargin = 0
            trailingMargin = 0
        }
        marginTop = showsRail && wide ? 12 : (wide ? 4 : 0)
        marginBottom = showsRail && wide ? 8 : (wide ? 4 : 0)
        contentWidth = max(0, size.width - leadingMargin - trailingMargin - railContentDeduction)
    }
}

/// Pure iPhone / Duo layout helpers shared between UI and unit tests.
public enum PhoneTimelineLayout: Sendable {
    /// Hides an hour-axis label (`1..<24`) when the current-time pill on today's timeline would overlap it.
    /// At normal zoom this suppresses labels within ±15 minutes of `nowHours`; when zoomed out it scales slightly
    /// (up to 25 minutes) so the 16pt current-time badge still never collides with an adjacent hour label.
    public static func hidesHourLabel(_ hour: Int, nowHours: Double?, hourHeight: CGFloat = 60, thresholdMinutes: Double = 15) -> Bool {
        guard hour > 0, hour < 24, let nowHours else { return false }
        let pixelWindow = min(25.0, (15.0 / max(Double(hourHeight), 1.0)) * 60.0)
        let threshold = max(thresholdMinutes, pixelWindow)
        return abs(Double(hour) - nowHours) * 60.0 <= threshold
    }

    /// Bottom content inset for the inbox list so rows never sit under bottom chrome or waste empty space when the rail is shown.
    public static func listBottomInset(selecting: Bool, wide: Bool, railShown: Bool, hasSplits: Bool) -> CGFloat {
        if selecting { return 84 }
        if !wide && !railShown { return hasSplits ? 136 : 96 }
        return hasSplits ? 68 : 16
    }

    /// Whether the list has persistent bottom chrome needing `BarGround` backing.
    public static func showsBarGround(selecting: Bool, wide: Bool, railShown: Bool, hasSplits: Bool) -> Bool {
        selecting || hasSplits || (!wide && !railShown)
    }
}
