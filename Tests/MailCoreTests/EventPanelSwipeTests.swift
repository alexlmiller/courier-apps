import Foundation
import Testing
@testable import MailUI

@Suite struct EventPanelSwipeTests {
    @Test func closeOnDeliberateDragOrOutwardFlick() {
        var drag = EventPanelDrag()
        drag.update(x: 18, y: 2)
        drag.update(x: 125, y: 4)
        #expect(drag.offset == 125)
        #expect(drag.shouldClose(width: 360, x: 125, y: 4, predictedX: 125))
        #expect(drag.shouldClose(width: 390, x: 56, y: 12, predictedX: 220))
        #expect(!drag.shouldClose(width: 390, x: 56, y: 12, predictedX: 80))
        #expect(!drag.shouldClose(width: 390, x: 19, y: 0, predictedX: 250))
        drag.update(x: -25, y: 6)
        #expect(drag.offset == 0)
        #expect(!drag.shouldClose(width: 390, x: -25, y: 6, predictedX: -90))
    }

    @Test func verticalScrollingAndInwardSwipesStayInThePanel() {
        for first in [(3, 18), (15, -15), (-20, 0)] {
            var drag = EventPanelDrag()
            drag.update(x: CGFloat(first.0), y: CGFloat(first.1))
            drag.update(x: 180, y: 5)
            #expect(drag.offset == 0)
            #expect(!drag.shouldClose(width: 360, x: 180, y: 5, predictedX: 250))
        }
    }
}
