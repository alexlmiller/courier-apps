#if os(iOS)
import MailUI
import UIKit

/// Lightweight tactile feedback choreography across iPhone and iPhone Duo interactions.
@MainActor
enum Haptics {
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let lightGenerator = UIImpactFeedbackGenerator(style: .light)
    private static let mediumGenerator = UIImpactFeedbackGenerator(style: .medium)
    private static let rigidGenerator = UIImpactFeedbackGenerator(style: .rigid)
    private static let notificationGenerator = UINotificationFeedbackGenerator()

    static func selection() {
        selectionGenerator.selectionChanged()
    }

    static func light() {
        lightGenerator.impactOccurred()
    }

    static func medium() {
        mediumGenerator.impactOccurred()
    }

    static func rigid() {
        rigidGenerator.impactOccurred()
    }

    static func success() {
        notificationGenerator.notificationOccurred(.success)
    }

    static func warning() {
        notificationGenerator.notificationOccurred(.warning)
    }

    static func perform(_ action: RowAction) {
        switch action {
        case .done, .inbox, .notSpam:
            medium()
        case .trash, .spam:
            rigid()
        case .star, .read, .remind, .quick:
            light()
        }
    }
}
#endif
