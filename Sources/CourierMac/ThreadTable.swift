import AppKit
import MailCore
import MailUI
import SwiftUI

/// The thread list as a recycling `NSTableView` (spike C1): only visible rows have views, a selection change
/// redraws two rows, and a change to the list reloads only the rows whose content changed. Rows are the shared
/// 32 pt `ThreadRowView` under day headings (the Main artboard). The selected row is the focus bar: a tint and a
/// 3 pt accent edge. A click opens a thread, ⌘-click, ⇧-click and the hovered row's circle pick conversations; keys come from the window's
/// key router (`MacWindow`), so `J`, `K` and the arrows only move the bar.
struct ThreadTable: NSViewRepresentable {
    let model: AccountModel
    let window: MacWindow
    /// Bumped to make the list first responder again.
    var focus = 0
    var density = Density.comfortable
    let theme: MailTheme

    func makeCoordinator() -> Coordinator { Coordinator(model: model, window: window) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = MailTable()
        table.allowsTypeSelect = false
        table.headerView = nil
        table.usesAutomaticRowHeights = false
        table.rowHeight = Density.current.rowHeight
        table.hovered = { [weak coordinator = context.coordinator] row in coordinator?.hover(row) }
        table.intercellSpacing = .zero
        table.style = .plain
        table.backgroundColor = .clear
        table.allowsEmptySelection = true
        table.target = context.coordinator
        table.action = #selector(Coordinator.clicked(_:))
        let column = NSTableColumn(identifier: .init("thread"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        // The last rows scroll clear of the bottom capsule.
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 100, right: 0)
        context.coordinator.table = table
        // A request made before this table existed is not a new one for it: only a later bump takes the focus.
        context.coordinator.focus = focus
        context.coordinator.apply(model.rows, selection: model.selection, search: Coordinator.search(model), picked: window.picked)
        DispatchQueue.main.async { [window] in if window.wantsList, !MacWindow.editingField { table.window?.makeFirstResponder(table) } }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.setDensity(density)
        context.coordinator.setTheme(theme)
        if context.coordinator.focus != focus, let table = context.coordinator.table {
            context.coordinator.focus = focus
            // Asked for (listFocus): taken even from a field being edited, unless search was asked for since.
            let asked = window.listFocus
            DispatchQueue.main.async { [window] in
                if window.wantsList, window.listFocus == asked { table.window?.makeFirstResponder(table) }
            }
        }
        context.coordinator.apply(model.rows, selection: model.selection, search: Coordinator.search(model), picked: window.picked)
    }

    /// A day heading or a thread.
    enum Item: Equatable {
        case day(String)
        case thread(ThreadSummary)

        var thread: ThreadSummary? { if case .thread(let t) = self { t } else { nil } }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        static let dayHeight: CGFloat = 46
        /// The rows' side inset, the list's margin: the selection is a rounded shape inside it.
        static let inset: CGFloat = 34
        private var rowHeight = Density.current.rowHeight
        private var theme = Theme.current
        /// The row under the pointer, which shows its actions as the selected row does.
        private var hovered: Int?
        let model: AccountModel
        let window: MacWindow
        weak var table: NSTableView?
        var focus = 0
        private var rows: [ThreadSummary] = []
        private var items: [Item] = []
        private var search: Search?
        private var picked: Set<String> = []
        private var applying = false

        init(model: AccountModel, window: MacWindow) {
            self.model = model
            self.window = window
        }

        /// A search's words, which rows mark, and the first row only the server found, which a heading sets apart.
        struct Search: Equatable {
            var terms: [String]
            var serverStart: Int?
        }

        static func search(_ model: AccountModel) -> Search? {
            model.selectedMailbox.isSearch ? Search(terms: model.searchTerms, serverStart: model.searchStatus.serverStart) : nil
        }

        /// The rows, one line each, under date headings (design.md "Layout"): Today, Yesterday, This Week, Last Week,
        /// then each month. In a search the rows keep their order by relevance, so there are none; those only the
        /// server found come after their own heading.
        static func items(_ rows: [ThreadSummary], search: Search? = nil, now: Date = .now,
                          calendar: Calendar = .current) -> [Item] {
            var out: [Item] = []
            out.reserveCapacity(rows.count + 12)
            let periods = search == nil ? DatePeriods(now: now, calendar: calendar) : nil
            var last: String?
            for (i, r) in rows.enumerated() {
                if i == search?.serverStart { out.append(.day("Found on the server")) }
                if let periods {
                    let title = periods.title(r.sortAt)
                    if title != last { out.append(.day(title)); last = title }
                }
                out.append(.thread(r))
            }
            return out
        }

        /// The headings' boundaries, worked out once per list: a row costs one comparison per boundary, and a month
        /// name once per month.
        struct DatePeriods {
            let today: Date, yesterday: Date, thisWeek: Date, lastWeek: Date
            let calendar: Calendar
            let year: Int
            private static let month: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMMM"); return f }()
            private static let monthYear: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMMM yyyy"); return f }()

            init(now: Date, calendar: Calendar) {
                self.calendar = calendar
                today = calendar.startOfDay(for: now)
                yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
                thisWeek = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? today
                lastWeek = calendar.date(byAdding: .weekOfYear, value: -1, to: thisWeek) ?? thisWeek
                year = calendar.component(.year, from: now)
            }

            func title(_ d: Date) -> String {
                if d >= today { return "Today" }
                if d >= yesterday { return "Yesterday" }
                // This Week is the days of this week before yesterday; early in the week there are none.
                if d >= thisWeek { return "This Week" }
                if d >= lastWeek { return "Last Week" }
                let f = calendar.component(.year, from: d) == year ? Self.month : Self.monthYear
                f.timeZone = calendar.timeZone
                return f.string(from: d)
            }
        }

        /// Brings the table to `next`: the same ids in the same order reload only changed rows; rows only taken
        /// out are removed with their headings; anything else reloads the data, which costs only the visible rows.
        func apply(_ next: [ThreadSummary], selection: String?, search nextSearch: Search? = nil, picked nextPicked: Set<String> = []) {
            guard let table else { return }
            applying = true
            defer { applying = false }
            if nextPicked != picked {
                // Only the rows whose check changed draw again.
                let changed = picked.symmetricDifference(nextPicked)
                picked = nextPicked
                let rowsToRedraw = IndexSet(items.indices.filter { items[$0].thread.map { changed.contains($0.id) } ?? false })
                if !rowsToRedraw.isEmpty { table.reloadData(forRowIndexes: rowsToRedraw, columnIndexes: [0]) }
            }
            if nextSearch != search {
                // New words mark every row differently.
                search = nextSearch
                rows = next
                items = Self.items(next, search: search)
                table.reloadData()
            } else if next != rows {
                let nextItems = Self.items(next, search: search)
                if nextItems.count == items.count, zip(nextItems, items).allSatisfy({ a, b in
                    switch (a, b) {
                    case (.day(let x), .day(let y)): x == y
                    case (.thread(let x), .thread(let y)): x.id == y.id
                    default: false
                    }
                }) {
                    let changed = IndexSet(nextItems.indices.filter { nextItems[$0] != items[$0] })
                    rows = next; items = nextItems
                    if !changed.isEmpty { table.reloadData(forRowIndexes: changed, columnIndexes: [0]) }
                } else if nextItems.count < items.count, let removed = Self.removals(from: items, to: nextItems) {
                    // Done and friends: rows only left, so the rest keep their views.
                    rows = next; items = nextItems
                    table.removeRows(at: removed, withAnimation: [])
                } else {
                    rows = next; items = nextItems
                    table.reloadData()
                }
            }
            let index = selection.flatMap { s in items.firstIndex { $0.thread?.id == s } }
            if let index {
                if table.selectedRow != index {
                    table.selectRowIndexes([index], byExtendingSelection: false)
                    table.scrollRowToVisible(index)
                }
            } else if table.selectedRow != -1 {
                table.deselectAll(nil)
            }
        }

        static func removals(from old: [Item], to new: [Item]) -> IndexSet? {
            var removed = IndexSet(), j = 0
            for (i, r) in old.enumerated() {
                if j < new.count, new[j] == r { j += 1 } else { removed.insert(i) }
            }
            return j == new.count ? removed : nil
        }

        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        func setDensity(_ d: Density) {
            guard d.rowHeight != rowHeight, let table else { return }
            rowHeight = d.rowHeight
            table.rowHeight = rowHeight
            table.reloadData()
        }

        // SwiftUI updates the hosted text. Repaint only mounted AppKit cells, preserving
        // the scroll position, keyboard focus and picked rows without triggering pagination.
        func setTheme(_ next: MailTheme) {
            guard next != theme, let table else { return }
            theme = next
            table.enumerateAvailableRowViews { row, index in
                row.needsDisplay = true
                guard row.numberOfColumns > 0 else { return }
                let view = row.view(atColumn: 0)
                if let day = view as? DayCell { day.applyTheme() }
                if let cell = view as? Cell, items.indices.contains(index), let thread = items[index].thread {
                    cell.applyTheme(picked: picked.contains(thread.id))
                }
            }
        }

        func hover(_ row: Int?) {
            guard row != hovered, let table else { return }
            let old = hovered
            hovered = row
            let changed = IndexSet([old, row].compactMap { $0 }.filter { items.indices.contains($0) && items[$0].thread != nil })
            if !changed.isEmpty { table.reloadData(forRowIndexes: changed, columnIndexes: [0]) }
        }

        /// The hovered or selected row shows Done and More in place of its date.
        private func showsActions(_ row: Int) -> Bool { row == hovered || row == table?.selectedRow }

        private func actions(for id: String) -> RowButtons.Actions {
            let snoozed = model.selectedMailbox == .role("snoozed") || model.activeSnooze(for: id) != nil
            return RowButtons.Actions(
                inbox: !model.offers(.done) && model.offers(.inbox),
                doneLabel: model.doneLabel,
                done: { [weak self] in self?.window.act(self?.model.offers(.done) == true ? .done : .inbox, on: [id]) },
                snooze: !snoozed && model.canSnooze && !model.snoozable([id]).isEmpty
                    ? { [weak self] in self?.window.openSnooze(on: [id]) } : nil,
                unsnooze: snoozed ? { [weak self] in self?.model.unsnooze([id]) } : nil,
                star: { [weak self] in self?.window.act(.star, on: [id]) },
                read: { [weak self] in self?.window.act(.read, on: [id]) },
                label: { [weak self] in self?.window.openPicker(.label, on: [id]) },
                move: { [weak self] in self?.window.openPicker(.move, on: [id]) },
                spam: model.offers(.spam) ? { [weak self] in self?.window.act(.spam, on: [id]) } : nil,
                trash: model.offers(.trash) ? { [weak self] in self?.window.act(.trash, on: [id]) } : nil)
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            if case .day = items[row] { Self.dayHeight } else { rowHeight }
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { items[row].thread != nil }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FocusRowView() }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            switch items[row] {
            case .day(let title):
                let cell = (tableView.makeView(withIdentifier: DayCell.id, owner: nil) as? DayCell) ?? DayCell()
                cell.text.stringValue = title
                cell.applyTheme()
                return cell
            case .thread(let t):
                let cell = (tableView.makeView(withIdentifier: Cell.id, owner: nil) as? Cell) ?? Cell()
                cell.show(t, model: model, terms: search?.terms ?? [], picked: picked.contains(t.id), hovered: row == hovered,
                          actions: showsActions(row) && picked.isEmpty ? actions(for: t.id) : nil)
                cell.toggle = { [weak self] in self?.window.pickToggle(t.id) }
                if row == items.count - 1 { DispatchQueue.main.async { [model] in model.loadMore() } }
                return cell
            }
        }

        private var shownSelection = -1

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let table else { return }
            // The row that lost the selection drops its actions, the new one shows them.
            let redraw = IndexSet([shownSelection, table.selectedRow].filter { items.indices.contains($0) && items[$0].thread != nil })
            shownSelection = table.selectedRow
            if !redraw.isEmpty { table.reloadData(forRowIndexes: redraw, columnIndexes: [0]) }
            guard !applying else { return }
            let row = table.selectedRow
            let id = items.indices.contains(row) ? items[row].thread?.id : nil
            if model.selection != id { model.selection = id }
            // A click is the user's own choice of row.
            if window.picksDropped, id != nil { window.clearPicks() }
        }

        @objc func clicked(_ sender: NSTableView) {
            let row = sender.clickedRow
            guard items.indices.contains(row), let id = items[row].thread?.id else { return }
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.command) { window.pickToggle(id) } else if flags.contains(.shift) { window.pickRange(to: id) } else { window.open(id) }
        }

        // MARK: Context Menu

        private final class MenuClosure: NSObject {
            let run: @MainActor () -> Void
            init(_ run: @escaping @MainActor () -> Void) { self.run = run }
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else { return }
            let row = table.clickedRow
            guard items.indices.contains(row), let thread = items[row].thread else { return }

            // If right-clicking one of several picked rows, act on all picked rows; otherwise just this row.
            let targetIds: [String] = window.picked.contains(thread.id) && window.picked.count > 1
                ? rows.map(\.id).filter(window.picked.contains)
                : [thread.id]
            let isBulk = targetIds.count > 1

            func addItem(_ title: String, to targetMenu: NSMenu = menu, action: @escaping @MainActor () -> Void) {
                let item = NSMenuItem(title: title, action: #selector(runContextAction(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = MenuClosure(action)
                targetMenu.addItem(item)
            }

            // Move to Split submenu (includes Newsletters training target).
            if model.learnsTriage {
                let splitMenu = NSMenu(title: "Move to Split")
                if isBulk {
                    for move in model.bulkLaneMoves() {
                        addItem(move.title, to: splitMenu) { [weak self] in
                            guard let self else { return }
                            self.model.teachBulk(move, threadIds: targetIds)
                            self.window.picked.removeAll()
                        }
                    }
                } else if let teach = model.laneMoves(for: thread.id) {
                    for move in teach.moves {
                        addItem(move.title, to: splitMenu) { [weak self] in
                            self?.model.teach(move, target: teach.target, forSender: false)
                        }
                    }
                    if !teach.sender.isEmpty {
                        splitMenu.addItem(.separator())
                        let alwaysMenu = NSMenu(title: "Always for \(teach.sender)")
                        for move in teach.moves {
                            addItem(move.title, to: alwaysMenu) { [weak self] in
                                self?.model.teach(move, target: teach.target, forSender: true)
                            }
                        }
                        let alwaysItem = NSMenuItem(title: "Always for \(teach.sender)", action: nil, keyEquivalent: "")
                        alwaysItem.submenu = alwaysMenu
                        splitMenu.addItem(alwaysItem)
                    }
                }
                if !splitMenu.items.isEmpty {
                    let parent = NSMenuItem(title: isBulk ? "Move \(targetIds.count) to Split" : "Move to Split", action: nil, keyEquivalent: "")
                    parent.submenu = splitMenu
                    menu.addItem(parent)
                    menu.addItem(.separator())
                }
            }

            if model.offers(.done) {
                let label = model.doneLabel
                addItem(isBulk ? "\(label) (\(targetIds.count))" : label) { [weak self] in self?.window.act(.done, on: targetIds) }
            } else if model.offers(.inbox) {
                addItem(isBulk ? "Move \(targetIds.count) to Inbox" : "Move to Inbox") { [weak self] in self?.window.act(.inbox, on: targetIds) }
            }
            if model.selectedMailbox == .role("snoozed") {
                addItem(isBulk ? "Unsnooze (\(targetIds.count))" : "Unsnooze") { [weak self] in self?.model.unsnooze(targetIds) }
            } else if model.canSnooze, !model.snoozable(targetIds).isEmpty {
                addItem("Snooze…") { [weak self] in self?.window.openSnooze(on: targetIds) }
            }
            addItem(thread.flagged && !isBulk ? "Unstar" : "Star") { [weak self] in self?.window.act(.star, on: targetIds) }
            addItem(thread.unreadCount > 0 && !isBulk ? "Mark as Read" : "Mark as Unread") { [weak self] in self?.window.act(.read, on: targetIds) }
            menu.addItem(.separator())
            if model.offers(.trash) {
                addItem("Delete") { [weak self] in self?.window.act(.trash, on: targetIds) }
            }
            if model.offers(.spam) {
                menu.addItem(.separator())
                addItem("Mark as Spam") { [weak self] in self?.window.act(.spam, on: targetIds) }
            }
        }

        @objc private func runContextAction(_ sender: NSMenuItem) {
            guard let closure = sender.representedObject as? MenuClosure else { return }
            closure.run()
        }
    }

    /// The focus bar keeps its leading stroke even when the table loses keyboard focus.
    final class FocusRowView: NSTableRowView {
        override func drawSelection(in dirtyRect: NSRect) {
            NSColor(Theme.selection).setFill()
            bounds.fill()
            NSColor(Theme.emphasis).setFill()
            NSRect(x: 0, y: bounds.minY + 6, width: 2, height: bounds.height - 12).fill()
        }
        override var isEmphasized: Bool { get { true } set {} }
    }

    final class DayCell: NSTableCellView {
        static let id = NSUserInterfaceItemIdentifier("DayCell")
        let text = NSTextField(labelWithString: "")
        private static let book = NSFont(name: "IowanOldStyle-Italic", size: 17.5)
            ?? NSFont(name: "Georgia-Italic", size: 17.5)
            ?? NSFontManager.shared.convert(.systemFont(ofSize: 17.5), toHaveTrait: .italicFontMask)

        func applyTheme() {
            text.font = Theme.current == .vellum ? Self.book : .systemFont(ofSize: 13.5)
            text.textColor = NSColor(Theme.secondary)
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard Theme.current == .vellum else { return }
            let x = text.frame.maxX + 14
            let width = bounds.width - Coordinator.inset - 24 - x
            guard width > 0 else { return }
            NSColor(Theme.hairline).setFill()
            NSRect(x: x, y: text.frame.midY.rounded(), width: width, height: 1).fill()
        }

        init() {
            super.init(frame: .zero)
            identifier = Self.id
            text.translatesAutoresizingMaskIntoConstraints = false
            addSubview(text)
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Coordinator.inset + 28),
                text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
            ])
        }
        required init?(coder: NSCoder) { fatalError() }
    }

    final class Cell: NSTableCellView {
        static let id = NSUserInterfaceItemIdentifier("ThreadCell")
        private var host: NSHostingView<ThreadRowView>?
        /// The select circle where the unread dot's column starts: empty on the hovered row, a check on a picked
        /// one, which also gets a tint. Clicking it picks or unpicks the row, as ⌘-click does.
        private let check = NSButton()
        var toggle: () -> Void = {}

        init() {
            super.init(frame: .zero)
            identifier = Self.id
            wantsLayer = true
            check.isBordered = false
            check.imagePosition = .imageOnly
            check.imageScaling = .scaleNone
            check.target = self
            check.action = #selector(tapped)
            check.translatesAutoresizingMaskIntoConstraints = false
            check.isHidden = true
        }

        @objc private func tapped() { toggle() }

        private static func circle(_ name: String) -> NSImage? {
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        }
        required init?(coder: NSCoder) { fatalError() }
        /// The focus bar is a light fill, so the check keeps its blue there instead of turning white.
        override var backgroundStyle: NSView.BackgroundStyle { get { .normal } set {} }

        private var buttons: NSHostingView<RowButtons>?

        func applyTheme(picked: Bool) {
            check.contentTintColor = NSColor(picked ? Theme.accent : Theme.secondary)
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            host?.layer?.backgroundColor = picked ? NSColor(rgb: Theme.S.accent.rgb(dark: dark)).withAlphaComponent(dark ? 0.22 : 0.08).cgColor : nil
        }

        func show(_ row: ThreadSummary, model: AccountModel, terms: [String], picked: Bool, hovered: Bool = false, actions: RowButtons.Actions?) {
            check.isHidden = !picked && !hovered
            check.image = Self.circle(picked ? "checkmark.circle.fill" : "circle")
            check.setAccessibilityLabel(picked ? "Deselect" : "Select")
            check.toolTip = picked ? "Deselect  X" : "Select  X"
            let view = ThreadRowView(row: row, terms: terms, hidesTrailing: actions != nil, hidesDot: !check.isHidden, model: model)
            if let host {
                if host.rootView != view { host.rootView = view }
            } else {
                let host = NSHostingView(rootView: view)
                host.translatesAutoresizingMaskIntoConstraints = false
                addSubview(host)
                addSubview(check)
                NSLayoutConstraint.activate([
                    host.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Coordinator.inset),
                    host.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Coordinator.inset),
                    host.topAnchor.constraint(equalTo: topAnchor),
                    host.bottomAnchor.constraint(equalTo: bottomAnchor),
                    check.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Coordinator.inset + 4),
                    check.centerYAnchor.constraint(equalTo: centerYAnchor),
                    check.widthAnchor.constraint(equalToConstant: 20),
                    check.heightAnchor.constraint(equalToConstant: 20),
                ])
                host.wantsLayer = true
                host.layer?.cornerRadius = Metrics.rowRadius
                self.host = host
            }
            applyTheme(picked: picked)
            if let actions {
                if let buttons { buttons.rootView = RowButtons(actions: actions); buttons.isHidden = false } else {
                    let b = NSHostingView(rootView: RowButtons(actions: actions))
                    b.translatesAutoresizingMaskIntoConstraints = false
                    addSubview(b)
                    NSLayoutConstraint.activate([
                        b.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(Coordinator.inset + 6)),
                        b.centerYAnchor.constraint(equalTo: centerYAnchor),
                    ])
                    buttons = b
                }
            } else {
                buttons?.isHidden = true
            }
        }
    }
}

/// Done and More on the hovered or selected row (MailInbox artboard). Each has its key in the tooltip.
struct RowButtons: View {
    struct Actions {
        var inbox = false
        var doneLabel = "Done"
        var done: () -> Void
        var snooze: (() -> Void)?
        var unsnooze: (() -> Void)?
        var star: () -> Void
        var read: () -> Void
        var label: () -> Void
        var move: () -> Void
        var spam: (() -> Void)?
        var trash: (() -> Void)?
    }
    let actions: Actions

    var body: some View {
        HStack(spacing: 2) {
            if let unsnooze = actions.unsnooze {
                RowIcon("bell.slash", "Unsnooze", action: unsnooze)
            } else {
                RowIcon(actions.inbox ? "tray.and.arrow.up" : "checkmark", actions.inbox ? "Move to Inbox" : actions.doneLabel + "  E", action: actions.done)
                if let snooze = actions.snooze {
                    RowIcon("clock", "Snooze  H", action: snooze)
                }
            }
            Menu {
                if let snooze = actions.snooze { Button("Snooze…  H", action: snooze) }
                if let unsnooze = actions.unsnooze { Button("Unsnooze", action: unsnooze) }
                Button("Star  S", action: actions.star)
                Button("Mark Read or Unread  U", action: actions.read)
                Button("Label…  L", action: actions.label)
                Button("Move…  V", action: actions.move)
                if let trash = actions.trash { Button("Delete  #", action: trash) }
                if let spam = actions.spam { Divider(); Button("Mark as Spam  !", action: spam) }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("More").accessibilityLabel(spokenLabel("More"))
        }
    }
}

/// A 28 pt icon button with its key in the tooltip, as the artboards draw them.
/// What VoiceOver says for a control whose tooltip is `help`: the tooltip without its key ("Label  L" is "Label").
func spokenLabel(_ help: String) -> String {
    String(help.components(separatedBy: "  ").first ?? help)
}

struct RowIcon: View {
    let name: String
    let help: String
    let action: () -> Void
    @State private var hover = false

    init(_ name: String, _ help: String, action: @escaping () -> Void) {
        self.name = name
        self.help = help
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 13.5, weight: .medium)).foregroundStyle(Theme.ink)
                .frame(width: 28, height: 28)
                .background(hover ? Theme.hairline : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help).accessibilityLabel(spokenLabel(help))
    }
}

/// The mail list's table, so the key router can tell it from other tables in the window (the day panel's list).
final class MailTable: NSTableView {
    var hovered: (Int?) -> Void = { _ in }
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let r = row(at: convert(event.locationInWindow, from: nil))
        hovered(r >= 0 ? r : nil)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hovered(nil)
    }
}
