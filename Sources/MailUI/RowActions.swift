import MailCore
import SwiftUI

/// What a swipe, a held row, the selection bar or a quick-action command does to conversations (design.md
/// "iPhone"). Stored by `rawValue` for the swipe settings.
public enum RowAction: Hashable, Sendable {
    case done, trash, read, star, remind, spam, notSpam, inbox
    /// A quick action of the account, by id.
    case quick(String)

    /// The built-in actions a swipe can be set to, in the order the settings list them.
    public static let swipeChoices: [RowAction] = [.done, .trash, .read, .star, .remind, .spam]

    public init?(rawValue: String) {
        switch rawValue {
        case "done": self = .done
        case "trash": self = .trash
        case "read": self = .read
        case "star": self = .star
        case "remind": self = .remind
        case "spam": self = .spam
        case "notspam": self = .notSpam
        case "inbox": self = .inbox
        default:
            guard rawValue.hasPrefix("quick:") else { return nil }
            self = .quick(String(rawValue.dropFirst("quick:".count)))
        }
    }

    public var rawValue: String {
        switch self {
        case .done: "done"
        case .trash: "trash"
        case .read: "read"
        case .star: "star"
        case .remind: "remind"
        case .spam: "spam"
        case .notSpam: "notspam"
        case .inbox: "inbox"
        case .quick(let id): "quick:\(id)"
        }
    }

    /// The action's name. Read and Star name what they do to `marks` (see `AccountModel.marks`). `long` is a menu's
    /// wording; a swipe or a bar button has the short one.
    public func title(marks: Bool = true, quick: [QuickAction] = [], long: Bool = false) -> String {
        switch self {
        case .done: "Done"
        case .trash: "Delete"
        case .read: long ? (marks ? "Mark as Read" : "Mark as Unread") : (marks ? "Read" : "Unread")
        case .star: marks ? "Star" : "Unstar"
        case .remind: "Remind Me"
        case .spam: long ? "Mark as Spam" : "Spam"
        case .notSpam: "Not Spam"
        case .inbox: "Move to Inbox"
        case .quick(let id): quick.first { $0.id == id }?.name ?? "Quick Action"
        }
    }

    public func icon(marks: Bool = true, quick: [QuickAction] = []) -> String {
        switch self {
        case .done: "checkmark"
        case .trash: "trash"
        case .read: marks ? "envelope.open" : "envelope.badge"
        case .star: marks ? "star" : "star.slash"
        case .remind: "clock"
        case .spam: "xmark.bin"
        case .notSpam: "checkmark.shield"
        case .inbox: "tray.and.arrow.down"
        case .quick(let id): quick.first { $0.id == id }?.icon ?? "bolt"
        }
    }

    /// A swipe's color.
    public var tint: Color {
        switch self {
        case .done: Theme.swipeArchive
        case .trash: Theme.swipeDelete
        case .read: Theme.swipeRead
        case .star: Theme.swipeStar
        case .remind: Theme.swipeSnooze
        case .spam: Theme.secondary
        case .notSpam: Theme.swipeArchive
        case .inbox: Theme.accent
        case .quick: Theme.label
        }
    }
}

extension QuickAction {
    public var icon: String { kind == .forward ? "arrowshape.turn.up.right" : "text.bubble" }

    /// One line on what it does, such as "Forward to expenses@example.com and mark done".
    public var summary: String {
        let what = kind == .forward
            ? "Forward to \(to.map(\.email).joined(separator: ", "))"
            : "Reply with saved text"
        if review { return what + ", opened to review" }
        return thenDone ? what + " and mark done" : what
    }
}

/// The swipe settings of this device (design.md "iPhone"): two actions a side, the first run by a full swipe and both
/// shown by a partial one. Right is Done and Star, left Delete and Read, until changed.
public enum SwipeSettings {
    public static let leadingKey = "swipe.leading"
    public static let trailingKey = "swipe.trailing"
    public static let leading2Key = "swipe.leading2"
    public static let trailing2Key = "swipe.trailing2"
    public static let defaultLeading = RowAction.done.rawValue
    public static let defaultTrailing = RowAction.trash.rawValue
    public static let defaultLeading2 = RowAction.star.rawValue
    public static let defaultTrailing2 = RowAction.read.rawValue
    /// Stored for a side set to nothing.
    public static let none = "none"
    /// Stored for Move to Split: a sheet of the splits the thread can move to, and Spam.
    public static let move = "move"

    /// A side's actions in order, the full swipe's first, without one set to none or the same action twice.
    public static func actions(_ first: String, _ second: String) -> [SwipeItem] {
        var out: [SwipeItem] = []
        for raw in [first, second] {
            let item: SwipeItem? = raw == move ? .move : RowAction(rawValue: raw).map(SwipeItem.action)
            if let item, !out.contains(item) { out.append(item) }
        }
        return out
    }
}

/// What one swipe button does: a row action, or Move to Split.
public enum SwipeItem: Hashable, Sendable {
    case action(RowAction)
    case move
}

extension AccountModel {
    /// Never promote the second action (possibly Delete) to a full swipe when the first is unavailable.
    public func swipeActions(_ configured: [SwipeItem], for id: String) -> (items: [SwipeItem], fullSwipe: Bool) {
        var items: [SwipeItem] = []
        var fullSwipe = false
        for (index, item) in configured.enumerated() {
            switch item {
            case .move:
                guard laneMoves(for: id) != nil || offers(.spam) else { continue }
                items.append(.move)
            case .action(let set):
                let action = swiped(set)
                guard offers(action, for: id), !items.contains(.action(action)) else { continue }
                items.append(.action(action))
            }
            if index == 0 { fullSwipe = true }
        }
        return (items, fullSwipe)
    }
}

extension AppState {
    /// Runs an action on threads of `account` (the current one by default): the account the row or menu it came from
    /// shows, even if the user switched since. A quick action goes through `run`, the others to the model.
    public func perform(_ action: RowAction, on ids: [String], in account: AccountModel? = nil, expected: [String: String]? = nil) {
        guard let model = account ?? current else { return }
        if case .quick(let id) = action {
            if let q = model.quickActions.first(where: { $0.id == id }) { run(q, on: ids, in: model, expected: expected) }
        } else {
            model.run(action, on: ids)
        }
    }

    /// Runs a quick action: sends on its own, or opens the composer on the first thread when it asks for review.
    /// The draft belongs to the account the action ran in, even if the user switches while its message is fetched.
    /// `expected` names the message each thread's answer was chosen on (`AccountModel.newestSourceIds`).
    public func run(_ q: QuickAction, on ids: [String], in account: AccountModel? = nil, expected: [String: String]? = nil) {
        guard let model = account ?? current, q.isRunnable, let first = ids.first else { return }
        let opens = composerOpens, request = q.review ? requestComposer() : composerRequests, shown = model.selection
        Task {
            if q.review {
                // Opens only if no other composer opened while its message was fetched, and over the conversation it
                // was asked from; else it stays in Drafts.
                if let d = await model.draft(for: q, threadId: first, expected: expected.map { $0[first] ?? "" }),
                   composerOpens == opens, composerRequests == request, model.selection == shown { edit(d, in: model) }
            } else {
                await model.send(q, on: ids, expected: expected)
            }
        }
    }

    /// Reply to a thread that need not be open, such as a held row, answering `messageId` (the message the row
    /// shows) or else its newest. A reply already started to that message comes back. The composer opens only if no
    /// other opened while the message was fetched; else nothing is kept, since nothing was typed in it.
    public func reply(to threadId: String, all: Bool = false, messageId: String? = nil, in account: AccountModel? = nil) {
        guard let model = account ?? current else { return }
        if let started = model.drafts.first(where: { d in
            if let messageId { return d.replyOf == messageId && (d.replyAll ?? false) == all }
            return model.repliedThread(d) == threadId && (d.replyAll ?? false) == all
        }) { return edit(started, in: model) }
        let opens = composerOpens, request = requestComposer()
        Task {
            if let d = await model.replyDraft(threadId: threadId, all: all, messageId: messageId), composerOpens == opens,
               composerRequests == request { edit(d, in: model) }
        }
    }

    /// Forwards `messageId` of a thread that need not be open, or its newest message.
    /// `still`: checked again once the message has been fetched, such as that the reader it was asked from is up.
    public func forward(_ threadId: String, messageId: String? = nil, in account: AccountModel? = nil,
                        while still: (@MainActor () -> Bool)? = nil) {
        guard let model = account ?? current else { return }
        let opens = composerOpens, request = requestComposer()
        Task {
            if let d = await model.forwardDraft(threadId: threadId, messageId: messageId), composerOpens == opens,
               composerRequests == request, still?() ?? true { edit(d, in: model) }
        }
    }
}
