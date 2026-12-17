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
            Button("Cancel", action: finish).lineLimit(1).fixedSize()
            Spacer(minLength: 8)
            Text(picked.isEmpty ? "Select Messages" : "\(picked.count) Selected")
                .scaledFont(17, weight: .semibold).foregroundStyle(Theme.ink)
                .lineLimit(1).minimumScaleFactor(0.75).allowsTightening(true)
            Spacer(minLength: 8)
            Button(all ? "Deselect All" : "Select All") {
                picked = all ? [] : Set(model.rows.map(\.id))
            }
            .lineLimit(1).fixedSize()
        }
        .scaledFont(17)
        .tint(Theme.ink)
        .padding(.horizontal, 20).frame(minHeight: 44)
    }
}

/// Selection mode's bottom bar (design.md "iPhone"): Done or Move to Inbox, Delete, Read, Star, Remind Me, and More with Spam and
/// the quick actions, each run once on every picked row with one Undo.
struct SelectionBar: View {
    @Environment(AppState.self) private var app
    let model: AccountModel
    @Binding var picked: Set<String>
    let finish: () -> Void

    var body: some View {
        // In list order, so Undo brings them back as they were.
        let ids = model.rows.map(\.id).filter(picked.contains)
        let actions = HStack(spacing: 0) {
            if model.offers(.done) { button(.done, ids) } else if model.offers(.inbox) { button(.inbox, ids) }
            else if model.offers(.notSpam) { button(.notSpam, ids) }
            if model.offers(.trash) { button(.trash, ids) }
            button(.read, ids)
            button(.star, ids)
            if model.canSnooze && (model.offersDone || !model.snoozable(ids).isEmpty) {
                Button { model.requestReminder(ids) { finish() } } label: {
                    label("Remind", RowAction.remind.icon())
                }
                .accessibilityLabel(RowAction.remind.title())
            }
            if model.learnsTriage {
                let moves = model.bulkLaneMoves()
                if !moves.isEmpty {
                    Menu {
                        ForEach(moves) { m in
                            Button(m.title) {
                                model.teachBulk(m, threadIds: ids)
                                finish()
                            }
                        }
                    } label: { label("Split", "tray.and.arrow.down") }
                }
            }
            // Only when it would hold something: Spam, or a quick action.
            if model.offers(.spam) || model.quickActions.contains(where: { $0.isRunnable && (!$0.review || ids.count == 1) }) {
            Menu {
                // A quick action that opens the composer runs on one conversation at a time.
                let quick = model.quickActions.filter { $0.isRunnable && (!$0.review || ids.count == 1) }
                // As the menu opens: what the rows show, which the actions are checked against.
                let expected = model.shownSourceIds(ids, reading: false)
                if !quick.isEmpty {
                    Section {
                        ForEach(quick) { q in
                            Button {
                                app.run(q, on: ids, in: model, expected: expected)
                                finish()
                            } label: { Label(q.name, systemImage: q.icon) }
                        }
                    }
                }
                if model.offers(.spam) {
                    Section {
                    Button(role: .destructive) { app.perform(.spam, on: ids, in: model); finish() } label: {
                        Label("Mark as Spam", systemImage: RowAction.spam.icon())
                    }
                    }
                }
            } label: { label("More", "ellipsis") }
            }
        }
        .disabled(ids.isEmpty)
        .padding(.horizontal, 6)
        .modifier(FloatingPill())

        // Seven actions fit the narrow Duo column if the side margins give way first.
        ViewThatFits(in: .horizontal) {
            actions.padding(.horizontal, 16)
            actions
        }
        .padding(.bottom, 8)
    }

    private func button(_ action: RowAction, _ ids: [String]) -> some View {
        let marks = model.marks(action, ids)
        return Button {
            app.perform(action, on: ids, in: model, expected: model.shownSourceIds(ids, reading: false))
            finish()
        } label: { label(action.title(marks: marks), action.icon(marks: marks)) }
    }

    private func label(_ title: String, _ icon: String) -> some View {
        // Every icon in the same box, so the titles under them share one line whatever each symbol's height.
        VStack(spacing: 3) {
            Image(systemName: icon).scaledFont(18, weight: .medium).frame(minHeight: 24)
            Text(title).scaledFont(11, weight: .medium).lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(Theme.ink)
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 56)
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
