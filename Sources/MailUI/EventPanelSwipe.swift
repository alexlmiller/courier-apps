import SwiftUI

/// Track the first deliberate direction. Scrolling long notes must not turn into dismissal
/// when the finger drifts toward the edge later in the same gesture.
struct EventPanelDrag {
    private var outward: Bool?
    private(set) var offset: CGFloat = 0

    mutating func update(x: CGFloat, y: CGFloat) {
        if outward == nil { outward = x > 1.5 * abs(y) }
        if outward == true { offset = max(0, x) }
    }

    func shouldClose(width: CGFloat, x: CGFloat, y: CGFloat, predictedX: CGFloat) -> Bool {
        guard outward == true, x > 1.5 * abs(y) else { return false }
        return x >= width / 3 || (x >= 36 && predictedX >= width / 2)
    }
}

#if os(iOS)
public struct EventPanelSwipe: ViewModifier {
    let width: CGFloat
    let close: () -> Void
    @Environment(\.layoutDirection) private var direction
    @State private var drag = EventPanelDrag()
    @GestureState private var dragging = false

    public init(width: CGFloat, close: @escaping () -> Void) {
        self.width = width
        self.close = close
    }

    public func body(content: Content) -> some View {
        let sign: CGFloat = direction == .rightToLeft ? -1 : 1
        content
            .contentShape(Rectangle())
            .offset(x: sign * min(width, drag.offset))
            .simultaneousGesture(
                DragGesture(minimumDistance: 16, coordinateSpace: .global)
                    .updating($dragging) { _, active, _ in active = true }
                    .onChanged { value in
                        drag.update(x: sign * value.translation.width, y: value.translation.height)
                    }
                    .onEnded { value in
                        if drag.shouldClose(width: width, x: sign * value.translation.width, y: value.translation.height,
                                            predictedX: sign * value.predictedEndTranslation.width) {
                            close()
                        } else {
                            resetDrag()
                        }
                    }
            )
            .onChange(of: dragging) { _, active in
                // A cancelled drag never calls onEnded.
                if !active { resetDrag() }
            }
            .clipped()
            .accessibilityAction(.escape, close)
    }

    private func resetDrag() {
        withAnimation(.snappy(duration: 0.22)) { drag = EventPanelDrag() }
    }
}
#endif
