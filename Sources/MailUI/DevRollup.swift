import Foundation
import MailCore
import SwiftUI

/// Collapsible card of runtime-configured rollups (e.g. GitHub CI runs, GitHub Comments, Grafana resolved alerts,
/// or custom Commerce rollups) shown at the top of any split that defines matching rollups. The iPhone draws it at
/// list size, with rows a finger can hit; the Mac keeps it compact.
public struct RollupCard: View {
    let model: AccountModel
    let open: (String) -> Void
    @State private var showAllGroups: Set<String> = []

    public init(model: AccountModel, open: @escaping (String) -> Void) {
        self.model = model
        self.open = open
    }

    private var allIds: [String] { model.rollups.flatMap(\.threadIds) }

    #if os(iOS)
    private enum Size {
        static let title: CGFloat = 16, group: CGFloat = 15, count: CGFloat = 13, item: CGFloat = 15, button: CGFloat = 14
        static let row: CGFloat = 44, pad: CGFloat = 14
    }
    #else
    private enum Size {
        static let title: CGFloat = 13.5, group: CGFloat = 12.5, count: CGFloat = 11, item: CGFloat = 12, button: CGFloat = 12
        static let row: CGFloat = 22, pad: CGFloat = 11
    }
    #endif

    public var body: some View {
        if !model.rollups.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 8) {
                        headerTitle
                        Spacer(minLength: 8)
                        headerControls
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        headerTitle
                        HStack(spacing: 8) {
                            headerControls
                            Spacer(minLength: 0)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.rollups) { group in
                        let isOpen = model.expandedRollupGroups.contains(group.id)
                        let showingAll = showAllGroups.contains(group.id)
                        let visibleItems = showingAll ? group.items : Array(group.items.prefix(20))
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Button {
                                    if isOpen { model.expandedRollupGroups.remove(group.id) } else { model.expandedRollupGroups.insert(group.id) }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                                            .scaledFont(Size.group - 2.5, weight: .semibold)
                                            .foregroundStyle(Theme.secondary)
                                            .frame(width: Size.group)
                                        groupTitle(group)
                                        Text("\(group.count)")
                                            .scaledFont(Size.count, weight: .semibold)
                                            .foregroundStyle(Theme.secondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Theme.ground, in: Capsule())
                                        Spacer(minLength: 4)
                                    }
                                    .frame(minHeight: Size.row)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("\(group.sender.isEmpty ? group.label : "\(group.sender) \(group.label)"), \(group.count)")
                                .accessibilityHint(isOpen ? "Hides its messages" : "Shows its messages")
                                // One group: the card's own Delete already takes it.
                                if model.rollups.count > 1 { deleteButton(group.threadIds) }
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 8)
                            .background(Theme.ground.opacity(0.85), in: RoundedRectangle(cornerRadius: 7))

                            if isOpen {
                                VStack(alignment: .leading, spacing: 0) {
                                    ForEach(visibleItems) { item in
                                        Button { open(item.threadId) } label: {
                                            HStack(spacing: 6) {
                                                Circle()
                                                    .fill(item.unread ? Theme.unreadDot : Color.clear)
                                                    .frame(width: 5, height: 5)
                                                Text(item.subject.isEmpty ? "(no subject)" : item.subject)
                                                    .scaledFont(Size.item, weight: item.unread ? .medium : .regular)
                                                    .foregroundStyle(Theme.ink)
                                                    .lineLimit(1)
                                                Spacer(minLength: 4)
                                            }
                                            .frame(minHeight: Size.row)
                                            .padding(.leading, 12)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    if !showingAll && group.items.count > 20 {
                                        Button {
                                            showAllGroups.insert(group.id)
                                        } label: {
                                            Text("+ \(group.items.count - 20) more")
                                                .scaledFont(Size.item, weight: .medium)
                                                .foregroundStyle(Theme.accent)
                                                .frame(minHeight: Size.row, alignment: .leading)
                                                .padding(.leading, 23)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, Size.pad)
            .background(Theme.fill.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairline, lineWidth: 1))
        }
    }

    private var headerTitle: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.stack.3d.up")
                .scaledFont(Size.title - 0.5)
                .foregroundStyle(Theme.accent)
            Text("Roll-ups")
                .scaledFont(Size.title, weight: .semibold)
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
        }
    }

    @ViewBuilder private var headerControls: some View {
        Button(model.showRolledUpInCurrentLane ? "Hide in List" : "Show in List") {
            model.showRolledUpInCurrentLane.toggle()
        }
        .scaledFont(Size.button)
        .foregroundStyle(Theme.secondary)
        .frame(minHeight: Size.row).contentShape(Rectangle())
        .buttonStyle(.plain)
        deleteButton(allIds)
    }

    @ViewBuilder private func groupTitle(_ group: RollupGroup) -> some View {
        if !group.sender.isEmpty {
            Text(group.sender)
                .scaledFont(Size.group, weight: .semibold)
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
            Text("· \(group.label)")
                .scaledFont(Size.group)
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
        } else {
            Text(group.label)
                .scaledFont(Size.group, weight: .semibold)
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
        }
    }

    /// Delete names how many non-starred conversations it takes; the toast offers Undo for 15 s. Starred ones stay.
    @ViewBuilder private func deleteButton(_ ids: [String]) -> some View {
        let count = model.clearableRollupCount(for: ids)
        if count > 0 {
            Button { model.clearRollup(threadIds: ids) } label: {
                Text("Delete \(count)")
                    .scaledFont(Size.button, weight: .semibold)
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Theme.fill, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.edge, lineWidth: 0.75))
                    .frame(minHeight: Size.row).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

public typealias DevRollupCard = RollupCard
