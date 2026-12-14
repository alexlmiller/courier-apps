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
