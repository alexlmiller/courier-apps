#if os(iOS)
import MailCore
import MailUI
import SwiftUI

/// Selection mode's top bar: Cancel, how many rows are picked, and Select All.
struct SelectionHeader: View {
    let model: AccountModel
    @Binding var picked: Set<String>
    let finish: () -> Void

    private var all: Bool { !model.rows.isEmpty && model.rows.allSatisfy { picked.contains($0.id) } }

    var body: some View {
        HStack {
            Button("Cancel") {
                Haptics.selection()
                finish()
            }
            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .lineLimit(1).fixedSize()
            Spacer(minLength: 8)
            Text(picked.isEmpty ? "Select Messages" : "\(picked.count) Selected")
                .scaledFont(17, weight: .semibold).foregroundStyle(Theme.ink)
                .lineLimit(1).minimumScaleFactor(0.75).allowsTightening(true)
            Spacer(minLength: 8)
            Button(all ? "Deselect All" : "Select All") {
                Haptics.selection()
                picked = all ? [] : Set(model.rows.map(\.id))
            }
            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            .contentShape(Rectangle())
            .lineLimit(1).fixedSize()
        }
        .scaledFont(17)
        .tint(Theme.ink)
        .padding(.horizontal, 16).frame(minHeight: 44)
    }
}

/// Selection mode's bottom bar (design.md "iPhone"): Done or Move to Inbox, Delete, Read, Star, Remind Me, and More with Spam and
/// the quick actions, each run once on every picked row with one Undo.
struct SelectionBar: View {
    @Environment(AppState.self) private var app
    let model: AccountModel
    @Binding var picked: Set<String>
    var onAction: () -> Void = {}
    let finish: () -> Void

    var body: some View {
        // In list order, so Undo brings them back as they were.
        let ids = model.rows.map(\.id).filter(picked.contains)
        ViewThatFits(in: .horizontal) {
            actionRow(ids: ids, compact: false).padding(.horizontal, 16)
            actionRow(ids: ids, compact: false).padding(.horizontal, 6)
            actionRow(ids: ids, compact: true).padding(.horizontal, 6)
        }
        .padding(.bottom, 8)
    }

    private func actionRow(ids: [String], compact: Bool) -> some View {
        let moves = model.learnsTriage ? model.bulkLaneMoves() : []
        let quick = model.quickActions.filter { $0.isRunnable && (!$0.review || ids.count == 1) }
        let showInlineSplit = !compact && !moves.isEmpty
        let showMore = model.offers(.spam) || !quick.isEmpty || (compact && !moves.isEmpty)
        let isSnoozedView = model.selectedMailbox == .role("snoozed")

        return HStack(spacing: 0) {
            if isSnoozedView {
                Button {
                    Haptics.light()
                    onAction()
                    model.unsnooze(ids)
                    finish()
                } label: {
                    label("Unsnooze", "bell.slash", compact: compact)
                }
                .accessibilityLabel("Unsnooze")
            } else if model.offers(.done) {
                button(.done, ids, compact: compact)
            } else if model.offers(.inbox) {
                button(.inbox, ids, compact: compact)
            } else if model.offers(.notSpam) {
                button(.notSpam, ids, compact: compact)
            }
            if model.offers(.trash) { button(.trash, ids, compact: compact) }
            button(.read, ids, compact: compact)
            button(.star, ids, compact: compact)
            if !isSnoozedView, model.canSnooze && (model.offersDone || !model.snoozable(ids).isEmpty) {
                Button {
                    Haptics.light()
                    onAction()
                    model.requestReminder(ids) { finish() }
                } label: {
                    label("Remind", RowAction.remind.icon(), compact: compact)
                }
                .accessibilityLabel(RowAction.remind.title())
            }
            if showInlineSplit {
                Menu {
                    ForEach(moves) { m in
                        Button(m.title) {
                            Haptics.medium()
                            onAction()
                            model.teachBulk(m, threadIds: ids)
                            finish()
                        }
                    }
                } label: { label("Split", "tray.and.arrow.down", compact: compact) }
                .accessibilityLabel("Move to Split")
            }
            if showMore {
                Menu {
                    let expected = model.shownSourceIds(ids, reading: false)
                    if compact && !moves.isEmpty {
                        Menu("Move to Split") {
                            ForEach(moves) { m in
                                Button(m.title) {
                                    Haptics.medium()
                                    onAction()
                                    model.teachBulk(m, threadIds: ids)
                                    finish()
                                }
                            }
                        }
                    }
                    if !quick.isEmpty {
                        Section {
                            ForEach(quick) { q in
                                Button {
                                    Haptics.light()
                                    onAction()
                                    app.run(q, on: ids, in: model, expected: expected)
                                    finish()
                                } label: { Label(q.name, systemImage: q.icon) }
                            }
                        }
                    }
                    if model.offers(.spam) {
                        Section {
                            Button(role: .destructive) {
                                Haptics.rigid()
                                onAction()
                                app.perform(.spam, on: ids, in: model)
                                finish()
                            } label: {
                                Label("Mark as Spam", systemImage: RowAction.spam.icon())
                            }
                        }
                    }
                } label: { label("More", "ellipsis", compact: compact) }
                .accessibilityLabel("More")
            }
        }
        .disabled(ids.isEmpty)
        .opacity(ids.isEmpty ? 0.45 : 1)
        .padding(.horizontal, compact ? 4 : 6)
        .modifier(FloatingPill())
    }

    private func button(_ action: RowAction, _ ids: [String], compact: Bool) -> some View {
        let marks = model.marks(action, ids)
        let title = action.title(marks: marks)
        return Button {
            Haptics.perform(action)
            onAction()
            app.perform(action, on: ids, in: model, expected: model.shownSourceIds(ids, reading: false))
            finish()
        } label: {
            label(title, action.icon(marks: marks), compact: compact)
        }
        .accessibilityLabel(title)
    }

    private func label(_ title: String, _ icon: String, compact: Bool) -> some View {
        Group {
            if compact {
                Image(systemName: icon).scaledFont(18, weight: .medium)
                    .frame(minWidth: 44, maxWidth: .infinity, minHeight: 48)
            } else {
                // Every icon in the same box, so the titles under them share one line whatever each symbol's height.
                VStack(spacing: 3) {
                    Image(systemName: icon).scaledFont(18, weight: .medium).frame(minHeight: 24)
                    Text(title).scaledFont(11, weight: .medium).lineLimit(1).minimumScaleFactor(0.75)
                }
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 56)
            }
        }
        .foregroundStyle(Theme.ink)
        .contentShape(Rectangle())
    }
}

extension View {
    /// Leaves selection mode when the list changes underneath it, and keeps only picked rows still in the list.
    func selectionFollows(_ model: AccountModel, selecting: Binding<Bool>, picked: Binding<Set<String>>) -> some View {
        onChange(of: model.selectedMailbox) { selecting.wrappedValue = false; picked.wrappedValue = [] }
            .onChange(of: model.rows) { _, rows in
                let ids = Set(rows.map(\.id))
                if !picked.wrappedValue.isSubset(of: ids) { picked.wrappedValue.formIntersection(ids) }
            }
    }
}
#endif
