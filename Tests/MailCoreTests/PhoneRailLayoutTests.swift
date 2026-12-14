import Testing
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
}
