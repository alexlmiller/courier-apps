#if os(iOS)
import MailCore
import SwiftUI

/// The height proposed here is just the scrollable grid, after the header, all-day events and safe
/// areas. Keep page and event layout outside this view so that a pinch only changes the drawing scale.
struct TimelineViewport<Content: View>: View {
    let cal: PhoneCalendar
    let openingHour: Double
    @ViewBuilder let content: (CGFloat) -> Content

    @State private var position = ScrollPosition()
    @State private var hours: Double?
    @GestureState private var pinching = false

    /// Scroll samples don't invalidate the page. Capture the starting time once, before the first resize.
    private final class Tracking {
        var offset = 0.0
        var pinch: (hours: Double, time: Double, y: Double)?
    }
    @State private var tracking = Tracking()

    var body: some View {
        GeometryReader { geo in
            let height = geo.size.height
            let saved = cal.defaults.object(forKey: PhoneCalendar.hoursKey) as? Double
            let scale = CalendarTimeline(height: height, hours: hours ?? saved ?? CalendarTimeline.defaultHours)
            ScrollView {
                content(scale.hourHeight)
                    .frame(height: 24 * scale.hourHeight)
                    .padding(.vertical, CalendarTimeline.inset)
            }
            // Navigation can mount the grid before it has a usable height. Anchor the initial
            // layout in hours so returning from Mail never applies a zero-height scroll request.
            .defaultScrollAnchor(UnitPoint(x: 0, y: scale.initialAnchor(hour: openingHour)), for: .initialOffset)
            .scrollPosition($position)
            .onScrollGeometryChange(for: CGFloat.self) { g in
                g.contentOffset.y + g.contentInsets.top
            } action: { _, y in tracking.offset = y }
            // Once two fingers start scaling, the release must not also press a meeting underneath.
            .highPriorityGesture(zoom(scale))
            .onChange(of: pinching) { _, active in
                if !active { finishPinch() }
            }
            .onDisappear { finishPinch() }
            .onChange(of: cal.jumps) { withAnimation(.smooth) { open(scale) } }
            .onChange(of: height) { old, new in
                guard old > 0, new > 0, tracking.pinch == nil else { return }
                let prior = CalendarTimeline(height: old, hours: scale.hours)
                let center = prior.hour(offset: tracking.offset, at: old / 2)
                position.scrollTo(y: scale.offset(hour: center, at: new / 2))
            }
            .accessibilityAction(named: "Zoom in") { adjust(scale, by: -2) }
            .accessibilityAction(named: "Zoom out") { adjust(scale, by: 2) }
            .accessibilityAction(named: "Fit ten hours") { adjust(scale, by: CalendarTimeline.defaultHours - scale.hours) }
        }
    }

    private func open(_ scale: CalendarTimeline) {
        position.scrollTo(y: scale.offset(hour: openingHour.rounded(.down), at: CalendarTimeline.inset))
    }

    private func zoom(_ scale: CalendarTimeline) -> some Gesture {
        MagnifyGesture()
            .updating($pinching) { _, state, _ in state = true }
            .onChanged { value in
                if tracking.pinch == nil {
                    cal.motion.pinching = true
                    let y = value.startAnchor.y * scale.height
                    tracking.pinch = (scale.hours, scale.hour(offset: tracking.offset, at: y), y)
                }
                guard let start = tracking.pinch else { return }
                let next = CalendarTimeline(height: scale.height, hours: start.hours / max(0.01, value.magnification))
                hours = next.hours
                position.scrollTo(y: next.offset(hour: start.time, at: start.y))
            }
    }

    private func finishPinch() {
        guard tracking.pinch != nil else { return }
        tracking.pinch = nil
        cal.motion.pinching = false
        if let hours { cal.defaults.set(hours, forKey: PhoneCalendar.hoursKey) }
    }

    private func adjust(_ scale: CalendarTimeline, by delta: Double) {
        let y = scale.height / 2
        let next = CalendarTimeline(height: scale.height, hours: scale.hours + delta)
        hours = next.hours
        position.scrollTo(y: next.offset(hour: scale.hour(offset: tracking.offset, at: y), at: y))
        cal.defaults.set(next.hours, forKey: PhoneCalendar.hoursKey)
    }
}
#endif
