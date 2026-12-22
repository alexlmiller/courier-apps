import MailCore
import MailUI
import SwiftUI

/// The picker behind `L` (label), `V` (move) and `G L` (go to a mailbox): type to filter, arrows to choose, Return
/// to pick. Labels are the account's mailboxes without a role; Go to lists the role mailboxes too.
struct MailboxPicker: View {
    enum Kind: Equatable { case label, move, go }

    enum Choice: Identifiable {
        case mailbox(MailboxInfo)
        case snoozed(Int)
        case scheduled(Int)

        var id: String {
            switch self {
            case .mailbox(let m): m.id
            case .snoozed: "__courier_snoozed__"
            case .scheduled: "__courier_scheduled__"
            }
        }

        var unread: Int {
            switch self {
            case .mailbox(let m): m.unread
            case .snoozed(let n), .scheduled(let n): n
            }
        }
    }

    let kind: Kind
    let model: AccountModel
    /// The labels every target thread already has, marked and offered as Remove. Nil while they are read, when a
    /// label can't be picked yet: Add and Remove aren't known.
    let current: Set<String>?
    let pick: (Choice, Bool) -> Void
    let close: () -> Void
    @State private var query = ""
    /// The highlighted mailbox, by id, so a mailbox added or renamed meanwhile can't shift the choice.
    @State private var chosen: String?
    @FocusState private var focused: Bool

    private var title: String {
        switch kind {
        case .label: "Label"
        case .move: "Move to"
        case .go: "Go to"
        }
    }

    private var shown: [Choice] {
        var all: [Choice] = switch kind {
        case .go: model.mailboxes.sorted { a, b in (a.role == nil ? 1 : 0, a.name) < (b.role == nil ? 1 : 0, b.name) }.map(Choice.mailbox)
        case .label: model.mailboxes.filter { $0.role == nil }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map(Choice.mailbox)
        case .move: Self.moveTargets(model).map(Choice.mailbox)
        }
        if kind == .go {
            if model.canSnooze {
                all.insert(.snoozed(model.snoozeCount), at: 0)
            }
            if !model.scheduledSends.isEmpty {
                all.insert(.scheduled(model.scheduledSends.count), at: model.canSnooze ? 1 : 0)
            }
        }
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return all }
        return all.filter { name($0).lowercased().contains(q) }
            .sorted { (name($0).lowercased().hasPrefix(q) ? 0 : 1) < (name($1).lowercased().hasPrefix(q) ? 0 : 1) }
    }

    /// Where `V` can move to: Inbox, Archive and the labels, less the mailbox the list already is. Trash and Spam have
    /// their own keys, and Sent and Drafts hold what the server put there.
    static func moveTargets(_ model: AccountModel) -> [MailboxInfo] {
        let here: String? = switch model.selectedMailbox {
        case .id(let id): id
        case .role(let r): model.mailboxes.first { $0.role == r }?.id
        default: model.mailboxes.first { $0.role == "inbox" }?.id
        }
        return model.mailboxes.filter { ($0.role == nil || $0.role == "inbox" || $0.role == "archive") && $0.id != here }
            .sorted { a, b in (a.role == nil ? 1 : 0, a.name.lowercased()) < (b.role == nil ? 1 : 0, b.name.lowercased()) }
    }

    private func name(_ c: Choice) -> String {
        switch c {
        case .snoozed: return "Snoozed"
        case .scheduled: return "Scheduled"
        case .mailbox(let m):
            return m.role.flatMap { r in PrimaryMailbox.all.first { $0.role == r }?.title } ?? m.displayName(among: model.mailboxes)
        }
    }

    var body: some View {
        let shown = shown
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.secondary)
                TextField(kind == .go ? "Mailbox or label" : "Label", text: $query)
                    .textFieldStyle(.plain).font(.system(size: 16))
                    .focused($focused)
                    .onSubmit { choose(shown) }
                    .onChange(of: query) { chosen = self.shown.first?.id }
                    .onKeyPress(.downArrow) { step(1, shown); return .handled }
                    .onKeyPress(.upArrow) { step(-1, shown); return .handled }
                    .onKeyPress(characters: CharacterSet(charactersIn: "nNpP")) { press in
                        guard press.modifiers.contains(.control) else { return .ignored }
                        step(press.characters.lowercased() == "n" ? 1 : -1, shown)
                        return .handled
                    }
                    .onKeyPress(.escape) { close(); return .handled }
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { _, c in
                            HStack(spacing: 10) {
                                Image(systemName: icon(c)).frame(width: 18).foregroundStyle(Theme.secondary)
                                Text(name(c))
                                Spacer()
                                if kind == .label, current?.contains(c.id) == true {
                                    Text("Remove").font(.system(size: 12)).foregroundStyle(Theme.secondary)
                                    Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                } else if kind == .go, c.unread > 0 {
                                    Text("\(c.unread)").font(.system(size: 12)).foregroundStyle(Theme.secondary).monospacedDigit()
                                }
                            }
                            .font(.system(size: 13.5))
                            .padding(.horizontal, 14).frame(height: 30)
                            .background(c.id == current(shown)?.id ? Theme.tabOn : .clear)
                            .contentShape(Rectangle())
                            .onTapGesture { chosen = c.id; choose(shown) }
                            .id(c.id)
                        }
                    }
                }
                .onChange(of: chosen) { _, id in if let id { proxy.scrollTo(id) } }
            }
            .overlay {
                if shown.isEmpty {
                    Text(model.mailboxes.contains { $0.role == nil } || kind == .go ? "Nothing matches “\(query)”" : "This account has no labels yet")
                        .foregroundStyle(Theme.secondary)
                }
            }
        }
        .frame(width: 440, height: 360)
        .onAppear { focused = true; chosen = shown.first?.id }
    }

    private func icon(_ c: Choice) -> String {
        switch c {
        case .snoozed: return "clock"
        case .scheduled: return "calendar.badge.clock"
        case .mailbox(let m):
            return m.role.flatMap { r in PrimaryMailbox.all.first { $0.role == r }?.icon } ?? (kind == .go ? "folder" : "tag")
        }
    }

    /// The highlighted mailbox: the one chosen while it is still shown, else the first.
    private func current(_ shown: [Choice]) -> Choice? {
        chosen.flatMap { id in shown.first { $0.id == id } } ?? shown.first
    }

    private func step(_ delta: Int, _ shown: [Choice]) {
        guard !shown.isEmpty else { return }
        let i = current(shown).flatMap { c in shown.firstIndex { $0.id == c.id } } ?? 0
        chosen = shown[max(0, min(shown.count - 1, i + delta))].id
    }

    private func choose(_ shown: [Choice]) {
        if kind == .label, current == nil { return }
        // A highlighted mailbox that has gone is not swapped for another.
        if let chosen, !shown.contains(where: { $0.id == chosen }) { self.chosen = nil; return }
        guard let c = current(shown) else { return }
        pick(c, !(kind == .label && current?.contains(c.id) == true))
    }
}
