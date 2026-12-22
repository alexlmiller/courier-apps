import CoreGraphics
import Testing
import MailCore
import MailUI

@Suite struct PhoneRailLayoutTests {
    @Test func statusAndTwoSystemButtonsStayClearOnEveryRoute() {
        let closed = PhoneRailLayout(statusColumn: true, wide: false, sideways: false,
                                     safeTop: 0, height: 644, searching: false)
        // In the closed portrait detail screen the lower edge of More was at y=282.
        #expect(closed.top >= 282 + 32)
        #expect(PhoneRailLayout.fitsBothArrows(height: 644 - closed.top - closed.bottom))
        let search = PhoneRailLayout(statusColumn: true, wide: false, sideways: false,
                                     safeTop: 0, height: 644, searching: true)
        #expect(search == closed)
        let open = PhoneRailLayout(statusColumn: true, wide: true, sideways: true,
                                   safeTop: 20, height: 610, searching: false)
        #expect(open.top + 20 >= 230 + 32)
        #expect(PhoneRailLayout.fitsBothArrows(height: 610 - open.top - open.bottom))
    }

    @Test func shortRailKeepsTheSwitchAndBottomActionWithinReach() {
        let short = PhoneRailLayout(statusColumn: true, wide: false, sideways: true,
                                    safeTop: 0, height: 432, searching: false)
        let room = 432 - short.top - short.bottom
        #expect(short.top >= 132 + 20)
        #expect(!PhoneRailLayout.fitsBothArrows(height: room))
        #expect(room >= 4 * PhoneRailLayout.target + PhoneRailLayout.primary + 6 * PhoneRailLayout.spacing)
        let opposite = PhoneRailLayout(statusColumn: false, wide: false, sideways: true,
                                       safeTop: 0, height: 432, searching: false)
        #expect(PhoneRailLayout.fitsBothArrows(height: 432 - opposite.top - opposite.bottom))
        let typing = PhoneRailLayout(statusColumn: true, wide: false, sideways: false,
                                     safeTop: 0, height: 372, searching: true)
        #expect(typing.top >= 196)
        #expect(372 - typing.top - typing.bottom >= 2 * PhoneRailLayout.target + PhoneRailLayout.spacing)
    }

    @Test func railGeometryHandlesMediumCutoutWithoutOverflow() {
        // Closed Duo portrait with a wide (>=56pt) trailing status column
        let wideColumn = PhoneRailGeometry(size: CGSize(width: 390, height: 644),
                                           safeLeading: 0, safeTrailing: 64, wide: false)
        #expect(wideColumn.inColumn)
        #expect(wideColumn.showsRail)
        #expect(wideColumn.railWidth == 64)
        #expect(wideColumn.railTrailingOutset == 64)
        #expect(wideColumn.railContentDeduction == 0)
        #expect(wideColumn.contentWidth == 390)

        // Edge case: 30 < safeTrailing < 56 requires the 56pt rail to borrow (56 - safeTrailing) from content
        let medium = PhoneRailGeometry(size: CGSize(width: 400, height: 644),
                                       safeLeading: 0, safeTrailing: 44, wide: false)
        #expect(medium.inColumn)
        #expect(medium.showsRail)
        #expect(medium.railWidth == 56)
        #expect(medium.railTrailingOutset == 44)
        #expect(medium.railContentDeduction == 12)
        #expect(medium.contentWidth == 388)
        #expect(medium.leadingMargin + medium.contentWidth + medium.trailingMargin + (medium.railWidth - medium.railTrailingOutset) == 400)
    }

    @Test func railGeometryHandlesAsymmetricLandscapeCutoutsAndOpenPortrait() {
        // Landscape with left cutout: leading margin collapses to 4pt instead of double-padding
        let leftCutout = PhoneRailGeometry(size: CGSize(width: 780, height: 420),
                                           safeLeading: 59, safeTrailing: 0, wide: true)
        #expect(!leftCutout.inColumn)
        #expect(leftCutout.sideways)
        #expect(leftCutout.showsRail)
        #expect(leftCutout.railWidth == 68)
        #expect(leftCutout.railContentDeduction == 68)
        #expect(leftCutout.leadingMargin == 4)
        #expect(leftCutout.trailingMargin == 0)
        #expect(leftCutout.contentWidth == 708)

        // Landscape with right cutout: rail sits in trailing column, leading keeps 20pt margin
        let rightCutout = PhoneRailGeometry(size: CGSize(width: 780, height: 420),
                                            safeLeading: 0, safeTrailing: 59, wide: true)
        #expect(rightCutout.inColumn)
        #expect(rightCutout.showsRail)
        #expect(rightCutout.railWidth == 59)
        #expect(rightCutout.railContentDeduction == 0)
        #expect(rightCutout.leadingMargin == 20)
        #expect(rightCutout.trailingMargin == 0)
        #expect(rightCutout.contentWidth == 760)

        // Open Duo portrait: no rail, symmetric margins and compact vertical chrome
        let openPortrait = PhoneRailGeometry(size: CGSize(width: 740, height: 860),
                                             safeLeading: 0, safeTrailing: 0, wide: true)
        #expect(!openPortrait.showsRail)
        #expect(openPortrait.railWidth == 0)
        #expect(openPortrait.leadingMargin == 12)
        #expect(openPortrait.trailingMargin == 12)
        #expect(openPortrait.marginTop == 4)
        #expect(openPortrait.contentWidth == 716)
    }

    @Test func currentTimePillSuppressesOverlappingHourLabels() {
        // 7:11 PM overlaps 7 PM (11 min <= 15 min) but leaves 6 PM and 8 PM visible
        let sevenEleven = 19.0 + 11.0 / 60.0
        #expect(PhoneTimelineLayout.hidesHourLabel(19, nowHours: sevenEleven, hourHeight: 60))
        #expect(!PhoneTimelineLayout.hidesHourLabel(18, nowHours: sevenEleven, hourHeight: 60))
        #expect(!PhoneTimelineLayout.hidesHourLabel(20, nowHours: sevenEleven, hourHeight: 60))

        // 6:48 PM overlaps 7 PM (12 min <= 15 min)
        let sixFortyEight = 18.0 + 48.0 / 60.0
        #expect(PhoneTimelineLayout.hidesHourLabel(19, nowHours: sixFortyEight, hourHeight: 60))
        #expect(!PhoneTimelineLayout.hidesHourLabel(18, nowHours: sixFortyEight, hourHeight: 60))

        // 7:30 PM clears both 7 PM and 8 PM
        #expect(!PhoneTimelineLayout.hidesHourLabel(19, nowHours: 19.5, hourHeight: 60))
        #expect(!PhoneTimelineLayout.hidesHourLabel(20, nowHours: 19.5, hourHeight: 60))

        // Zoomed out (36 pt/hr) widens the protection window up to 25 min so the 16pt pill still clears
        let sevenTwenty = 19.0 + 20.0 / 60.0
        #expect(!PhoneTimelineLayout.hidesHourLabel(19, nowHours: sevenTwenty, hourHeight: 60))
        #expect(PhoneTimelineLayout.hidesHourLabel(19, nowHours: sevenTwenty, hourHeight: 36))

        // Non-today timelines (nil) and midnight (hour 0) never suppress
        #expect(!PhoneTimelineLayout.hidesHourLabel(19, nowHours: nil, hourHeight: 60))
        #expect(!PhoneTimelineLayout.hidesHourLabel(0, nowHours: 0.05, hourHeight: 60))
    }

    @Test func listBottomInsetAndBarGroundRespectRailPresence() {
        // Narrow portrait without rail keeps room for bottom bar (+ splits when present)
        #expect(PhoneTimelineLayout.listBottomInset(selecting: false, wide: false, railShown: false, hasSplits: false) == 96)
        #expect(PhoneTimelineLayout.listBottomInset(selecting: false, wide: false, railShown: false, hasSplits: true) == 136)
        #expect(PhoneTimelineLayout.showsBarGround(selecting: false, wide: false, railShown: false, hasSplits: false))

        // When the side rail replaces the bottom bar, no phantom BarGround or 96pt/136pt dead space
        #expect(PhoneTimelineLayout.listBottomInset(selecting: false, wide: false, railShown: true, hasSplits: false) == 16)
        #expect(PhoneTimelineLayout.listBottomInset(selecting: false, wide: false, railShown: true, hasSplits: true) == 68)
        #expect(!PhoneTimelineLayout.showsBarGround(selecting: false, wide: false, railShown: true, hasSplits: false))
        #expect(PhoneTimelineLayout.showsBarGround(selecting: false, wide: false, railShown: true, hasSplits: true))

        // Multi-select always restores BarGround and action bar clearance
        #expect(PhoneTimelineLayout.listBottomInset(selecting: true, wide: false, railShown: true, hasSplits: false) == 84)
        #expect(PhoneTimelineLayout.showsBarGround(selecting: true, wide: false, railShown: true, hasSplits: false))
    }

    @Test func blockquoteAutoformatRecognizesGreaterThanPrefix() {
        #expect(ListRules.autoformatBlock("> ") == .quote)
    }
}
