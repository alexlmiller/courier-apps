import Foundation

/// The phone remembers the number of hours on screen, so the same setting works after a fold or rotation.
public struct CalendarTimeline: Equatable, Sendable {
    public static let defaultHours = 10.0
    public static let inset = 8.0
    public let hours: Double
    public let hourHeight: Double
    public let height: Double

    public init(height: Double, hours: Double) {
        self.height = max(1, height)
        self.hours = hours.isFinite ? min(16, max(4, hours)) : Self.defaultHours
        hourHeight = max(1, self.height - 2 * Self.inset) / self.hours
    }

    /// The proportion of the scrollable range above the first visible whole hour.
    public func initialAnchor(hour: Double) -> Double {
        min(1, max(0, hour.rounded(.down) / (24 - hours)))
    }

    public func offset(hour: Double, at y: Double) -> Double {
        let end = max(0, 24 * hourHeight + 2 * Self.inset - height)
        return min(end, max(0, hour * hourHeight + Self.inset - y))
    }

    public func hour(offset: Double, at y: Double) -> Double {
        (offset + y - Self.inset) / hourHeight
    }

    /// A short event can borrow empty space for a title and a tap target. Split free space equally,
    /// never extending into the time occupied by the neighboring event.
    public struct Slot: Sendable, Identifiable {
        public let block: CalendarGrid.Block
        public var id: String { block.id }
        let lower, upper: Double

        public func target(hourHeight h: Double) -> Range<Double> {
            let top = block.top * h, bottom = block.bottom * h
            let height = min((upper - lower) * h, max(44, bottom - top))
            let start = min(upper * h - height, max(lower * h, (top + bottom - height) / 2))
            return start..<(start + height)
        }
    }

    /// Layout already orders blocks by day and start. Bound the extra space conservatively even when
    /// the number of parallel columns changes. No regrouping or remeasuring events during a pinch.
    public static func slots(_ blocks: [CalendarGrid.Block]) -> [Slot] {
        var until = 0.0, day = -1
        return blocks.indices.map { i in
            let b = blocks[i]
            if day != b.day { day = b.day; until = 0 }
            let lower = until == 0 ? 0 : min(b.top, (until + b.top) / 2)
            until = max(until, b.bottom)
            let upper = i + 1 < blocks.count && blocks[i + 1].day == day
                ? max(b.bottom, (b.bottom + blocks[i + 1].top) / 2) : 24
            return Slot(block: b, lower: lower, upper: upper)
        }
    }
}
