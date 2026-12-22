import MailCore
import SwiftUI
import Synchronization
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// One color in both appearances, with stronger values for Increase Contrast where the plain ones are too faint.
public struct Swatch: Sendable, Equatable {
    public let light: UInt32, dark: UInt32
    public let lightHigh: UInt32, darkHigh: UInt32

    public init(_ light: UInt32, _ dark: UInt32, high: (UInt32, UInt32)? = nil) {
        self.light = light
        self.dark = dark
        lightHigh = high?.0 ?? light
        darkHigh = high?.1 ?? dark
        color = Theme.dynamic(light, dark, high: high)
    }

    public func rgb(dark isDark: Bool, high: Bool = false) -> UInt32 {
        switch (isDark, high) {
        case (false, false): light
        case (true, false): dark
        case (false, true): lightHigh
        case (true, true): darkHigh
        }
    }

    /// Build the platform color only once, even when a scrolling row repeatedly reads a token.
    public let color: Color

    public static func == (lhs: Self, rhs: Self) -> Bool {
        (lhs.light, lhs.dark, lhs.lightHigh, lhs.darkHigh) == (rhs.light, rhs.dark, rhs.lightHigh, rhs.darkHigh)
    }
}

public enum MailTheme: String, CaseIterable, Sendable {
    case vellum = "Vellum"
    case clean = "Clean"

    public var palette: Theme.Palette { self == .vellum ? Self.paper : Self.plain }
    private static let paper = Theme.Palette(.vellum)
    private static let plain = Theme.Palette(.clean)
}

/// A single device preference shared by every window and account. Color resolvers can run
/// off the main thread. SwiftUI observes reads without replacing the view or losing draft state.
@Observable final class ThemePreference: Sendable {
    static let key = "mailTheme"
    static let shared = ThemePreference()
    private let selection: Mutex<MailTheme>

    init(defaults: UserDefaults = .standard) {
        selection = Mutex(defaults.string(forKey: Self.key).flatMap(MailTheme.init(rawValue:)) ?? .vellum)
    }

    var value: MailTheme {
        access(keyPath: \.value)
        return selection.withLock { $0 }
    }

    @MainActor func select(_ theme: MailTheme, defaults: UserDefaults = .standard) {
        guard theme != value else { return }
        withMutation(keyPath: \.value) {
            selection.withLock { $0 = theme }
            defaults.set(theme.rawValue, forKey: Self.key)
        }
    }
}

public enum Theme {
    public static var current: MailTheme { ThemePreference.shared.value }
    public static var titleDesign: Font.Design { current == .vellum ? .serif : .default }
    public static var S: Palette { current.palette }

    /// A shared, immutable set of colors for each theme, including both appearances and Increase Contrast.
    public final class Palette: Sendable {
        public let ground: Swatch
        public let panel: Swatch
        public let ink: Swatch
        public let secondary: Swatch
        public let tertiary: Swatch
        public let emphasis: Swatch
        public let unreadDot: Swatch
        public let page: Swatch
        public let card: Swatch
        public let raised: Swatch
        public let raisedEdge: Swatch
        public let hairline: Swatch
        public let rowRule: Swatch
        public let cardRule: Swatch
        public let chipEdge: Swatch
        public let focus: Swatch
        public let tabOn: Swatch
        public let selection: Swatch
        public let fill: Swatch
        public let edge: Swatch
        public let primary: Swatch
        public let onPrimary: Swatch
        public let star: Swatch
        public let offHours: Swatch
        public let accent: Swatch
        public let label = Swatch(0x5b53c9, 0x8a84e8)
        public let mark = Swatch(0xfff1b8, 0x5a4500)
        public let beacon = Swatch(0xfff7e0, 0x3a3000)
        public let beaconEdge = Swatch(0xe3b93c, 0x8a6d12)
        public let beaconInk = Swatch(0x5a3a00, 0xf3d27a)
        public let strip = Swatch(0x1d1d1f, 0x2c2c2e)
        public let onStrip = Swatch(0xffffff, 0xffffff)
        public let stripSecondary = Swatch(0xbababf, 0xbababf)
        public let stripAction: Swatch
        public let stripEdge = Swatch(0x1d1d1f, 0x48484d)
        public let onStripButton = Swatch(0x1d1d1f, 0x1d1d1f)
        public let mailCard = Swatch(0xffffff, 0xffffff)
        public let onMailCard = Swatch(0x111111, 0x111111)
        public let danger = Swatch(0xb42318, 0xff6b5e)
        public let alarm = Swatch(0xd92d20, 0xff5a4e)
        public let good = Swatch(0x1a7f37, 0x4cc26a)
        public let warning = Swatch(0x9a5b00, 0xf0a640)
        public let free = Swatch(0x0d7f59, 0x45c99a)
        public let switchOn = Swatch(0x1f9d47, 0x34c759)
        public let scrim = Swatch(0x000000, 0x000000)
        public let onAccent: Swatch
        public let accounts: [Swatch]
        public let onAlarm = Swatch(0xffffff, 0x1a0503)
        public let swipeArchive: Swatch
        public let swipeSnooze: Swatch
        public let swipeDelete: Swatch
        public let swipeRead: Swatch
        public let swipeStar: Swatch

        fileprivate init(_ theme: MailTheme) {
            switch theme {
            case .clean:
                #if os(macOS)
                ink = Swatch(0x1d1d1f, 0xe8e8ea, high: (0x000000, 0xffffff))
                secondary = Swatch(0x5c5c61, 0x9a9aa0, high: (0x3a3a3e, 0xc4c4ca))
                #else
                ink = Swatch(0x111113, 0xf2f2f4, high: (0x000000, 0xffffff))
                secondary = Swatch(0x8a8a8e, 0x8e8e93, high: (0x5c5c61, 0xb4b4ba))
                #endif
                ground = Swatch(0xffffff, 0x1c1c1e)
                page = Swatch(0xf5f5f7, 0x161618)
                card = Swatch(0xffffff, 0x232326)
                raised = Swatch(0xffffff, 0x2c2c2e)
                hairline = Swatch(0xececef, 0x2c2c2e, high: (0xb8b8be, 0x5a5a60))
                rowRule = Swatch(0xe1e1e5, 0x3a3a3d, high: (0xa8a8ae, 0x67676d))
                cardRule = Swatch(0xf0f0f2, 0x2f2f33, high: (0xb8b8be, 0x5a5a60))
                chipEdge = Swatch(0xc4c7c5, 0x4a4a4f, high: (0x8a8a90, 0x8a8a90))
                focus = Swatch(0xf2f6fe, 0x1f2a3d)
                tabOn = Swatch(0xeef1f6, 0x2c2f36, high: (0xdde3ee, 0x3a3f4a))
                fill = Swatch(0xf4f4f6, 0x2a2a2d, high: (0xe6e6ea, 0x38383c))
                selection = Swatch(0xf3f5f9, 0x26292f, high: (0xe2e7f0, 0x353a44))
                unreadDot = Swatch(0xb4bdcf, 0x7a8396, high: (0x6b7385, 0x9aa3b5))
                edge = Swatch(0xd9d9de, 0x45454a, high: (0x8a8a90, 0x8a8a90))
                tertiary = Swatch(0x8a8a90, 0x75757b, high: (0x5f5f65, 0xa4a4aa))
                primary = Swatch(0x1d1d1f, 0xf2f2f4)
                onPrimary = Swatch(0xffffff, 0x1d1d1f)
                offHours = Swatch(0xf9f9f9, 0x212123)
                star = Swatch(0xc26a00, 0xf5a524)
                raisedEdge = Swatch(0xe4e4e8, 0x3c3c41, high: (0x8a8a90, 0x8a8a90))
                panel = ground
                emphasis = ink
                accent = Swatch(0x2563eb, 0x5b8cff, high: (0x1d4ed8, 0x8cb0ff))
                stripAction = Swatch(0x8cb5ff, 0x8cb5ff)
                onAccent = Swatch(0xffffff, 0x0b1530)
                accounts = [accent, Swatch(0x0f766e, 0x2bb3a6), Swatch(0x7c3aed, 0xa78bfa), Swatch(0xc2410c, 0xfb923c)]
                swipeArchive = good
                swipeSnooze = Swatch(0x7c3aed, 0xa78bfa)
                swipeDelete = danger
                swipeRead = accent
                swipeStar = star
            case .vellum:
                ground = Swatch(0xfffdf8, 0x1e1d1b)
                panel = Swatch(0xf5f1e8, 0x292723)
                ink = Swatch(0x302c27, 0xf3eee4, high: (0x000000, 0xffffff))
                secondary = Swatch(0x746d63, 0xb9afa2, high: (0x494138, 0xd6cfc5))
                tertiary = Swatch(0x837c73, 0x999085, high: (0x5b554e, 0xbeb4aa))
                emphasis = Swatch(0x984324, 0xf4a674, high: (0x773016, 0xffc398))
                unreadDot = Swatch(0xc1673a, 0xf09e72, high: (0x8f3614, 0xffc398))
                page = Swatch(0xf8f5ee, 0x1c1a19)
                card = Swatch(0xfffefa, 0x282622)
                raised = Swatch(0xfffef9, 0x35312c)
                raisedEdge = Swatch(0xe1dbd1, 0x474139, high: (0x83786b, 0x9f9283))
                hairline = Swatch(0xe3ddd1, 0x433e37, high: (0xa69b8d, 0x756c60))
                rowRule = Swatch(0xded8cd, 0x464039, high: (0xa69b8d, 0x756c60))
                cardRule = Swatch(0xebe6dc, 0x453f39, high: (0xb6aea1, 0x756c60))
                chipEdge = Swatch(0xcbc1b4, 0x5a524b, high: (0x85786b, 0x9f9283))
                focus = Swatch(0xf7eee0, 0x403427)
                tabOn = Swatch(0xf2e5d7, 0x433328, high: (0xeedbc5, 0x47372b))
                selection = Swatch(0xf5eee2, 0x3c332b, high: (0xeadfcb, 0x4b4033))
                fill = Swatch(0xf1ede4, 0x3b3732, high: (0xe6dfd4, 0x45413b))
                edge = Swatch(0xd8d0c4, 0x534c44, high: (0x83786b, 0x9f9283))
                primary = Swatch(0x41392f, 0xf0e2cd)
                onPrimary = Swatch(0xfffdf8, 0x25211c)
                star = Swatch(0xb87621, 0xefae62)
                offHours = Swatch(0xf8f5ee, 0x272521)
                accent = emphasis
                stripAction = Swatch(0xf4a674, 0xf4a674)
                onAccent = Swatch(0xffffff, 0x1d1612)
                accounts = [accent, Swatch(0x0f766e, 0x44bfa8), Swatch(0x6d4799, 0xb595e8), Swatch(0x9a5b00, 0xf0a640)]
                swipeArchive = Swatch(0x2b6e49, 0x5dc488)
                swipeSnooze = Swatch(0x9a5b00, 0xf0a640)
                swipeDelete = danger
                swipeRead = Swatch(0x5e5449, 0xb6a899)
                swipeStar = star
            }
        }
    }

    public static var panel: Color { S.panel.color }
    public static var emphasis: Color { S.emphasis.color }
    public static var ink: Color { S.ink.color }
    public static var secondary: Color { S.secondary.color }
    public static var accent: Color { S.accent.color }
    public static var ground: Color { S.ground.color }
    /// The grey a conversation sits on, under its white message cards (Mac).
    public static var page: Color { S.page.color }
    public static var card: Color { S.card.color }
    /// Controls floating over the ground, such as the iPhone's bottom pills: lighter than the ground in dark
    /// appearance, where a shadow does not show. Give them `raisedEdge` too.
    public static var raised: Color { S.raised.color }
    /// The outline of anything raised: panels, the floating composer, banners. Shadows do not show in dark.
    public static var raisedEdge: Color { S.raisedEdge.color }
    public static var hairline: Color { S.hairline.color }
    /// The rule between the iPhone's thread rows: plainer than a hairline, so each thread reads as its own.
    public static var rowRule: Color { S.rowRule.color }
    /// The rules inside a card, such as between the composer's fields and its text.
    public static var cardRule: Color { S.cardRule.color }
    /// A recipient chip's outline.
    public static var chipEdge: Color { S.chipEdge.color }
    public static var focus: Color { S.focus.color }
    public static var tabOn: Color { S.tabOn.color }
    public static var fill: Color { S.fill.color }
    public static var label: Color { S.label.color }
    /// A search term where it appears in a result.
    public static var mark: Color { S.mark.color }
    public static var beacon: Color { S.beacon.color }
    public static var beaconEdge: Color { S.beaconEdge.color }
    public static var beaconInk: Color { S.beaconInk.color }
    /// The selected or focused row on the Mac.
    public static var selection: Color { S.selection.color }
    /// The unread mark.
    public static var unreadDot: Color { S.unreadDot.color }
    /// A label's outline and a quiet control's edge.
    public static var edge: Color { S.edge.color }
    /// A tab's count and other quieter-than-secondary text.
    public static var tertiary: Color { S.tertiary.color }
    /// Primary buttons invert in dark mode.
    public static var primary: Color { S.primary.color }
    public static var onPrimary: Color { S.onPrimary.color }
    /// The dark strip of toasts, the sign-in code and the next meeting, in both appearances. Its text is `onStrip`,
    /// quieter text `stripSecondary`, a link in it (Undo) `stripAction`, and its outline `stripEdge`.
    public static var strip: Color { S.strip.color }
    public static var onStrip: Color { S.onStrip.color }
    public static var stripSecondary: Color { S.stripSecondary.color }
    public static var stripAction: Color { S.stripAction.color }
    public static var stripEdge: Color { S.stripEdge.color }
    /// Text on the white button inside a strip (Copy, Join).
    public static var onStripButton: Color { S.onStripButton.color }
    /// Designed mail's card, white in both appearances (`MailDocument.original`), and the text on it.
    public static var mailCard: Color { S.mailCard.color }
    public static var onMailCard: Color { S.onMailCard.color }
    public static var danger: Color { S.danger.color }
    /// A red mark for something wrong or firing.
    public static var alarm: Color { S.alarm.color }
    public static var good: Color { S.good.color }
    /// Something that needs a look but is not wrong: offline, held sends, a busy time.
    public static var warning: Color { S.warning.color }
    /// A free time in the calendar.
    public static var free: Color { S.free.color }
    /// A switch that is on uses the theme green in both appearances.
    public static var switchOn: Color { S.switchOn.color }
    /// Text on an accent or account-colored fill: white on light, near-black on the lighter dark-appearance fills.
    public static var onAccent: Color { S.onAccent.color }
    /// Text on the alarm red (the now pill).
    public static var onAlarm: Color { S.onAlarm.color }
    /// The calendar's hours outside working hours.
    public static var offHours: Color { S.offHours.color }
    /// A starred thread's mark and swipe.
    public static var star: Color { S.star.color }
    /// Behind a sheet or pop-up.
    public static var scrim: Color { S.scrim.color }
    /// Account colors, in sign-in order.
    public static var accounts: [Color] { S.accounts.map(\.color) }
    /// Semantic swipe tints shared across Mac and iPhone.
    public static var swipeArchive: Color { S.swipeArchive.color }
    public static var swipeSnooze: Color { S.swipeSnooze.color }
    public static var swipeDelete: Color { S.swipeDelete.color }
    public static var swipeRead: Color { S.swipeRead.color }
    public static var swipeStar: Color { S.swipeStar.color }

    static func dynamic(_ light: UInt32, _ dark: UInt32, high: (UInt32, UInt32)? = nil) -> Color {
        @Sendable func rgb(dark isDark: Bool, high increased: Bool) -> UInt32 {
            if increased, let high { return isDark ? high.1 : high.0 }
            return isDark ? dark : light
        }
        #if os(macOS)
        return Color(nsColor: NSColor(name: nil) { a in
            let m = a.bestMatch(from: [.darkAqua, .aqua, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua])
            let dark = m == .darkAqua || m == .accessibilityHighContrastDarkAqua
            let high = m == .accessibilityHighContrastAqua || m == .accessibilityHighContrastDarkAqua
            return NSColor(rgb: rgb(dark: dark, high: high))
        })
        #else
        return Color(uiColor: UIColor { t in
            UIColor(rgb: rgb(dark: t.userInterfaceStyle == .dark, high: t.accessibilityContrast == .high))
        })
        #endif
    }
}

public extension View {
    /// The dark strip of toasts, the next meeting and the sign-in code: an outline that shows in dark, where the
    /// shadow does not.
    func stripSurface<S: InsettableShape>(_ shape: S) -> some View {
        background(Theme.strip, in: shape)
            .overlay(shape.strokeBorder(Theme.stripEdge, lineWidth: 1))
            .shadow(color: Theme.scrim.opacity(0.18), radius: 12, y: 4)
    }

    /// A surface floating over the ground (banner, panel, composer card), outlined so it shows in dark.
    func raisedSurface<S: InsettableShape>(_ shape: S) -> some View {
        background(Theme.raised, in: shape).overlay(shape.strokeBorder(Theme.raisedEdge, lineWidth: 1))
    }
}

/// Switches in the theme's on color. The iPhone's root tint is the ink, which is white in dark appearance and would
/// draw an on switch white on white.
public struct ThemedSwitch: ToggleStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration).toggleStyle(.switch).tint(Theme.switchOn)
    }
}

/// Contrast between two colors as WCAG 2 measures it, for the tests and for colors worked out at run time.
public enum Contrast {
    public static func luminance(_ rgb: UInt32) -> Double {
        func lin(_ v: UInt32) -> Double {
            let c = Double(v & 0xff) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(rgb >> 16) + 0.7152 * lin(rgb >> 8) + 0.0722 * lin(rgb)
    }

    public static func ratio(_ a: UInt32, _ b: UInt32) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// `a` laid over `b` at `alpha`, as an opaque color.
    public static func blend(_ a: UInt32, over b: UInt32, _ alpha: Double) -> UInt32 {
        func ch(_ s: UInt32) -> UInt32 {
            let x = Double((a >> s) & 0xff), y = Double((b >> s) & 0xff)
            return UInt32((x * alpha + y * (1 - alpha)).rounded()) << s
        }
        return ch(16) | ch(8) | ch(0)
    }
}

/// The Mac's sizes in points (mail-refresh.md "Shared look"): 4 pt steps, so mail and calendar read as one app.
public enum Metrics {
    public static let rail: CGFloat = 56
    public static let gutter: CGFloat = 28
    public static let control: CGFloat = 28
    public static let panel: CGFloat = 292
    public static let reading: CGFloat = 792
    /// The Mac thread sheet (design.md "Layout").
    public static let sheet: CGFloat = 814
    /// The thread list's widest column when no right panel is open.
    public static let list: CGFloat = 960
    public static let chipRadius: CGFloat = 6
    public static let rowRadius: CGFloat = 8
    public static let stripRadius: CGFloat = 10
    public static let cardRadius: CGFloat = 12
}

/// How tall the Mac's rows are, set per device from ⌘K (design.md "Density").
public enum Density: String, CaseIterable, Sendable {
    case comfortable, compact

    public static let key = "rowDensity"

    @MainActor public static var current: Density {
        get { UserDefaults.standard.string(forKey: key).flatMap(Density.init(rawValue:)) ?? .comfortable }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    /// A thread row's height on the Mac.
    public var rowHeight: CGFloat { self == .compact ? 34 : 44 }
}

/// A key on a button, as the mockups draw it: `Compose  C`. `dark` for a key on a black button.
public struct ButtonKey: View {
    let key: String
    var dark = false
    public init(_ key: String, dark: Bool = false) { self.key = key; self.dark = dark }

    public var body: some View {
        Text(key).scaledFont(11).foregroundStyle(dark ? Theme.onPrimary.opacity(0.85) : Theme.secondary)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(dark ? Theme.onPrimary.opacity(0.16) : Theme.fill, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(dark ? Theme.onPrimary.opacity(0.22) : Theme.edge, lineWidth: 1))
    }
}

/// The black button: Compose, Send. It inverts in dark appearance (light button, dark text).
public struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            #if os(macOS)
            .scaledFont(13, weight: .medium)
            .padding(.horizontal, 12).frame(height: Metrics.control)
            #else
            .scaledFont(16, weight: .semibold)
            .padding(.horizontal, 18).frame(minHeight: 44)
            #endif
            .foregroundStyle(enabled ? Theme.onPrimary : Theme.tertiary)
            .background(enabled ? Theme.primary.opacity(configuration.isPressed ? 0.8 : 1) : Theme.fill, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
    }
}

/// A quiet outlined button for secondary actions.
public struct OutlineButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaledFont(13)
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 12).frame(height: Metrics.control)
            .background(configuration.isPressed ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.edge, lineWidth: 1))
            .contentShape(Rectangle())
    }
}

/// Text that follows the iPhone's text size setting. A size written in points is the size at the standard
/// setting, and it grows and shrinks as the text style nearest it does. The Mac has no such setting.
public enum TextSize {
    /// Past this, text stops growing: the largest accessibility sizes would need other layouts. The iPhone app's
    /// root caps it, and text that UIKit and WebKit draw (the composer's, a message's) takes its size from SwiftUI's.
    public static let largest = DynamicTypeSize.accessibility2

    /// The text style a size grows with. Titles grow less than small print, as the system's own text does.
    public static func style(for size: CGFloat) -> Font.TextStyle {
        switch size {
        case 26...: .title
        case 20..<26: .title3
        case 16..<20: .body
        case 14.5..<16: .subheadline
        case 12.5..<14.5: .footnote
        case 11.5..<12.5: .caption
        default: .caption2
        }
    }
}

/// The system font at a size that follows the text size setting (`TextSize`).
struct ScaledFont: ViewModifier {
    @ScaledMetric private var size: CGFloat
    private let weight: Font.Weight, design: Font.Design

    init(_ size: CGFloat, weight: Font.Weight, design: Font.Design) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: TextSize.style(for: size))
        self.weight = weight
        self.design = design
    }

    func body(content: Content) -> some View { content.font(.system(size: size, weight: weight, design: design)) }
}

public extension View {
    /// A tap target at least `side` points each way (44, the platform minimum) around what is drawn, which keeps
    /// its own size.
    func minTarget(_ side: CGFloat = 44) -> some View {
        frame(minWidth: side, minHeight: side).contentShape(Rectangle())
    }

    /// Widens what a tap reaches, to `side` points each way around a control drawn `width` by `height`, without
    /// moving anything. For small controls in tight rows on the iPhone; the Mac keeps its own sizes.
    func hitTarget(width: CGFloat, height: CGFloat, side: CGFloat = 44) -> some View {
        #if os(iOS)
        let h = max(0, (side - width) / 2), v = max(0, (side - height) / 2)
        return padding(.horizontal, h).padding(.vertical, v).contentShape(Rectangle())
            .padding(.horizontal, -h).padding(.vertical, -v)
        #else
        return contentShape(Rectangle())
        #endif
    }

    /// The system font at `size` points at the standard text size, growing and shrinking with the iPhone's text size
    /// setting. Only text inside a box of fixed size, such as a calendar grid cell or an avatar, keeps
    /// `.font(.system(size:))`.
    func scaledFont(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        modifier(ScaledFont(size, weight: weight, design: design))
    }
}

#if os(macOS)
extension NSColor {
    public convenience init(rgb: UInt32) {
        self.init(srgbRed: CGFloat((rgb >> 16) & 0xff) / 255, green: CGFloat((rgb >> 8) & 0xff) / 255, blue: CGFloat(rgb & 0xff) / 255, alpha: 1)
    }
}
#else
extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(red: CGFloat((rgb >> 16) & 0xff) / 255, green: CGFloat((rgb >> 8) & 0xff) / 255, blue: CGFloat(rgb & 0xff) / 255, alpha: 1)
    }
}
#endif

public enum Pasteboard {
    @MainActor public static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}

/// A key as the mockups draw it, with what it does beside it: `⌘K commands`.
public struct KeyHint: View {
    let keys: [String]
    let label: String

    public init(_ keys: String..., label: String) {
        self.keys = keys
        self.label = label
    }

    public var body: some View {
        HStack(spacing: 4) {
            ForEach(keys, id: \.self) { KeyCap($0) }
            Text(label).foregroundStyle(Theme.secondary)
        }
        .scaledFont(12)
        .fixedSize()
    }
}

public struct KeyCap: View {
    let key: String
    public init(_ key: String) { self.key = key }

    public var body: some View {
        Text(key)
            .scaledFont(11)
            .foregroundStyle(Theme.secondary)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Theme.fill.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.hairline.opacity(1.5), lineWidth: 1))
    }
}

/// An account's initial in its color. The current account gets a ring.
public struct AccountAvatar: View {
    let name: String
    let color: Color
    let current: Bool
    var size: CGFloat = 32
    /// New mail from people in the other accounts, shown as a dot.
    var badge = 0

    public init(name: String, color: Color, current: Bool, size: CGFloat = 32, badge: Int = 0) {
        self.name = name
        self.color = color
        self.current = current
        self.size = size
        self.badge = badge
    }

    /// The ring around the current account: its own color, as the artboards draw it.
    private var ringColor: Color { color }

    public var body: some View {
        Text(String(name.first.map(String.init) ?? "?").uppercased())
            .font(.system(size: size * 0.43, weight: .semibold))
            // Account colors are lighter in dark appearance, so the letter turns dark there.
            .foregroundStyle(Theme.onAccent)
            .frame(width: size, height: size)
            .background(color, in: Circle())
            .padding(4)
            .overlay { if current { Circle().strokeBorder(ringColor, lineWidth: 2) } }
            .overlay(alignment: .bottomTrailing) {
                if badge > 0 {
                    Circle().fill(Theme.good).frame(width: size * 0.34, height: size * 0.34)
                        .overlay(Circle().strokeBorder(Theme.ground, lineWidth: 2))
                }
            }
    }
}

extension AppState {
    /// An account's color: its place among the accounts.
    public func color(of model: AccountModel) -> Color {
        let i = models.firstIndex { $0.id == model.id } ?? 0
        #if os(iOS)
        if i == 0 { return Theme.ink }
        #endif
        return Theme.accounts[i % Theme.accounts.count]
    }
}

extension AccountModel {
    /// Unread people mail: the unread threads in the Important lane.
    public var importantUnread: Int { lanes.first { $0.id == "important" }?.unread ?? 0 }
}

/// How long ago, as the beacon says it: `just now`, `2 min ago`.
enum Ago {
    static func text(_ d: Date, now: Date = .now) -> String {
        let m = Int(now.timeIntervalSince(d) / 60)
        return m < 1 ? "just now" : "\(m) min ago"
    }
}

/// The sign-in code beacon (design.md "Beacons"): `Return` copies the code, `Esc` dismisses it. The Mac draws
/// the yellow strip of the Main artboard, the iPhone the black card of PhoneInbox.
public struct BeaconView: View {
    let beacon: Beacon
    let copy: () -> Void
    let dismiss: () -> Void
    @State private var copied = false

    public init(beacon: Beacon, copy: @escaping () -> Void, dismiss: @escaping () -> Void) {
        self.beacon = beacon
        self.copy = copy
        self.dismiss = dismiss
    }

    private var code: String { if case .code(let c) = beacon.kind { c } else { "" } }

    public var body: some View {
        #if os(macOS)
        // The black strip of the MailInbox artboard, the same shape as the iPhone's card.
        HStack(spacing: 14) {
            Text("\(beacon.sender) sign-in code · \(Ago.text(beacon.receivedAt))")
                .scaledFont(12.5).foregroundStyle(Theme.stripSecondary).lineLimit(1)
            Text(SignInCode.spaced(code)).scaledFont(16, weight: .semibold, design: .monospaced).tracking(2)
                .foregroundStyle(Theme.onStrip).textSelection(.enabled)
            Spacer(minLength: 8)
            Button(action: dismiss) {
                HStack(spacing: 6) { Text("Dismiss"); ButtonKey("esc", dark: true).environment(\.colorScheme, .light) }
                    .scaledFont(12).foregroundStyle(Theme.stripSecondary).padding(.horizontal, 6)
            }
            .buttonStyle(.plain)
            Button(action: doCopy) {
                HStack(spacing: 6) { Text(copied ? "Copied" : "Copy"); ButtonKey("↩").environment(\.colorScheme, .light) }
                    .scaledFont(13, weight: .semibold).foregroundStyle(Theme.onStripButton)
                    .padding(.horizontal, 12).frame(height: 28)
                    .background(Theme.onStrip, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
        .background(Theme.strip, in: RoundedRectangle(cornerRadius: Metrics.stripRadius))
        .overlay(RoundedRectangle(cornerRadius: Metrics.stripRadius).strokeBorder(Theme.stripEdge, lineWidth: 1))
        .onChange(of: beacon) { copied = false }
        #else
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text("\(beacon.sender) sign-in code · \(Ago.text(beacon.receivedAt))").scaledFont(12.5).foregroundStyle(Theme.stripSecondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                Text(SignInCode.spaced(code)).scaledFont(20, weight: .semibold, design: .monospaced).tracking(3)
            }
            Spacer(minLength: 8)
            Button(action: doCopy) {
                Text(copied ? "Copied" : "Copy").scaledFont(14.5, weight: .semibold).foregroundStyle(Theme.onStripButton)
                    .padding(.horizontal, 18).frame(height: 44).background(Theme.onStrip, in: Capsule())
            }
            .buttonStyle(.plain)
            Button(action: dismiss) {
                Image(systemName: "xmark").scaledFont(13, weight: .semibold).foregroundStyle(Theme.stripSecondary)
                    .frame(width: 32, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .foregroundStyle(Theme.onStrip)
        .padding(.leading, 16).padding(.trailing, 6).padding(.vertical, 10)
        .background(Theme.strip, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.stripEdge, lineWidth: 1))
        .contextMenu { Button("Dismiss", action: dismiss) }
        .onChange(of: beacon) { copied = false }
        #endif
    }

    private func doCopy() {
        copy()
        copied = true
    }
}

/// Facts the open message carries, above its body (design.md "Key facts"): a sign-in code (sure or probable)
/// and/or a login link (sign-in, verify, password reset, or confirm subscription), with one-tap copy/open.
public struct KeyFactsStrip: View {
    let code: String?
    let probableCode: Bool
    let loginLink: URL?
    let linkKind: String?
    let probableLink: Bool
    let onUse: (() -> Void)?
    @State private var copied = false
    @Environment(\.openURL) private var openURL

    public init(code: String) {
        self.code = code
        self.probableCode = false
        self.loginLink = nil
        self.linkKind = nil
        self.probableLink = false
        self.onUse = nil
    }

    public init(code: String? = nil, probableCode: Bool = false, loginLink: URL? = nil, linkKind: String? = nil,
                probableLink: Bool = false, onUse: (() -> Void)? = nil) {
        self.code = code
        self.probableCode = probableCode
        self.loginLink = loginLink
        self.linkKind = linkKind
        self.probableLink = probableLink
        self.onUse = onUse
    }

    private var linkLabel: String {
        switch linkKind {
        case "reset": probableLink ? "Possible password reset" : "Reset password"
        case "subscribe": "Confirm email"
        case "verify": probableLink ? "Possible verification link" : "Verification link"
        default: probableLink ? "Possible sign-in link" : "Sign-in link"
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let code {
                HStack(spacing: 8) {
                    #if os(macOS)
                    Text(probableCode ? "Possible code" : "Sign-in code").foregroundStyle(Theme.secondary)
                    #else
                    Text(probableCode ? "Possible code" : "Sign-in code").foregroundStyle(probableCode ? Theme.secondary : Theme.beaconInk)
                    #endif
                    Text(SignInCode.spaced(code)).scaledFont(14, weight: .semibold, design: .monospaced).tracking(1.5)
                        .foregroundStyle(Theme.ink).textSelection(.enabled)
                    Spacer(minLength: 8)
                    Button { Pasteboard.copy(code); copied = true; onUse?() } label: {
                        #if os(macOS)
                        HStack(spacing: 6) { Text(copied ? "Copied" : "Copy"); ButtonKey("⌘⇧C") }.foregroundStyle(Theme.ink)
                        #else
                        Text(copied ? "Copied" : "Copy").fontWeight(.semibold).foregroundStyle(probableCode ? Theme.ink : Theme.beaconInk)
                        #endif
                    }
                    .buttonStyle(.plain)
                }
            }
            if let loginLink {
                HStack(spacing: 8) {
                    #if os(macOS)
                    Text(linkLabel).foregroundStyle(Theme.secondary)
                    #else
                    Text(linkLabel).foregroundStyle(probableLink ? Theme.secondary : Theme.beaconInk)
                    #endif
                    if let host = loginLink.host {
                        Text(host).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    Button { openURL(loginLink); onUse?() } label: {
                        #if os(macOS)
                        Text("Open").foregroundStyle(Theme.ink)
                        #else
                        Text("Open").fontWeight(.semibold).foregroundStyle(probableLink ? Theme.ink : Theme.beaconInk)
                        #endif
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scaledFont(13)
        #if os(macOS)
        // The MailThread artboard's fact strip: a quiet gray card.
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: Metrics.stripRadius))
        .padding(.bottom, 14)
        #else
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background((probableCode && loginLink == nil) || (probableLink && code == nil) ? Theme.fill : Theme.beacon,
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(
            (probableCode && loginLink == nil) || (probableLink && code == nil) ? Theme.edge : Theme.beaconEdge, lineWidth: 1))
        #endif
        .onChange(of: code) { copied = false }
    }
}

/// Day groups for the list, as the mockups head them: Today, Yesterday, Earlier this week, then months.
@MainActor
public enum DayGroupTitle {
    private static let month: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMMM"); return f }()
    private static let monthYear: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMMMyyyy"); return f }()

    public static func title(_ d: Date, now: Date = .now) -> String {
        let cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) { return "Today" }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: y) { return "Yesterday" }
        if let start = cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: now)), d >= start { return "Earlier this week" }
        return cal.isDate(d, equalTo: now, toGranularity: .year) ? month.string(from: d) : monthYear.string(from: d)
    }
}
