#if os(iOS)
import MailUI
import UIKit

/// What pulling the inbox list down offers (design.md "Shell"): a refresh straight down, search to the left and the
/// command palette to the right. Lists without it pull to refresh.
struct PullActions {
    var search: () -> Void
    var commands: () -> Void
}

enum PullChoice: CaseIterable {
    case search, refresh, commands

    /// The choice a finger moved `dx` points sideways since the pull began picks.
    static func at(_ dx: CGFloat) -> PullChoice { dx < -PullMenuView.sideways ? .search : dx > PullMenuView.sideways ? .commands : .refresh }

    var title: String {
        switch self {
        case .commands: "Commands"
        case .search: "Search"
        case .refresh: "Refresh"
        }
    }

    var symbol: String {
        switch self {
        case .commands: "command"
        case .search: "magnifyingglass"
        case .refresh: "arrow.clockwise"
        }
    }
}

/// The three choices in the gap a pull opens above the rows, the one letting go would pick in an ink circle, or a
/// spinner while a refresh it started runs.
final class PullMenuView: UIView {
    /// How far the list has to come down before letting go picks something.
    nonisolated static let line: CGFloat = 64
    /// How far the finger moves sideways to pick the side choices.
    nonisolated static let sideways: CGFloat = 44
    /// The gap held open while a refresh runs.
    nonisolated static let hold: CGFloat = 56
    /// Each choice's column: the row is 304 points, inside the narrowest list (320, beside a thread).
    private static let column: CGFloat = 88

    private var items: [PullChoice: (circle: UIView, icon: UIImageView, label: UILabel)] = [:]
    private let row = UIStackView()
    private let spinner = UIActivityIndicatorView(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        isUserInteractionEnabled = false
        row.axis = .horizontal
        row.distribution = .equalSpacing
        row.alignment = .center
        for choice in PullChoice.allCases {
            let circle = UIView()
            circle.layer.cornerRadius = 20
            let icon = UIImageView(image: UIImage(systemName: choice.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)))
            icon.contentMode = .center
            circle.addSubview(icon)
            icon.translatesAutoresizingMaskIntoConstraints = false
            circle.translatesAutoresizingMaskIntoConstraints = false
            let label = UILabel()
            label.text = choice.title
            label.font = UIFont.preferredFont(forTextStyle: .caption2)
            label.adjustsFontForContentSizeCategory = true
            // The gap is a finger's pull tall: the caption follows the text size up to the largest standard one, then
            // shrinks to fit its column rather than cut "Commands" short.
            label.maximumContentSizeCategory = .extraExtraExtraLarge
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.75
            let item = UIStackView(arrangedSubviews: [circle, label])
            item.axis = .vertical
            item.alignment = .center
            item.spacing = 3
            NSLayoutConstraint.activate([
                circle.widthAnchor.constraint(equalToConstant: 40), circle.heightAnchor.constraint(equalToConstant: 40),
                icon.centerXAnchor.constraint(equalTo: circle.centerXAnchor), icon.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
                item.widthAnchor.constraint(equalToConstant: Self.column),
                label.widthAnchor.constraint(lessThanOrEqualToConstant: Self.column),
            ])
            row.addArrangedSubview(item)
            items[choice] = (circle, icon, label)
        }
        addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        spinner.hidesWhenStopped = true
        addSubview(spinner)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.widthAnchor.constraint(equalToConstant: Self.column * 3 + 2 * 20),
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        show(pulled: 0, choice: nil, refreshing: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Fades the choices in as the pull nears the line; past it, marks the one letting go would pick.
    func show(pulled: CGFloat, choice: PullChoice?, refreshing: Bool) {
        if refreshing {
            row.alpha = 0
            spinner.startAnimating()
            return
        }
        spinner.stopAnimating()
        let reach = min(max(pulled / Self.line, 0), 1)
        row.alpha = reach
        row.transform = CGAffineTransform(scaleX: 0.85 + 0.15 * reach, y: 0.85 + 0.15 * reach)
        for (c, item) in items {
            let on = c == choice
            item.circle.backgroundColor = on ? UIColor(Theme.ink) : UIColor(Theme.fill)
            item.icon.tintColor = on ? UIColor(Theme.ground) : UIColor(Theme.secondary)
            item.label.textColor = on ? UIColor(Theme.ink) : UIColor(Theme.secondary)
        }
    }
}
#endif
