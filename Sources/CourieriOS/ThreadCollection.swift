#if os(iOS)
import MailCore
import MailUI
import SwiftUI
import UIKit

/// The iPhone thread list: a recycling `UICollectionView` list (spike C1, design.md "List view"). Only visible
/// rows have cells, each hosting the shared `ThreadRowView`. A swipe either way runs the action set for it, holding
/// a row shows its actions, and selection mode picks rows for the selection bar; pull to sync, or pull for `pull`'s
/// choices when given (`PullMenuView`). A header, when given, scrolls with the rows above them (design.md "iPhone").
struct ThreadCollection: UIViewRepresentable {
    let model: AccountModel
    let app: AppState
    let theme: MailTheme
    /// Selection mode: tapping a row picks it, and `picked` holds the picked rows.
    var selecting = false
    @Binding var picked: Set<String>
    /// Starts selection mode, with a row picked when it began from one.
    var startSelecting: ((String?) -> Void)? = nil
    /// What a swipe right and a swipe left offer, the full swipe's first; empty for none.
    var leading: [SwipeItem] = [.action(.done), .action(.star)]
    var trailing: [SwipeItem] = [.action(.trash), .action(.read)]
    /// What scrolls above the rows, such as the sync status and a sign-in code. It updates itself from what it
    /// observes; a change of `headerKey` hosts it again, for what it was given rather than observes.
    var header: AnyView? = nil
    var headerKey = 0
    /// Changes when row badges outside `ThreadSummary` (e.g. Sent read receipts, Snooze badges) update.
    var rowMetaKey = 0
    let open: (String) -> Void
    /// Room under the last row for a bar floating over the list.
    var bottomInset: CGFloat = 0
    /// The open thread stays highlighted: it is shown beside the list, not over it.
    var showsSelection = false
    /// The list this view shows. While another list is selected, this one keeps its rows and place.
    var list: MailboxSelector? = nil
    /// Direction (`+1` next split, `-1` previous split, `0` none) for sliding between splits.
    var splitDirection = 0
    /// Each change of `revealToken` scrolls `reveal`'s row into view if it is off screen.
    var reveal: String? = nil
    var revealToken = 0
    /// A search's words, which rows mark, and the first row only the server found, set apart under a heading.
    var terms: [String] = []
    var serverStart: String? = nil
    /// The pull-down's choices in place of pull to sync: the inbox's.
    var pull: PullActions? = nil
    /// Horizontal swipe callback (`+1` next split, `-1` previous split): two-finger swipe anywhere on the list,
    /// or a single-finger swipe on any blank area below/outside thread rows so row swipe actions keep priority.
    var onSplitSwipe: ((Int) -> Void)? = nil
    /// Called when the user triggers a triage/menu action directly from the list.
    var onAction: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(model: model, app: app, open: open, picked: $picked) }

    func makeUIView(context: Context) -> UICollectionView {
        let c = context.coordinator
        var config = UICollectionLayoutListConfiguration(appearance: .plain)
        config.showsSeparators = true
        let rowSection = Coordinator.rowSection
        config.itemSeparatorHandler = { path, base in
            var c = base
            c.color = UIColor(Theme.rowRule)
            c.topSeparatorVisibility = .hidden
            c.bottomSeparatorVisibility = path.section == rowSection ? .automatic : .hidden
            c.bottomSeparatorInsets = NSDirectionalEdgeInsets(top: 0, leading: 24, bottom: 0, trailing: 20)
            return c
        }
        config.backgroundColor = .clear
        config.leadingSwipeActionsConfigurationProvider = { [weak c] path in c?.swipe(path, leading: true) }
        config.trailingSwipeActionsConfigurationProvider = { [weak c] path in c?.swipe(path, leading: false) }
        let view = ListView(frame: .zero, collectionViewLayout: UICollectionViewCompositionalLayout.list(using: config))
        view.backgroundColor = .clear
        view.keyboardDismissMode = .interactive
        view.dataSource = c
        view.delegate = c
        view.allowsMultipleSelectionDuringEditing = true
        view.register(UICollectionViewListCell.self, forCellWithReuseIdentifier: Coordinator.cellId)
        view.register(UICollectionViewListCell.self, forCellWithReuseIdentifier: Coordinator.headerCellId)
        if pull == nil {
            let refresh = UIRefreshControl()
            refresh.addTarget(c, action: #selector(Coordinator.refresh(_:)), for: .valueChanged)
            view.refreshControl = refresh
        } else {
            let menu = PullMenuView()
            view.pullMenu = menu
            view.addSubview(menu)
            view.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Refresh") { [weak c] _ in
                c?.model.syncNow()
                return true
            }]
        }
        view.contentInset.bottom = bottomInset
        view.verticalScrollIndicatorInsets.bottom = bottomInset
        if onSplitSwipe != nil {
            let left = UISwipeGestureRecognizer(target: c, action: #selector(Coordinator.splitSwipeLeft))
            left.direction = .left
            left.numberOfTouchesRequired = 2
            view.addGestureRecognizer(left)
            let right = UISwipeGestureRecognizer(target: c, action: #selector(Coordinator.splitSwipeRight))
            right.direction = .right
            right.numberOfTouchesRequired = 2
            view.addGestureRecognizer(right)

            let blankPan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.blankAreaSplitPanned(_:)))
            blankPan.maximumNumberOfTouches = 1
            blankPan.delegate = c
            view.addGestureRecognizer(blankPan)
            c.blankAreaSplitPan = blankPan
        }
        c.view = view
        c.onSplitSwipe = onSplitSwipe
        c.onAction = onAction
        c.header = header
        c.headerKey = headerKey
        c.rowMetaKey = rowMetaKey
        c.update(self)
        c.revealToken = revealToken
        c.isCurrent = list == nil || model.selectedMailbox == list
        c.shownList = list
        c.apply(c.isCurrent ? model.rows : [], terms: terms, serverStart: serverStart)
        return view
    }

    func updateUIView(_ view: UICollectionView, context: Context) {
        let c = context.coordinator
        if c.theme != theme {
            c.theme = theme
            view.collectionViewLayout.invalidateLayout()
            (view as? ListView)?.paintFade()
            for cell in view.visibleCells { cell.setNeedsUpdateConfiguration() }
        }
        c.open = open
        c.onSplitSwipe = onSplitSwipe
        c.onAction = onAction
        if view.contentInset.bottom != bottomInset {
            view.contentInset.bottom = bottomInset
            view.verticalScrollIndicatorInsets.bottom = bottomInset
        }
        c.update(self)
        if view.isEditing != selecting { view.isEditing = selecting }
        c.isCurrent = list == nil || model.selectedMailbox == list
        if c.shownList != list {
            let animateDirection = (c.shownList?.isLane == true && list?.isLane == true) ? splitDirection : 0
            let snapshot: UIView? = (animateDirection != 0 && view.window != nil && view.bounds.width > 0)
                ? view.snapshotView(afterScreenUpdates: false) : nil
            c.shownList = list
            c.header = header
            c.headerKey = headerKey
            c.rowMetaKey = rowMetaKey
            c.replaceAll(c.isCurrent ? model.rows : [], terms: terms, serverStart: serverStart)
            view.layoutIfNeeded()
            let top = -view.adjustedContentInset.top
            view.setContentOffset(CGPoint(x: 0, y: top), animated: false)
            (view as? ListView)?.atTop = true
            if let snapshot, let container = view.superview {
                let shift: CGFloat = animateDirection > 0 ? 44 : -44
                snapshot.frame = view.frame
                snapshot.isUserInteractionEnabled = false
                container.addSubview(snapshot)
                view.transform = CGAffineTransform(translationX: shift, y: 0)
                view.alpha = 0.25
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                    view.transform = .identity
                    view.alpha = 1
                    snapshot.transform = CGAffineTransform(translationX: -shift * 0.65, y: 0)
                    snapshot.alpha = 0
                } completion: { _ in
                    snapshot.removeFromSuperview()
                }
            }
        } else {
            c.setHeader(header, key: headerKey)
            if c.isCurrent { c.apply(model.rows, terms: terms, serverStart: serverStart) }
            if c.rowMetaKey != rowMetaKey {
                c.rowMetaKey = rowMetaKey
                let visibleRows = view.indexPathsForVisibleItems.filter { $0.section == Coordinator.rowSection }
                if !visibleRows.isEmpty { view.reconfigureItems(at: visibleRows) }
            }
        }
        c.showsSelection = showsSelection
        c.syncSelection()
        if c.revealToken != revealToken {
            c.revealToken = revealToken
            if let reveal { DispatchQueue.main.async { c.reveal(reveal) } }
        }
        if case .syncing = model.status {} else { view.refreshControl?.endRefreshing() }
        c.endPullRefresh()
    }

    /// A list that stays at its top while it is there: when the header above the rows grows (a sign-in code
    /// arrives, the status line shows), the rows move down under it instead of the header scrolling out of sight.
    /// Scrolled rows fade out under the title above the list instead of being cut off by it.
    final class ListView: UICollectionView {
        var atTop = true
        var pullMenu: PullMenuView?
        var pullHold: CGFloat = 0
        var pulled: CGFloat { max(0, -contentOffset.y - (adjustedContentInset.top - contentInset.top) - pullHold) }
        private let fade = CAGradientLayer()
        private static let fadeHeight: CGFloat = 14

        override init(frame: CGRect, collectionViewLayout layout: UICollectionViewLayout) {
            super.init(frame: frame, collectionViewLayout: layout)
            fade.zPosition = 1_000
            layer.addSublayer(fade)
            paintFade()
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (list: ListView, _) in list.paintFade() }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        func paintFade() {
            let ground = UIColor(Theme.ground).resolvedColor(with: traitCollection)
            fade.colors = [ground.cgColor, ground.withAlphaComponent(0).cgColor]
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let top = -adjustedContentInset.top
            if atTop, !isTracking, !isDecelerating, abs(contentOffset.y - top) > 0.5 { contentOffset.y = top }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fade.frame = CGRect(x: 0, y: contentOffset.y + adjustedContentInset.top, width: bounds.width, height: Self.fadeHeight)
            fade.opacity = Float(min(max((contentOffset.y - top) / Self.fadeHeight, 0), 1))
            CATransaction.commit()
            if let pullMenu {
                let safe = adjustedContentInset.top - contentInset.top
                pullMenu.frame = CGRect(x: 0, y: contentOffset.y + safe, width: bounds.width, height: max(0, -contentOffset.y - safe))
            }
        }
    }

    @MainActor final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate, UIGestureRecognizerDelegate {
        static let cellId = "thread"
        static let headerCellId = "header"
        static let headerSection = 0, rowSection = 1
        let model: AccountModel
        let app: AppState
        var theme = Theme.current
        var open: (String) -> Void
        var onSplitSwipe: ((Int) -> Void)? = nil
        var onAction: (() -> Void)? = nil
        weak var blankAreaSplitPan: UIPanGestureRecognizer?
        weak var view: UICollectionView?
        var isCurrent = true
        var shownList: MailboxSelector? = nil
        var revealToken = 0
        var picked: Binding<Set<String>>
        var startSelecting: ((String?) -> Void)?
        var leading: [SwipeItem] = []
        var trailing: [SwipeItem] = []
        private var rows: [ThreadSummary] = []
        private var terms: [String] = []
        private var serverStart: String?
        var header: AnyView?
        var headerKey = 0
        var rowMetaKey = 0

        init(model: AccountModel, app: AppState, open: @escaping (String) -> Void, picked: Binding<Set<String>>) {
            self.model = model
            self.app = app
            self.open = open
            self.picked = picked
        }

        func setHeader(_ next: AnyView?, key: Int) {
            guard let view else { return }
            if (next == nil) != (header == nil) {
                header = next; headerKey = key
                view.reloadData()
            } else if key != headerKey {
                header = next; headerKey = key
                if next != nil { view.reconfigureItems(at: [IndexPath(item: 0, section: Self.headerSection)]) }
            } else {
                header = next
            }
        }

        func update(_ v: ThreadCollection) {
            picked = v.$picked
            startSelecting = v.startSelecting
            leading = v.leading
            trailing = v.trailing
            pull = v.pull
        }

        func replaceAll(_ next: [ThreadSummary], terms nextTerms: [String] = [], serverStart nextStart: String? = nil) {
            guard let view else { return }
            rows = next
            terms = nextTerms
            serverStart = nextStart
            view.reloadData()
        }

        func apply(_ next: [ThreadSummary], terms nextTerms: [String] = [], serverStart nextStart: String? = nil) {
            guard let view else { return }
            if nextTerms != terms || nextStart != serverStart {
                rows = next; terms = nextTerms; serverStart = nextStart
                view.reloadData()
                return
            }
            guard next != rows else { return }
            enum RowUpdate { case reconfigure([IndexPath]), delete([IndexPath]) }
            let update: RowUpdate
            if next.count == rows.count, zip(next, rows).allSatisfy({ $0.id == $1.id }) {
                update = .reconfigure(next.indices.filter { next[$0] != rows[$0] }.map { IndexPath(item: $0, section: Self.rowSection) })
            } else if next.count < rows.count, let removed = RowDiff.removals(from: rows, to: next) {
                update = .delete(removed.map { IndexPath(item: $0, section: Self.rowSection) })
            } else {
                rows = next
                view.reloadData()
                return
            }
            view.performBatchUpdates {
                rows = next
                switch update {
                case .reconfigure(let paths): view.reconfigureItems(at: paths)
                case .delete(let paths): view.deleteItems(at: paths)
                }
            }
        }

        func numberOfSections(in cv: UICollectionView) -> Int { 2 }

        func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            switch section {
            case Self.headerSection: header == nil ? 0 : 1
            default: rows.count
            }
        }

        func collectionView(_ cv: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
            if path.section == Self.headerSection {
                let cell = cv.dequeueReusableCell(withReuseIdentifier: Self.headerCellId, for: path) as! UICollectionViewListCell
                let header = header ?? AnyView(EmptyView())
                cell.contentConfiguration = UIHostingConfiguration { header }.margins(.all, 0).minSize(height: 0)
                cell.backgroundConfiguration = .clear()
                cell.accessories = []
                return cell
            }
            let cell = cv.dequeueReusableCell(withReuseIdentifier: Self.cellId, for: path) as! UICollectionViewListCell
            cell.accessories = [.multiselect(displayed: .whenEditing)]
            let row = rows[path.item], terms = terms, model = model
            if row.id == serverStart {
                cell.contentConfiguration = UIHostingConfiguration {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Found on the server").scaledFont(13, weight: .semibold).foregroundStyle(Theme.secondary)
                            .padding(.leading, 24).padding(.top, 14).padding(.bottom, 2)
                        ThreadRowView(row: row, terms: terms, model: model).equatable()
                    }
                }
                .margins(.all, 0)
            } else {
                cell.contentConfiguration = UIHostingConfiguration { ThreadRowView(row: row, terms: terms, model: model).equatable() }
                    .margins(.all, 0)
            }
            cell.configurationUpdateHandler = { cell, state in
                var bg = UIBackgroundConfiguration.listCell()
                bg.backgroundColor = state.isSelected || state.isHighlighted ? UIColor(Theme.focus) : .clear
                cell.backgroundConfiguration = bg
            }
            if path.item == rows.count - 1, isCurrent {
                let targetList = shownList
                DispatchQueue.main.async { [model] in
                    if targetList == nil || model.selectedMailbox == targetList { model.loadMore() }
                }
            }
            return cell
        }

        var showsSelection = false

        func reveal(_ id: String) {
            guard let view, let i = rows.firstIndex(where: { $0.id == id }) else { return }
            let path = IndexPath(item: i, section: Self.rowSection)
            view.layoutIfNeeded()
            if let cell = view.cellForItem(at: path) {
                let visible = view.bounds.inset(by: view.adjustedContentInset)
                if visible.contains(cell.frame) { return }
            }
            (view as? ListView)?.atTop = false
            view.scrollToItem(at: path, at: .centeredVertically, animated: false)
        }

        func syncSelection() {
            guard let view else { return }
            if view.isEditing {
                let want = Set(rows.indices.filter { picked.wrappedValue.contains(rows[$0].id) }.map { IndexPath(item: $0, section: Self.rowSection) })
                let have = Set(view.indexPathsForSelectedItems ?? [])
                for p in have.subtracting(want) { view.deselectItem(at: p, animated: false) }
                for p in want.subtracting(have) { view.selectItem(at: p, animated: false, scrollPosition: []) }
                return
            }
            let want = showsSelection ? model.selection.flatMap { id in rows.firstIndex { $0.id == id } }.map { IndexPath(item: $0, section: Self.rowSection) } : nil
            let have = view.indexPathsForSelectedItems ?? []
            if let want { if have != [want] { view.selectItem(at: want, animated: false, scrollPosition: []) } }
            else { for p in have { view.deselectItem(at: p, animated: false) } }
        }

        func collectionView(_ cv: UICollectionView, shouldHighlightItemAt path: IndexPath) -> Bool {
            path.section != Self.headerSection
        }

        func collectionView(_ cv: UICollectionView, shouldSelectItemAt path: IndexPath) -> Bool {
            path.section == Self.rowSection
        }

        func collectionView(_ cv: UICollectionView, didSelectItemAt path: IndexPath) {
            if cv.isEditing {
                if path.section == Self.rowSection, rows.indices.contains(path.item) {
                    Haptics.selection()
                    picked.wrappedValue.insert(rows[path.item].id)
                }
                return
            }
            if !showsSelection { cv.deselectItem(at: path, animated: true) }
            guard path.section == Self.rowSection, rows.indices.contains(path.item) else { return }
            open(rows[path.item].id)
        }

        func collectionView(_ cv: UICollectionView, didDeselectItemAt path: IndexPath) {
            guard cv.isEditing, path.section == Self.rowSection, rows.indices.contains(path.item) else { return }
            Haptics.selection()
            picked.wrappedValue.remove(rows[path.item].id)
        }

        func collectionView(_ cv: UICollectionView, shouldBeginMultipleSelectionInteractionAt path: IndexPath) -> Bool {
            startSelecting != nil && path.section == Self.rowSection
        }

        func collectionView(_ cv: UICollectionView, didBeginMultipleSelectionInteractionAt path: IndexPath) {
            guard let startSelecting else { return }
            Haptics.selection()
            cv.isEditing = true
            startSelecting(nil)
        }

        func swipe(_ path: IndexPath, leading: Bool) -> UISwipeActionsConfiguration? {
            guard view?.isEditing != true, path.section == Self.rowSection, rows.indices.contains(path.item) else { return nil }
            let id = rows[path.item].id
            if leading && model.selectedMailbox == .role("snoozed") && model.activeSnooze(for: id) != nil {
                Haptics.selection()
                let unsnooze = UIContextualAction(style: .normal, title: "Unsnooze") { [weak self, model] _, _, finish in
                    Haptics.light()
                    self?.onAction?()
                    model.unsnooze([id])
                    finish(true)
                }
                unsnooze.image = UIImage(systemName: "bell.slash")
                unsnooze.backgroundColor = UIColor(Theme.accent)
                let config = UISwipeActionsConfiguration(actions: [unsnooze])
                config.performsFirstActionWithFullSwipe = true
                return config
            }
            let expected = model.shownSourceIds([id], reading: false)
            let choices = model.swipeActions(leading ? self.leading : self.trailing, for: id)
            let actions = choices.items.map { item -> UIContextualAction in
                guard case .action(let action) = item else { return moveAction(id, at: path) }
                let marks = model.marks(action, [id])
                let a = UIContextualAction(style: .normal, title: action == .done ? model.doneLabel : action.title(marks: marks, quick: model.quickActions)) { [weak self, app, model] _, _, finish in
                    Haptics.perform(action)
                    self?.onAction?()
                    app.perform(action, on: [id], in: model, expected: expected)
                    finish(true)
                }
                a.image = UIImage(systemName: action.icon(marks: marks, quick: model.quickActions))
                a.backgroundColor = UIColor(action.tint)
                return a
            }
            guard !actions.isEmpty else { return nil }
            Haptics.selection()
            let config = UISwipeActionsConfiguration(actions: actions)
            config.performsFirstActionWithFullSwipe = choices.fullSwipe
            return config
        }

        private func moveAction(_ id: String, at path: IndexPath) -> UIContextualAction {
            let a = UIContextualAction(style: .normal, title: "Move") { [weak self] _, _, finish in
                Haptics.light()
                finish(true)
                self?.chooseMove(id, at: path)
            }
            a.image = UIImage(systemName: "tray.and.arrow.down")
            a.backgroundColor = UIColor(Theme.label)
            return a
        }

        private func chooseMove(_ id: String, at path: IndexPath) {
            guard let cv = view, let host = Self.presenter(from: cv) else { return }
            let model = model, app = app
            let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
            if let t = model.laneMoves(for: id) {
                for m in t.moves {
                    sheet.addAction(UIAlertAction(title: m.title, style: .default) { [weak self] _ in
                        Haptics.medium()
                        self?.onAction?()
                        model.teach(m, target: t.target, forSender: false)
                    })
                }
                if !t.sender.isEmpty {
                    sheet.addAction(UIAlertAction(title: "Always for \(t.sender)…", style: .default) { [weak self] _ in
                        self?.chooseMoveForSender(t, at: path)
                    })
                }
            }
            if model.offers(.spam) {
                sheet.addAction(UIAlertAction(title: RowAction.spam.title(long: true), style: .destructive) { [weak self] _ in
                    Haptics.rigid()
                    self?.onAction?()
                    app.perform(.spam, on: [id], in: model)
                })
            }
            guard !sheet.actions.isEmpty else { return }
            sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            if let pop = sheet.popoverPresentationController, let cell = cv.cellForItem(at: path) {
                pop.sourceView = cell
                pop.sourceRect = cell.bounds
            }
            host.present(sheet, animated: true)
        }

        private func chooseMoveForSender(_ teach: (target: TriageTarget, sender: String, moves: [AccountModel.LaneMove]), at path: IndexPath) {
            guard let cv = view, let host = Self.presenter(from: cv) else { return }
            let model = model
            let sheet = UIAlertController(title: "Always move \(teach.sender) to", message: nil, preferredStyle: .actionSheet)
            for m in teach.moves {
                sheet.addAction(UIAlertAction(title: m.title, style: .default) { [weak self] _ in
                    Haptics.medium()
                    self?.onAction?()
                    model.teach(m, target: teach.target, forSender: true)
                })
            }
            sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            if let pop = sheet.popoverPresentationController, let cell = cv.cellForItem(at: path) {
                pop.sourceView = cell
                pop.sourceRect = cell.bounds
            }
            host.present(sheet, animated: true)
        }

        private static func presenter(from view: UIView) -> UIViewController? {
            var r: UIResponder? = view
            while let next = r?.next, !(r is UIViewController) { r = next }
            var top = r as? UIViewController
            while let p = top?.presentedViewController { top = p }
            return top
        }

        // MARK: Holding a row

        func collectionView(_ cv: UICollectionView, contextMenuConfigurationForItemsAt paths: [IndexPath],
                            point: CGPoint) -> UIContextMenuConfiguration? {
            guard !cv.isEditing, paths.count == 1, let path = paths.first, path.section == Self.rowSection, rows.indices.contains(path.item) else { return nil }
            let id = rows[path.item].id
            return UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil) { [weak self] _ in self?.menu(for: id) }
        }

        func menu(for id: String) -> UIMenu {
            let app = app, model = model
            let expected = model.shownSourceIds([id], reading: false)
            func item(_ action: RowAction) -> UIAction {
                let marks = model.marks(action, [id])
                let a = UIAction(title: action == .done ? model.doneLabel : action.title(marks: marks, quick: model.quickActions, long: true),
                                 image: UIImage(systemName: action.icon(marks: marks, quick: model.quickActions))) { [weak self] _ in
                    Haptics.perform(action)
                    self?.onAction?()
                    app.perform(action, on: [id], in: model, expected: expected)
                }
                if action == .trash || action == .spam { a.attributes = .destructive }
                return a
            }
            let quick = model.quickActions.filter(\.isRunnable).map { q in
                UIAction(title: q.name, subtitle: q.summary, image: UIImage(systemName: q.icon)) { [weak self] _ in
                    Haptics.light()
                    self?.onAction?()
                    app.run(q, on: [id], in: model, expected: expected)
                }
            }
            var triage: [UIMenuElement] = [RowAction.done, .trash].filter(model.offers).map(item)
            if model.activeSnooze(for: id) != nil {
                triage.insert(UIAction(title: "Unsnooze", image: UIImage(systemName: "bell.slash")) { [weak self] _ in
                    Haptics.light()
                    self?.onAction?()
                    model.unsnooze([id])
                }, at: 0)
            }
            let shown = expected[id].flatMap { $0.isEmpty ? nil : $0 }
            let answer = [
                UIAction(title: "Reply", image: UIImage(systemName: "arrowshape.turn.up.left")) { _ in app.reply(to: id, all: false, messageId: shown, in: model) },
                UIAction(title: "Reply All", image: UIImage(systemName: "arrowshape.turn.up.left.2")) { _ in app.reply(to: id, all: true, messageId: shown, in: model) },
                UIAction(title: "Forward", image: UIImage(systemName: "arrowshape.turn.up.right")) { _ in app.forward(id, messageId: shown, in: model) },
            ]
            let mark = [RowAction.read, .star, .remind, .inbox, .notSpam].filter { model.offers($0, for: id) }.map(item)
            let spam = [RowAction.spam].filter(model.offers).map(item)
            let teach: [UIMenuElement] = model.laneMoves(for: id).map { t in
                var children: [UIMenuElement] = t.moves.map { m in
                    UIAction(title: m.title) { [weak self] _ in
                        Haptics.medium()
                        self?.onAction?()
                        model.teach(m, target: t.target, forSender: false)
                    }
                }
                if !t.sender.isEmpty {
                    let always = UIMenu(title: "Always for \(t.sender)", image: UIImage(systemName: "person.badge.clock"), children: t.moves.map { m in
                        UIAction(title: m.title) { [weak self] _ in
                            Haptics.medium()
                            self?.onAction?()
                            model.teach(m, target: t.target, forSender: true)
                        }
                    })
                    children.append(always)
                }
                return [UIMenu(title: "Move to Split", image: UIImage(systemName: "tray.and.arrow.down"), children: children)]
            } ?? []
            let select = startSelecting.map { start in
                UIAction(title: "Select", image: UIImage(systemName: "checkmark.circle")) { _ in
                    Haptics.selection()
                    start(id)
                }
            }
            return UIMenu(children: [
                UIMenu(options: .displayInline, children: quick),
                UIMenu(options: .displayInline, children: triage),
                UIMenu(options: .displayInline, children: answer),
                UIMenu(options: .displayInline, children: mark + teach),
                UIMenu(options: .displayInline, children: select.map { [$0] } ?? []),
                UIMenu(options: .displayInline, children: spam),
            ])
        }

        func scrollViewDidScroll(_ scroll: UIScrollView) {
            guard let list = scroll as? ListView else { return }
            if let menu = list.pullMenu { pullMoved(list, menu) }
            guard scroll.isTracking || scroll.isDecelerating else { return }
            list.atTop = scroll.contentOffset.y <= -scroll.adjustedContentInset.top + 1
        }

        // MARK: The pull-down

        var pull: PullActions?
        private var pullChoice: PullChoice?
        private var pullRefreshStarted: Date?
        private let pullFeedback = UISelectionFeedbackGenerator()

        private func pullMoved(_ list: ListView, _ menu: PullMenuView) {
            menu.isHidden = list.isEditing
            if list.isTracking {
                let choice = !list.isEditing && pullRefreshStarted == nil && list.pulled >= PullMenuView.line
                    ? PullChoice.at(list.panGestureRecognizer.translation(in: list).x) : nil
                if choice != pullChoice {
                    if choice != nil { pullFeedback.selectionChanged() }
                    pullChoice = choice
                }
            }
            menu.show(pulled: list.pulled, choice: pullChoice, refreshing: pullRefreshStarted != nil)
        }

        func scrollViewWillBeginDragging(_ scroll: UIScrollView) {
            if (scroll as? ListView)?.pullMenu != nil { pullFeedback.prepare() }
        }

        func scrollViewWillEndDragging(_ scroll: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
            guard let list = scroll as? ListView, let choice = pullChoice else { return }
            pullChoice = nil
            switch choice {
            case .search: DispatchQueue.main.async { [pull] in pull?.search() }
            case .commands: DispatchQueue.main.async { [pull] in pull?.commands() }
            case .refresh:
                let started = Date.now
                pullRefreshStarted = started
                list.pullHold = PullMenuView.hold
                list.contentInset.top += PullMenuView.hold
                targetContentOffset.pointee.y = -list.adjustedContentInset.top
                model.syncNow()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.endPullRefresh() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    if self?.pullRefreshStarted == started { self?.endPullRefresh(force: true) }
                }
            }
        }

        func endPullRefresh(force: Bool = false) {
            guard let started = pullRefreshStarted, let list = view as? ListView else { return }
            if !force {
                guard Date.now.timeIntervalSince(started) >= 0.8 else { return }
                if case .syncing = model.status { return }
            }
            pullRefreshStarted = nil
            let hold = list.pullHold
            list.pullHold = 0
            list.pullMenu?.show(pulled: 0, choice: nil, refreshing: false)
            UIView.animate(withDuration: 0.3) {
                list.contentInset.top -= hold
                if list.atTop, !list.isTracking { list.contentOffset.y = -list.adjustedContentInset.top }
            }
        }

        func scrollViewDidScrollToTop(_ scroll: UIScrollView) { (scroll as? ListView)?.atTop = true }

        @objc func refresh(_ control: UIRefreshControl) {
            model.syncNow()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { control.endRefreshing() }
        }

        @objc func splitSwipeLeft() { onSplitSwipe?(1) }
        @objc func splitSwipeRight() { onSplitSwipe?(-1) }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === blankAreaSplitPan,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let view else { return true }
            guard onSplitSwipe != nil, !view.isEditing, pullChoice == nil else { return false }
            if let list = view as? ListView, list.pulled >= 10 { return false }
            let velocity = pan.velocity(in: view)
            guard abs(velocity.x) > abs(velocity.y) * 1.5 else { return false }
            let location = pan.location(in: view)
            if let path = view.indexPathForItem(at: location), path.section == Self.rowSection { return false }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            guard let view else { return false }
            return gestureRecognizer === blankAreaSplitPan && other === view.panGestureRecognizer
        }

        @objc func blankAreaSplitPanned(_ pan: UIPanGestureRecognizer) {
            guard pan.state == .ended, let view, !view.isEditing, pullChoice == nil else { return }
            if let list = view as? ListView, list.pulled >= 10 { return }
            let translation = pan.translation(in: view)
            let velocity = pan.velocity(in: view)
            guard abs(translation.x) > abs(translation.y) * 1.5,
                  abs(translation.x) > 44 || abs(velocity.x) > 400 else { return }
            onSplitSwipe?(translation.x < 0 ? 1 : -1)
        }
    }
}
#endif
