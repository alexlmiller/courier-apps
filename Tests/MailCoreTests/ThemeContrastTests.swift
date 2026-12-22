import Foundation
import Observation
import Synchronization
import Testing
@testable import MailUI

/// Text in the theme reads in light and dark, and with Increase Contrast: 4.5 to 1 for text (WCAG 2 AA), 3 to 1 for
/// the deliberately quiet grays and for controls, which Increase Contrast then raises to 4.5.
@Suite struct ThemeContrastTests {
    static let modes = [(false, false), (true, false), (false, true), (true, true)]

    func check(_ text: Swatch, on grounds: [Swatch], _ need: Double, high needHigh: Double? = nil, _ name: String) {
        for (dark, high) in Self.modes {
            for g in grounds {
                let r = Contrast.ratio(text.rgb(dark: dark, high: high), g.rgb(dark: dark, high: high))
                let n = high ? (needHigh ?? need) : need
                #expect(r >= n, "\(name) \(dark ? "dark" : "light")\(high ? " high" : ""): \(r) < \(n)")
            }
        }
    }

    @Test(arguments: MailTheme.allCases) func textReads(_ theme: MailTheme) {
        let colors = theme.palette
        let surfaces = [colors.ground, colors.card, colors.page, colors.raised]
        check(colors.ink, on: surfaces + [colors.panel, colors.fill, colors.selection, colors.tabOn, colors.focus, colors.mark], 4.5, "ink")
        check(colors.emphasis, on: [colors.ground, colors.panel, colors.tabOn], 4.5, "emphasis")
        check(colors.accent, on: [colors.ground, colors.card], 4.5, "accent")
        check(colors.danger, on: surfaces, 4.5, "danger")
        check(colors.good, on: surfaces, 4.5, "good")
        check(colors.warning, on: surfaces, 4.5, "warning")
        check(colors.free, on: surfaces, 4.5, "free")
        check(colors.label, on: [colors.ground, colors.card], 4.5, "label")
        check(colors.beaconInk, on: [colors.beacon], 4.5, "beacon")
        check(colors.onPrimary, on: [colors.primary], 4.5, "primary button")
        check(colors.onStrip, on: [colors.strip], 4.5, "strip")
        check(colors.stripSecondary, on: [colors.strip], 4.5, "strip secondary")
        check(colors.stripAction, on: [colors.strip], 4.5, "Undo")
        check(colors.onStripButton, on: [colors.onStrip], 4.5, "strip button")
        check(colors.onAccent, on: colors.accounts, 4.5, "account letter")
        check(colors.onAlarm, on: [colors.alarm], 4.5, "now pill")
        check(colors.onAccent, on: [colors.label], 4.5, "label chip")
        check(colors.onAccent, on: [colors.swipeArchive, colors.swipeSnooze, colors.swipeDelete, colors.swipeRead, colors.swipeStar], 3.0, "swipe actions")
    }

    @Test(arguments: MailTheme.allCases) func quietTextReadsAndIncreaseContrastRaisesIt(_ theme: MailTheme) {
        let colors = theme.palette
        let surfaces = [colors.ground, colors.card, colors.page]
        check(colors.secondary, on: surfaces + [colors.panel, colors.fill], 3, high: 4.5, "secondary")
        check(colors.tertiary, on: surfaces, 3, high: 4.5, "tertiary")
        for (dark, _) in Self.modes {
            #expect(colors.secondary.rgb(dark: dark, high: true) != colors.secondary.rgb(dark: dark), "Increase Contrast changes secondary")
            #expect(colors.hairline.rgb(dark: dark, high: true) != colors.hairline.rgb(dark: dark), "Increase Contrast changes hairlines")
        }
    }

    @Test(arguments: MailTheme.allCases) func controlsShow(_ theme: MailTheme) {
        let colors = theme.palette
        check(colors.switchOn, on: [colors.ground, colors.card], 3, "switch on")
        check(colors.raisedEdge, on: [colors.ground], 1.2, high: 3, "raised edge")
        check(colors.stripEdge, on: [colors.ground], 1, "strip edge")
        // In dark the strip is lighter than the ground, so its outline must show against the ground.
        #expect(Contrast.ratio(colors.stripEdge.dark, colors.ground.dark) >= 1.5)
    }

    @Test(arguments: MailTheme.allCases) func quickAddTintsCarryInk(_ theme: MailTheme) {
        let colors = theme.palette
        for (k, t) in CalendarText.tints { check(colors.ink, on: [t], 4.5, "quick add \(k)") }
    }

    /// Event text in its calendar's color, over the block's fill: Google Calendar's palette plus the accent.
    @Test(arguments: MailTheme.allCases) func calendarEventTextReads(_ theme: MailTheme) {
        let colors = theme.palette
        let palette: [UInt32] = [0x039be5, 0x7986cb, 0x33b679, 0x8e24aa, 0xe67c73, 0xf6bf26, 0xf4511e, 0x616161, 0x3f51b5,
                                 0x0b8043, 0xd50000, 0x795548, 0xa79b8e, 0xb39ddb, 0x9e69af, 0xc0ca33, 0x4285f4, 0xffffff, 0x000000,
                                 colors.accent.light]
        for base in palette {
            for (dark, high) in Self.modes {
                let fill = CalendarText.fillRGB(base, dark: dark, ground: colors.ground)
                let ink = CalendarText.inkRGB(base, dark: dark, high: high, ground: colors.ground)
                let r = Contrast.ratio(ink, fill)
                #expect(r >= (high ? 7 : 4.5), "calendar \(String(base, radix: 16)) \(dark ? "dark" : "light"): \(r)")
                // An event you have not answered sits on the ground, which reads at least as well.
                #expect(Contrast.ratio(ink, colors.ground.rgb(dark: dark)) >= 4.5)
            }
            let solid = CalendarText.onSolidRGB(base)
            #expect(Contrast.ratio(solid, base) >= 3, "solid \(String(base, radix: 16))")
        }
    }

    @Test func cleanKeepsOriginalSurfacesAndBothKeepMessageColors() {
        let clean = MailTheme.clean.palette, vellum = MailTheme.vellum.palette
        #expect(clean.ground == Swatch(0xffffff, 0x1c1c1e))
        #expect(clean.panel == clean.ground)
        #expect(clean.unreadDot.light == 0xb4bdcf)
        #expect(vellum.ground != clean.ground)
        #expect(vellum.mailCard == clean.mailCard)
        #expect(vellum.onMailCard == clean.onMailCard)
        #expect(vellum.accent != clean.accent)
        #expect(vellum.accounts != clean.accounts)
    }

    @Test @MainActor func preferenceDefaultsToVellumAndPersistsChanges() throws {
        let suite = "courier.tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = ThemePreference(defaults: defaults)
        #expect(preference.value == .vellum)
        let changed = Mutex(false)
        withObservationTracking {
            _ = preference.value
        } onChange: {
            changed.withLock { $0 = true }
        }
        preference.select(.clean, defaults: defaults)
        #expect(changed.withLock { $0 })
        #expect(preference.value == .clean)
        #expect(ThemePreference(defaults: defaults).value == .clean)
        preference.select(.vellum, defaults: defaults)
        #expect(defaults.string(forKey: ThemePreference.key) == "Vellum")
        defaults.set("unknown", forKey: ThemePreference.key)
        #expect(ThemePreference(defaults: defaults).value == .vellum)
    }
}
