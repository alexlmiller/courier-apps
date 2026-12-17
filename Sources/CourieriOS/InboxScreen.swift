#if os(iOS)
import MailCore
import MailUI
import SwiftUI
import UIKit

enum Route: Hashable {
    case thread(String)
    case stack(String)
    case agenda
    case search

    /// A route with its own list, which replaces the root list's rows while it is open.
    var hasList: Bool {
        switch self {
        case .stack, .search: true
        case .thread, .agenda: false
        }
    }

    var isThread: Bool { if case .thread = self { true } else { false } }
}

/// Where each account's list was left, so switching back restores it (design.md "Accounts"). Kept while the app runs.
@MainActor private enum LeftAt {
    static var places: [String: (path: [Route], root: MailboxSelector, sharedSplit: MailboxSelector?)] = [:]
}

/// The iPhone shell (design.md "iPhone"). Personal and shared splits use the same bottom strip.
/// The top bar holds the title and account switcher. Compose floats at the bottom.
struct InboxScreen: View {
    /// Bars and buttons grow with the text size; targets never drop under 44 points. The top icons stop at 44 so the
    /// title keeps the room.
    @ScaledMetric(relativeTo: .body) private var iconSide: CGFloat = 36
    @ScaledMetric(relativeTo: .body) private var barHeight: CGFloat = 50
    @Environment(AppState.self) private var app
    @Bindable var model: AccountModel
    @State private var path: [Route] = []
    @State private var managing = false
    /// What the root list shows; a stack replaces it while open.
    @State private var root: MailboxSelector = .lane("important")
    @State private var lastSharedSplit: MailboxSelector?
    @State private var started = false
    /// The thread read last, shown again on the way back to the list.
    @State private var lastRead: String?
    @State private var revealToken = 0
    /// Selection mode, and the rows picked in it.
    @State private var selecting = false
    @State private var picked: Set<String> = []
    @AppStorage(SwipeSettings.leadingKey) private var leading = SwipeSettings.defaultLeading
    @AppStorage(SwipeSettings.trailingKey) private var trailing = SwipeSettings.defaultTrailing
    @AppStorage(SwipeSettings.leading2Key) private var leading2 = SwipeSettings.defaultLeading2
    @AppStorage(SwipeSettings.trailing2Key) private var trailing2 = SwipeSettings.defaultTrailing2
    /// Regular width (iPhone Duo open, a large iPhone turned sideways): the list and the open thread side by side.
    /// Compact (the Duo's outer screen, any iPhone upright): one column, a thread pushed over the list. The size
    /// class decides, never the device or orientation (design.md "iPhone").
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var wide: Bool { sizeClass == .regular }
    @Environment(\.colorSchemeContrast) private var contrast
    /// Wide only: the open thread fills the screen, the list slid off to the left (`ThreadScreen.full`). Each
    /// unfold starts beside the list.
    @State private var full = false
    /// The rail runs down the trailing edge, taking the header's and the bottom bar's controls.
    @State private var railShown = false
    /// The screen's size without the keyboard, so opening it (a search, a reply) doesn't flip the Duo to its rail.
    @State private var screenSize = CGSize.zero
    // The rail and the visible calendar use the same Quick Add, including over pushed event details.
    @State private var phoneCalendar: PhoneCalendar

    init(model: AccountModel) {
        self.model = model
        _phoneCalendar = State(initialValue: PhoneCalendar(model: model))
    }

    private var showingCalendar: Bool { path.last == .agenda }
    private var owner: AccountModel { app.inboxOwner(for: model) }

    /// Calendar links can open mail, so open the calendar on its own login's navigation stack.
    private func openCalendar() {
        let login = owner
        guard app.current === model, login.hasCalendar, !showingCalendar else { return }
        if login === model { path.append(.agenda) }
        else if app.switchAccount(to: login.id) { login.dayPanel = true }
    }

    private func showPendingCalendar() {
        guard model.dayPanel else { return }
        model.dayPanel = false
        if !model.record.isShared, !showingCalendar { path.append(.agenda) }
    }

    var body: some View {
        // One structure for both widths, so the list keeps its identity (its navigation stack, scroll position and
        // open thread) when the Duo folds or unfolds. The thread filling the screen moves the list off to the left
        // instead of removing it, for the same reason.
        GeometryReader { geo in
            // The rail down the trailing edge (design.md "Layout"): any screen held sideways, and the Duo's outer
            // screen, whose status bar stands in a column at its trailing edge; there the rail shares that column.
            let inColumn = geo.safeAreaInsets.trailing - geo.safeAreaInsets.leading > 30
            let size = screenSize == .zero ? geo.size : screenSize
            let sideways = size.width > size.height
            let rail = inColumn || sideways
            let railWidth: CGFloat = inColumn ? max(56, geo.safeAreaInsets.trailing) : 68
            let marginH: CGFloat = rail && wide ? 20 : (wide ? 12 : 0)
            let marginTop: CGFloat = rail && wide ? 12 : (wide ? 6 : 0)
            let marginBottom: CGFloat = rail && wide ? 8 : (wide ? 6 : 0)
            let width = max(0, geo.size.width - marginH * (rail ? 1 : 2) - (rail && !inColumn ? railWidth : 0))
            // Calendar fills the list's stack. Keep the selection in the model and the
            // reader out of the accessibility tree until the user returns to Mail.
            let calendar = wide && showingCalendar
            let listWidth = calendar ? width : wide ? min(420, max(320, (width - 1) / 2)) : width
            let filling = wide && full && !calendar
            HStack(spacing: 0) {
            VStack(spacing: 0) {
                if wide, !rail {
                    wideTopBar(calendar: calendar)
                    Divider()
                }
                HStack(spacing: 0) {
                    list.frame(width: listWidth).accessibilityHidden(filling)
                    if wide && !calendar {
                        Divider().ignoresSafeArea()
                        reader.frame(width: filling ? width : width - listWidth - 1).clipped()
                    }
                }
                .offset(x: filling ? -(listWidth + 1) : 0)
                .frame(maxHeight: .infinity)
                if showingCalendar && !rail {
                    primaryButton(calendar: true, side: PhoneRailLayout.primary)
                        .padding(.trailing, 16).padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .padding(.top, marginTop)
            .padding(.bottom, marginBottom)
            .padding(.leading, marginH)
            .padding(.trailing, rail ? 0 : marginH)
            .frame(width: rail ? width + marginH : nil)
                if rail {
                    let layout = PhoneRailLayout(statusColumn: inColumn, wide: wide, sideways: sideways,
                                                 safeTop: geo.safeAreaInsets.top, height: geo.size.height, searching: path.last == .search)
                    railView
                        .padding(.top, layout.top)
                        .padding(.bottom, layout.bottom)
                        .frame(width: railWidth)
                        .background {
                            if Theme.current == .vellum {
                                LinearGradient(colors: [Theme.panel, Theme.panel.opacity(0)], startPoint: .top, endPoint: .bottom)
                                    .overlay(alignment: .leading) { Theme.rowRule.frame(width: 0.5) }
                                    .ignoresSafeArea(edges: .vertical)
                            }
                        }
                        .padding(.trailing, inColumn ? -geo.safeAreaInsets.trailing : 0)
                }
            }
            .environment(\.hasRail, rail)
            .background {
                Color.clear
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { screenSize = $0 }
                    .ignoresSafeArea(.keyboard)
            }
            .onChange(of: rail, initial: true) { _, now in railShown = now }
            .background(Theme.ground.ignoresSafeArea())
        }
        // Folding or unfolding keeps the open thread open: pushed over the list when narrow, beside it when wide.
        .onChange(of: wide) { _, now in
            full = false
            if now {
                path.removeAll { if case .thread = $0 { true } else { false } }
            } else if let id = model.selection, !path.contains(where: \.isThread) {
                // Folding with Calendar in front keeps the selected conversation underneath it.
                path.insert(.thread(id), at: path.firstIndex(of: .agenda) ?? path.endIndex)
            }
        }
        // With no thread open there is nothing to fill the screen with.
        .onChange(of: model.selection == nil) { _, none in
            if none, full { withAnimation(.snappy) { full = false } }
        }
    }

    /// The open thread beside the list, or a placeholder.
    @ViewBuilder private var reader: some View {
        if model.selection != nil {
            NavigationStack { ThreadScreen(model: model, full: $full) {} }
        } else {
            // Quiet, like the empty paper it stands for: the list beside it is what to look at.
            VStack(spacing: 10) {
                Image(systemName: "envelope.open").scaledFont(30, weight: .light).accessibilityHidden(true)
                Text("No conversation open").scaledFont(15)
            }
            .foregroundStyle(Theme.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(MailGround())
        }
    }

    /// A split with nothing left in it (and no recap or rollup card above the rows).
    private var splitIsEmpty: Bool {
        showingInbox && !selecting && model.rows.isEmpty && model.rollups.isEmpty && model.marketingDigest == nil
    }

    /// What an empty split says, as on the Mac.
    private var emptySplit: some View {
        Text("All done").scaledFont(15, weight: .medium).foregroundStyle(Theme.secondary)
            .allowsHitTesting(false)
            .accessibilityAddTraits(.isStaticText)
    }

    private var list: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                if selecting { SelectionHeader(model: model, picked: $picked, finish: endSelecting).padding(.top, 8).padding(.bottom, 6) } else { header }
                // What needs the user stays above the list; routine sync state and a sign-in code scroll with it, so
                // the rows keep the room on a short screen (the Duo's outer screen, an iPhone turned sideways).
                SendIssuesView(model: model)
                if InboxListHeader.status(model) == .pinned { StatusLine(model: model).padding(.horizontal, 14) }
                ThreadCollection(model: model, app: app, theme: Theme.current, selecting: selecting, picked: $picked, startSelecting: startSelecting,
                                 leading: SwipeSettings.actions(leading, leading2), trailing: SwipeSettings.actions(trailing, trailing2),
                                 header: AnyView(InboxListHeader(model: model, root: root, beacon: root == Self.inbox(model), copy: copyBeacon, open: openThread,
                                                         edit: { app.edit($0, in: model) })),
                                 headerKey: InboxListHeader.key(model, root: root, beacon: root == Self.inbox(model)), open: openThread,
                                 bottomInset: wide ? 68 : (showingInbox ? 136 : 96), showsSelection: wide, list: root, reveal: lastRead, revealToken: revealToken,
                                 pull: PullActions(search: { model.selectedMailbox = .search("") }, commands: { app.paletteOpen = true }),
                                 onSplitSwipe: { stepSplit($0) })
                .ignoresSafeArea(edges: .bottom)
                .overlay { if splitIsEmpty { emptySplit } }
            }
            .modifier(MailGround())
            .overlay(alignment: .bottom) {
                Group {
                    if selecting { SelectionBar(model: model, picked: $picked, finish: endSelecting) } else { bottomBar }
                }
                .modifier(BarGround())
            }
            .stillUnderKeyboard()
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .thread: ThreadScreen(model: model) { path.removeLast(path.count - (path.firstIndex { if case .thread = $0 { true } else { false } } ?? path.count)) }
                case .stack(let id): StackScreen(model: model, laneId: id, open: openThread, reveal: lastRead, revealToken: revealToken)
                case .agenda:
                    PhoneCalendarScreen(cal: phoneCalendar, embeddedWide: wide, close: { path.removeAll { $0 == .agenda } }) { id in
                        path.removeAll { $0 == .agenda }
                        if !wide, path.last?.isThread == true { path.removeLast() }
                        openThread(id)
                    }
                case .search: SearchScreen(model: model, open: openThread, close: closeSearch, reveal: lastRead, revealToken: revealToken)
                }
            }
            .sheet(isPresented: $managing) { SettingsSheet().toggleStyle(ThemedSwitch()) }
        }
        .tint(Theme.ink)
        .sheet(isPresented: Binding(get: { phoneCalendar.quickAdd != nil }, set: { if !$0 { phoneCalendar.quickAdd = nil } })) {
            PhoneQuickAdd(cal: phoneCalendar).presentationDetents([.large]).presentationDragIndicator(.visible)
        }
        .sheet(isPresented: Binding(get: { phoneCalendar.editor != nil }, set: { if !$0 { phoneCalendar.editor = nil } }),
               onDismiss: { phoneCalendar.editorClosed() }) {
            PhoneEventEditor(cal: phoneCalendar).toggleStyle(ThemedSwitch()).presentationDragIndicator(.visible)
        }
        .selectionFollows(model, selecting: $selecting, picked: $picked)
        .onAppear {
            // Once per screen: a list that reappears keeps the place it showed, and an account switched back to
            // shows where it was left.
            guard !started else { return }
            started = true
            if app.takeStackNavigation(for: model) {
                root = model.selectedMailbox
            } else if let left = LeftAt.places[model.id] {
                root = left.root
                lastSharedSplit = left.sharedSplit
                path = left.path.filter { !$0.isThread || (!wide && model.selection != nil) }
            } else {
                root = Self.inbox(model)
                model.selectedMailbox = root
            }
            if model.record.isShared, showingInbox { lastSharedSplit = root }
            showSelection()
            showPendingCalendar()
        }
        .onChange(of: model.lanes.map(\.id), initial: true) { _, ids in
            if case .lane(let id) = root, !ids.isEmpty, !ids.contains(id) { root = Self.inbox(model) }
        }
        .onChange(of: root) {
            if model.record.isShared, showingInbox { lastSharedSplit = root }
        }
        .onChange(of: needsVisibleSplit, initial: true) { _, needed in
            if needed { openInbox() }
        }
        .onDisappear { LeftAt.places[model.id] = (path, root, lastSharedSplit) }
        // ⌘K's calendar command or an event alert: the iPhone has no day panel, so it opens the agenda.
        .onChange(of: model.dayPanel) { showPendingCalendar() }
        .onChange(of: model.importedEventDay, initial: true) { _, day in
            guard let day else { return }
            model.importedEventDay = nil
            phoneCalendar.open = nil
            phoneCalendar.go(day)
            openCalendar()
        }
        // A command that changes the list changes the root, leaving a stack or search open over it for the list it
        // picked. Search Mail opens search.
        .onChange(of: model.selectedMailbox) { _, now in
            if now.isSearch {
                if !path.contains(.search) { path = [.search] }
                return
            }
            if path.contains(where: { if case .stack(let id) = $0 { now == .lane(id) } else { false } }) { return }
            root = now
            if path.contains(where: \.hasList) { path = [] }
        }
        .sheet(isPresented: Bindable(app).paletteOpen) {
            CommandPalette(commands: Commands.all(app, model), search: { model.selectedMailbox = .search($0) }) { app.paletteOpen = false }
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $model.pendingReminder) { request in
            ReminderPicker(count: request.threadIds.count, selectedCount: request.selectedCount) { date in
                guard app.current === model else { return }
                model.scheduleReminder(request, until: date)
            }
            .tint(Theme.ink)
        }
        // Recent opens and a contact, from the command menu or a name in a thread.
        .sheet(item: $model.sidePanel) { panel in
            Group {
                switch panel {
                case .opens: RecentOpensView(model: model) { model.sidePanel = nil }
                case .contact(let a): ContactView(model: model, address: a) { model.sidePanel = nil }
                }
            }
            .presentationDetents(panel == .opens ? [.large] : [.medium, .large])
        }
        .onChange(of: model.selection) { _, id in
            if let id { lastRead = id }
            showSelection()
        }
        // Back from a stack shows the root list again.
        .onChange(of: path) { old, now in
            if old.contains(.agenda), !now.contains(.agenda) { phoneCalendar.open = nil }
            // Something opened in the list (search, a stack, the agenda) while the thread filled the screen: the list
            // comes back to show it.
            if wide, full { withAnimation(.snappy) { full = false } }
            // Back from a thread, after maybe moving through others: the list shows the one read last.
            func threads(_ p: [Route]) -> Int { p.filter { if case .thread = $0 { true } else { false } }.count }
            if threads(now) < threads(old) { revealToken += 1 }
            // Back from a thread: nothing stays selected, so ⌘K's thread commands don't act on it unseen. When wide,
            // the thread beside the list is open, not behind it.
            if !wide, !now.contains(where: { if case .thread = $0 { true } else { false } }), model.selection != nil {
                model.selection = nil
            }
            if !now.contains(where: \.hasList), model.selectedMailbox != root {
                model.selectedMailbox = root
            }
        }
    }

    /// Upright at regular width, the same service switch lives in the top bar.
    private func wideTopBar(calendar: Bool) -> some View {
        HStack(spacing: 10) {
            serviceSwitch(inRail: false)
            Spacer(minLength: 8)
            if OfflineMarker.shows(app, model) {
                OfflineMarker(model: model).transition(.opacity)
            }
            if !calendar {
                if model.tracksOpens {
                    topIconButton("eye", label: "Recent Opens") { model.sidePanel = .opens }
                }
                topIconButton("magnifyingglass", label: "Search Mail") { model.selectedMailbox = .search("") }
                primaryButton(calendar: false, side: min(iconSide, 44) + 4)
            }
            // The calendar has no title menu, so Settings needs its own way in here.
            if calendar { topIconButton("gearshape", label: "Settings") { managing = true } }
            accounts
        }
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .padding(.vertical, 6)
    }

    @ViewBuilder private func serviceSwitch(inRail: Bool) -> some View {
        if showingCalendar || owner.hasCalendar {
            let title = showingCalendar ? "Mail" : "Calendar"
            let icon = showingCalendar ? "envelope" : "calendar"
            let flip: () -> Void = {
                if showingCalendar { path.removeLast() }
                else { openCalendar() }
            }
            if inRail {
                railButton(icon, label: title, action: flip)
            } else {
                Button(action: flip) {
                    Label(title, systemImage: icon).scaledFont(14, weight: .semibold)
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Theme.fill, in: Capsule())
                        .overlay(Capsule().strokeBorder(Theme.edge, lineWidth: 0.75))
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func topIconButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).scaledFont(16, weight: .medium).foregroundStyle(Theme.ink)
                .frame(width: min(iconSide, 44), height: min(iconSide, 44))
                .background { MailIconDisc() }
                .frame(minWidth: 40, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// The PhoneInbox top bar: the active split/mailbox title on the left, optional bulk Delete for bulk splits,
    /// and on the Duo outer screen (compact), Calendar, Recent Opens and account switcher on the right.
    /// Swiping horizontally on the header steps between splits.
    private var header: some View {
        HStack(spacing: 6) {
            mailboxMenu.layoutPriority(1)
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                if model.clears(root), !model.rows.isEmpty {
                    Button { model.clearList(root) } label: {
                        // The count says what it will do; its toast offers Undo for 15 s.
                        Text("Delete \(model.clearCount(root))")
                            .scaledFont(13.5, weight: .semibold)
                            .lineLimit(1).fixedSize()
                            .foregroundStyle(Theme.ink)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .frame(minHeight: 32)
                            .background(Theme.fill, in: Capsule())
                            .overlay(Capsule().strokeBorder(Theme.edge, lineWidth: 0.75))
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete unstarred single messages in split")
                    .padding(.trailing, 2)
                }
                if !wide, !railShown {
                    if OfflineMarker.shows(app, model) {
                        OfflineMarker(model: model).transition(.opacity)
                    }
                    if owner.hasCalendar {
                        topIconButton("calendar", label: "Calendar", action: openCalendar)
                    }
                    if model.tracksOpens {
                        topIconButton("eye", label: "Recent Opens") { model.sidePanel = .opens }
                    }
                    accounts
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .animation(.easeOut(duration: 0.2), value: OfflineMarker.shows(app, model))
        // Headroom above the title and air below it, as the Mac header has (design.md "Layout").
        .padding(.leading, 16).padding(.trailing, wide ? 14 : 10).padding(.top, 22).padding(.bottom, 10)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { g in
            guard showingInbox, abs(g.translation.width) > 2 * abs(g.translation.height), abs(g.translation.width) > 48 else { return }
            stepSplit(g.translation.width < 0 ? 1 : -1)
        })
    }

    private func copyBeacon() {
        guard let b = model.beacon, case .code(let code) = b.kind else { return }
        Pasteboard.copy(code)
        model.markCodeUsed(b.emailId)
    }

    private func startSelecting(_ id: String?) {
        selecting = true
        if let id { picked = [id] }
    }

    private func endSelecting() {
        selecting = false
        picked = []
    }

    private func openThread(_ id: String) {
        // A second tap before the first push lands pushes nothing more.
        guard wide || path.last?.isThread != true else { return }
        model.selection = id
        Frecency.shared.record(Frecency.thread(id, account: model.id))
        if !wide { path.append(.thread(id)) }
    }

    /// Compact: a thread selected from outside the list, such as by tapping an alert, is pushed over it.
    private func showSelection() {
        guard !wide, let id = model.selection, !path.contains(where: \.isThread) else { return }
        path.append(.thread(id))
    }

    /// Back from search to the list it was opened over, then the command picked there, once the list is back.
    /// Beside the list (wide), a command runs first instead, on the thread open there while its result is still
    /// listed; one that picks a list leaves search for that list.
    private func closeSearch(_ command: Command?) {
        if wide, model.selection != nil, let command {
            command.run()
            if model.selectedMailbox.isSearch { model.selectedMailbox = root } else { root = model.selectedMailbox }
            path.removeAll { $0 == .search }
            return
        }
        model.selection = nil
        model.selectedMailbox = root
        path.removeAll { $0 == .search }
        if let command { DispatchQueue.main.async { if app.current === model { command.run() } } }
    }

    private func show(_ s: MailboxSelector) {
        guard app.current === model, root != s || model.selectedMailbox != s else { return }
        endSelecting()
        lastRead = nil
        if model.selection != nil { model.selection = nil }
        _ = model.takeAlert()
        root = s
        model.selectedMailbox = s
    }

    static func inbox(_ model: AccountModel) -> MailboxSelector { Commands.inbox(model) }

    private var showingInbox: Bool { root.isLane || root == .role("inbox") }
    private var mobileSplits: [InboxTab] { app.inboxTabs(for: model) }

    private func selected(_ tab: InboxTab) -> Bool {
        app.isSelected(tab, for: model, mailbox: root)
    }

    /// Wait for a settings edit to finish. A notification may have opened a thread in a hidden split.
    private var needsVisibleSplit: Bool {
        guard started, app.current === model, showingInbox, path.isEmpty, !managing, !selecting,
              app.composer == nil, model.pinned == nil, model.record.isShared || !model.lanes.isEmpty else { return false }
        let tabs = mobileSplits
        return !tabs.isEmpty && !tabs.contains { selected($0) }
    }

    private func openInbox() {
        let tabs = mobileSplits
        // Prefer the split the folder was opened from. If it was hidden, keep the same mailbox when possible.
        if model.record.isShared {
            let shared = tabs.filter { tab in
                if case .stack(let pin) = tab { return pin.shareID == model.id }
                return false
            }
            let previous = (showingInbox ? nil : lastSharedSplit).flatMap { saved in
                shared.first { app.isSelected($0, for: model, mailbox: saved) }
            }
            let whole = shared.first { app.isSelected($0, for: model, mailbox: .role("inbox")) }
            if let target = previous ?? whole ?? shared.first {
                if let mailbox = app.routeInboxTab(target, from: model) { show(mailbox) }
                return
            }
        }
        let first = tabs.first { app.isSelected($0, for: owner, mailbox: Self.inbox(owner)) } ?? tabs.first
        if let first, let mailbox = app.routeInboxTab(first, from: model) { show(mailbox) }
    }

    private func openSplit(_ tab: InboxTab) {
        guard app.current === model, !selecting, !selected(tab) else { return }
        if let target = app.routeInboxTab(tab, from: model) { show(target) }
        else if app.current === model { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func stepSplit(_ delta: Int) {
        guard showingInbox, path.isEmpty, !selecting else { return }
        let tabs = mobileSplits
        guard let index = tabs.firstIndex(where: { selected($0) }), tabs.indices.contains(index + delta) else { return }
        openSplit(tabs[index + delta])
    }

    private var mailboxTitle: String {
        let title = Self.title(root, model)
        guard model.record.isShared else { return title }
        let tabs = mobileSplits
        if let active = tabs.first(where: { selected($0) }) { return active.name }
        let name = tabs.first { app.isSelected($0, for: model, mailbox: .role("inbox")) }?.name ?? model.record.name
        return root == .role("inbox") ? name : "\(name) · \(title)"
    }

    static func title(_ s: MailboxSelector, _ model: AccountModel) -> String {
        switch s {
        case .role(let r): PrimaryMailbox.all.first { $0.role == r }?.title ?? r.capitalized
        case .id(let id): model.mailboxes.first { $0.id == id }?.name ?? "Mailbox"
        case .lane(let id): model.lanes.first { $0.id == id }?.lane.name ?? (s == inbox(model) ? "Important" : "Split")
        case .starred: "Starred"
        case .search: "Search"
        }
    }

    private var mailboxMenu: some View {
        Menu {
            ForEach(PrimaryMailbox.all, id: \.role) { item in
                Button {
                    if item.role == "inbox" { openInbox() }
                    else { show(.role(item.role)) }
                } label: { Label(item.title, systemImage: item.icon) }
                if item.role == "inbox" { Button { show(.starred) } label: { Label("Starred", systemImage: "star") } }
            }
            if owner.hasCalendar {
                Button(action: openCalendar) { Label("Calendar", systemImage: "calendar") }
            }
            if model.tracksOpens {
                Button { model.sidePanel = .opens } label: { Label("Recent Opens", systemImage: "eye") }
            }
            Section {
                Button { startSelecting(nil) } label: { Label("Select Messages", systemImage: "checkmark.circle") }
                Button { managing = true } label: { Label("Settings", systemImage: "gearshape") }
            }
            let others = model.mailboxes.filter { m in !PrimaryMailbox.all.contains { $0.role == m.role } }
            if !others.isEmpty {
                Section("Mailboxes") {
                    ForEach(others) { m in Button { show(.id(m.id)) } label: { Label(m.name, systemImage: "folder") } }
                }
            }
        } label: {
            // The chevron says the title opens something.
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(mailboxTitle).modifier(MailHeading(size: 26))
                    .foregroundStyle(Theme.ink).lineLimit(1).minimumScaleFactor(0.6).allowsTightening(true)
                    .layoutPriority(1)
                Image(systemName: "chevron.down").scaledFont(13, weight: .bold).foregroundStyle(Theme.secondary)
            }
            .contentShape(Rectangle())
        }
        .accessibilityHint("Shows the other places")
    }

    /// The current account's avatar: a tap moves to the next account, a hold opens Settings to add or remove accounts
    /// (design.md "Accounts"). New people mail in another account shows as a dot.
    private var accounts: some View {
        let login = owner
        let others = app.loginModels.filter { $0 !== login }
        return AccountAvatar(name: login.record.name, color: app.color(of: login), current: true, size: 30,
                             badge: others.reduce(0) { $0 + $1.importantUnread })
            .frame(width: PhoneRailLayout.target, height: PhoneRailLayout.target)
            .contentShape(Rectangle())
            .onTapGesture { cycleAccount() }
            .onLongPressGesture { managing = true }
            .accessibilityLabel(others.isEmpty ? "\(login.record.name), Settings" : "\(login.record.name), next account")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: "Manage accounts") { managing = true }
    }

    private func cycleAccount() {
        // With one account there is nothing to cycle to: the tap opens Settings, where accounts are added.
        let logins = app.loginModels
        guard app.current === model else { return }
        guard logins.count > 1, let i = logins.firstIndex(where: { $0 === owner }) else {
            managing = true
            return
        }
        if app.switchAccount(to: logins[(i + 1) % logins.count].id) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func primaryButton(calendar: Bool, side: CGFloat) -> some View {
        Button {
            guard app.current === model else { return }
            if calendar { phoneCalendar.openQuickAdd() }
            else { app.compose(reply: false) }
        } label: {
            Image(systemName: calendar ? "plus" : "pencil")
                .scaledFont(side > 48 ? 20 : 17, weight: .medium)
                .foregroundStyle(Theme.current == .vellum ? Theme.onPrimary : Theme.ground)
                .frame(width: side, height: side)
                .background(Theme.current == .vellum ? Theme.primary : Theme.ink, in: Circle())
                .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
                .frame(minWidth: 48, minHeight: 48).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!calendar && !model.access.canDraft)
        .accessibilityLabel(calendar ? "New event" : "New Message")
    }

    /// Keep the account and service switch at the same height on every route. If a keyboard or
    /// short window takes away the space between the two groups, the controls scroll together.
    private var railView: some View {
        GeometryReader { geo in
            let controls = VStack(spacing: PhoneRailLayout.spacing) {
                accounts
                serviceSwitch(inRail: true)
                if !wide, path.last?.isThread == true {
                    if PhoneRailLayout.fitsBothArrows(height: geo.size.height) {
                        conversationButtons(inMenu: false)
                    } else {
                        Menu { conversationButtons(inMenu: true) } label: {
                            railIcon("chevron.up.chevron.down")
                        }
                        .accessibilityLabel("Navigate conversations")
                    }
                } else {
                    if model.tracksOpens {
                        railButton("eye", label: "Recent Opens") { model.sidePanel = .opens }
                    }
                    if OfflineMarker.shows(app, model) {
                        OfflineMarker(model: model).transition(.opacity)
                    }
                }
                Spacer(minLength: PhoneRailLayout.spacing)
                railButton("magnifyingglass", label: "Search and commands") {
                    model.selectedMailbox = .search("")
                    path = [.search]
                }
                primaryButton(calendar: showingCalendar, side: PhoneRailLayout.primary)
            }
            .frame(maxWidth: .infinity)
            ViewThatFits(in: .vertical) {
                controls
                ScrollView(.vertical, showsIndicators: false) { controls }
            }
        }
    }

    @ViewBuilder private func conversationButtons(inMenu: Bool) -> some View {
        let position = model.selection.flatMap { id in model.rows.firstIndex { $0.id == id } }
        ForEach([-1, 1], id: \.self) { step in
            let title = step < 0 ? "Previous Conversation" : "Next Conversation"
            let icon = step < 0 ? "chevron.up" : "chevron.down"
            Button { model.moveSelection(step) } label: {
                if inMenu { Label(step < 0 ? "Previous" : "Next", systemImage: icon) } else { railIcon(icon) }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .disabled(position.map { !model.rows.indices.contains($0 + step) } ?? true)
        }
    }

    private func railIcon(_ icon: String) -> some View {
        Image(systemName: icon).scaledFont(18, weight: .regular)
            .foregroundStyle(Theme.current == .vellum ? Theme.ink : Theme.secondary)
            .frame(width: PhoneRailLayout.target, height: PhoneRailLayout.target).contentShape(Rectangle())
            .background {
                if Theme.current == .vellum { MailIconDisc().frame(width: 39, height: 39) }
            }
    }

    private func railButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { railIcon(icon) }.buttonStyle(.plain).accessibilityLabel(label)
    }

    /// The floating bottom controls: undo toast, Search + Compose on compact screens (already in `wideTopBar`
    /// when open), and Superhuman-style scrollable split names pinned along the bottom edge so splits are always
    /// one tap or swipe away regardless of scroll position.
    private var bottomBar: some View {
        VStack(spacing: 8) {
            // With a thread open beside the list, the toast shows there only.
            if !(wide && model.selection != nil) {
                UndoToast(model: model)
            }
            if showingInbox, !mobileSplits.isEmpty {
                splitsStrip
            }
            if !wide, !railShown {
                HStack(spacing: 10) {
                    Button { model.selectedMailbox = .search("") } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "magnifyingglass").scaledFont(18)
                            Text("Search or command").lineLimit(1)
                        }
                        .scaledFont(16)
                        .foregroundStyle(Theme.secondary)
                        .padding(.horizontal, 18).frame(minHeight: barHeight)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .modifier(FloatingPill())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Search and commands")
                    primaryButton(calendar: false, side: barHeight)
                }
                .padding(.horizontal, 16)
                .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { g in
                    guard showingInbox, abs(g.translation.width) > 2 * abs(g.translation.height), abs(g.translation.width) > 48 else { return }
                    stepSplit(g.translation.width < 0 ? 1 : -1)
                })
            }
        }
        .padding(.bottom, 6)
    }

    private func splitButton(_ tab: InboxTab) -> some View {
        let active = selected(tab)
        let unread = tab.unread > 0
        let weight: Font.Weight = unread ? .bold : (active ? .semibold : .medium)
        let vellum = Theme.current == .vellum
        let edge = vellum && contrast != .increased ? Theme.emphasis.opacity(0.20) : Theme.edge
        return Button { openSplit(tab) } label: {
            // Reserve the bold width so changes in unread state don't move the pills.
            ZStack {
                Text(tab.name).scaledFont(14, weight: .bold).hidden()
                Text(tab.name).scaledFont(14, weight: weight)
            }
                .lineLimit(1).fixedSize()
                .foregroundStyle(active ? Theme.emphasis : unread ? Theme.ink : Theme.secondary)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(minHeight: 34)
                .background(active ? (vellum ? Theme.tabOn : Theme.fill) : .clear, in: Capsule())
                .overlay(Capsule().strokeBorder(active ? edge : .clear, lineWidth: 0.75))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    /// Scrollable row of split names along the bottom (Superhuman-style). Active split auto-centers when changed.
    private var splitsStrip: some View {
        let tabs = mobileSplits
        let activeId = tabs.first(where: { selected($0) })?.id
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(tabs) { tab in splitButton(tab).id(tab.id) }
                }
                .padding(.horizontal, 14)
            }
            // A fade at the trailing edge says more splits scroll in.
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.88),
                                         .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing))
            .onChange(of: activeId) { _, id in
                guard let id else { return }
                withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
            }
            .onAppear {
                if let activeId { proxy.scrollTo(activeId, anchor: .center) }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// What scrolls above the inbox's rows: a first sync's progress, sign-in code, marketing recap, and any
/// configured split rollups. Hosted in the list, it updates itself from the model.
struct InboxListHeader: View {
    let model: AccountModel
    let root: MailboxSelector
    let beacon: Bool
    let copy: () -> Void
    let open: (String) -> Void
    let edit: (Draft) -> Void

    enum Placement { case hidden, scrolls, pinned }

    /// Where the status line goes: above the list when it needs the user (signed out, a failure, an error, held
    /// sends), with the rows while a first sync has nothing to list yet, and otherwise nowhere. Routine syncs show
    /// nothing (pull to refresh shows its own), being offline shows as `OfflineMarker`, and a notice as a toast, so
    /// none of them moves the rows.
    static func status(_ model: AccountModel) -> Placement {
        switch model.status {
        case .signedOut, .failed: return .pinned
        default: break
        }
        if model.lastError != nil || model.heldAfterRestore > 0 { return .pinned }
        if case .syncing = model.status, model.lastUpdated == nil, model.unreachableSince == nil { return .scrolls }
        return .hidden
    }

    /// Changes whenever what the header shows does, so the list hosts it again at its new height.
    static func key(_ model: AccountModel, root: MailboxSelector, beacon: Bool) -> Int {
        var h = Hasher()
        let placement = status(model)
        h.combine(placement == .scrolls)
        if placement == .scrolls { h.combine(String(describing: model.status)) }
        h.combine(root)
        h.combine(beacon ? model.beacon : nil)
        h.combine(model.learnsTriage)
        h.combine(model.marketingDigest?.id)
        h.combine(model.marketingDigest?.dismissed)
        h.combine(model.marketingDigest?.totalCount)
        h.combine(model.loadingDigest)
        h.combine(model.rollups.map(\.id))
        h.combine(model.rollups.map(\.count))
        h.combine(model.showRolledUpInCurrentLane)
        if root == .role("drafts") { h.combine(model.localDrafts.map(\.id)); h.combine(model.localDrafts.map(\.updatedAt)) }
        return h.finalize()
    }

    var body: some View {
        VStack(spacing: 0) {
            if Self.status(model) == .scrolls { StatusLine(model: model).padding(.horizontal, 14) }
            if beacon, let b = model.beacon {
                BeaconView(beacon: b, copy: copy, dismiss: model.dismissBeacon)
                    .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 8)
            }
            if root == .lane("marketing"), model.learnsTriage {
                MarketingRecapCard(model: model, open: open)
                    .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 8)
            }
            if root.isLane, !model.rollups.isEmpty {
                RollupCard(model: model, open: open)
                    .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 8)
            }
            if root == .role("drafts") { LocalDraftsList(model: model, open: edit).padding(.leading, 24).padding(.trailing, 8) }
        }
        .frame(maxWidth: .infinity)
    }
}

/// The one sign of being offline (design.md "iPhone"): a quiet mark in the top bar while the device has no network
/// or the account's server is out of reach, steady while the app retries. It takes no room from the rows. A tap says
/// why, when mail last came in, and that what is done here goes out once back online.
struct OfflineMarker: View {
    @Environment(AppState.self) private var app
    let model: AccountModel
    @State private var explaining = false

    /// Never for the sample account, which has no server to reach.
    static func shows(_ app: AppState, _ model: AccountModel) -> Bool {
        !AppState.isSample(model.id) && (app.networkDown || model.unreachableSince != nil)
    }

    var body: some View {
        Button { explaining = true } label: {
            // The word when there is room for it, the mark alone beside a long title or several accounts.
            ViewThatFits(in: .horizontal) {
                mark(words: true)
                mark(words: false)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Offline")
        .accessibilityHint("Says why, and what waits to go out")
        .popover(isPresented: $explaining) {
            // On solid ground: over glass, the list's dark code card behind it would show through the small text.
            details.presentationCompactAdaptation(.popover).presentationBackground(Theme.raised)
        }
    }

    private func mark(words: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "wifi.slash").scaledFont(12, weight: .semibold)
            if words { Text("Offline").scaledFont(13, weight: .medium) }
        }
        .foregroundStyle(Theme.secondary)
        .padding(.horizontal, words ? 10 : 8)
        .frame(minHeight: 28)
        .background(Theme.fill, in: Capsule())
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .fixedSize()
    }

    private var details: some View {
        let waiting = model.waiting.count
        let sample = AppState.isSample(model.id)
        return VStack(alignment: .leading, spacing: 8) {
            Text(reason).scaledFont(15, weight: .semibold).foregroundStyle(Theme.ink)
            if !sample {
                if let t = model.lastUpdated { Text("Updated \(RowDate.when(t))") }
                if waiting > 0 { Text("\(waiting) waiting to send") }
            }
        }
        .scaledFont(14)
        .foregroundStyle(Theme.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 280, alignment: .leading)
        .padding(18)
    }

    private var reason: String {
        if AppState.isSample(model.id) { return "Sample mail never reaches a server." }
        if app.networkDown { return "This \(Device.name) has no internet connection." }
        return "\(model.record.sessionURL.host() ?? "The server") can't be reached."
    }
}

extension View {
    /// Nothing on the list or thread screens takes typing: a keyboard belongs to a sheet over them (the composer, ⌘K).
    /// Beside an open Duo's sheet they stay as they were, rather than moving their floating bars up and showing the
    /// window's black below them.
    func stillUnderKeyboard() -> some View { ignoresSafeArea(.keyboard) }
}

/// Apply the texture behind the scrolling content. The list and thread keep their identity on a theme switch.
private struct MailGround: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background { VellumPaper().ignoresSafeArea(edges: .vertical) }
            .background(Theme.ground)
    }
}

private struct MailHeading: ViewModifier {
    let size: CGFloat

    func body(content: Content) -> some View {
        let vellum = Theme.current == .vellum
        content.scaledFont(size, weight: vellum ? .semibold : .bold, design: Theme.titleDesign)
            .tracking(vellum ? -0.7 : -0.6)
    }
}

private struct MailIconDisc: View {
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let vellum = Theme.current == .vellum && contrast != .increased
        Circle().fill(Theme.fill)
            .overlay { if vellum { Circle().fill(Theme.raised.opacity(0.66)) } }
            .overlay(Circle().strokeBorder(vellum ? Theme.ink.opacity(0.1) : Theme.edge, lineWidth: 0.75))
    }
}

/// The floating capsule of the mockups: a soft shadow and a hairline edge.
struct FloatingPill: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let vellum = Theme.current == .vellum
        let shade = scheme == .dark ? Theme.scrim.opacity(0.32) : Theme.ink.opacity(0.09)
        content
            .background(Theme.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.raisedEdge, lineWidth: vellum ? 1 : 0.5))
            .shadow(color: vellum ? shade : .black.opacity(0.12), radius: 12, y: 6)
            .shadow(color: vellum ? Theme.scrim.opacity(0.06) : .clear, radius: 2, y: 1)
    }
}

/// Solid ground behind the floating controls at the bottom of the list and the thread, fading in above them, so no
/// row or message shows through the gaps between the controls.
struct BarGround: ViewModifier {
    /// An iPhone turned sideways: little height, so the fade stays short.
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.hasRail) private var hasRail
    var landscape = true

    func body(content: Content) -> some View {
        content.background {
            let fade: CGFloat = heightClass == .compact ? 24 : 48
            VStack(spacing: 0) {
                LinearGradient(colors: [Theme.ground.opacity(0), Theme.ground], startPoint: .top, endPoint: .bottom)
                    .frame(height: fade)
                Theme.ground
            }
            .padding(.top, -fade)
            .overlay(alignment: .bottom) {
                if landscape {
                    let compactFooter = hasRail || widthClass == .regular
                    VellumLandscape(showsSun: false)
                        .frame(height: compactFooter ? 90 : 110)
                        .opacity(compactFooter ? 0.78 : 1)
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }
}

/// The open thread (PhoneThread): the shared conversation view, `2 of 6` with up and down in the bar, and Done,
/// Star, Remind Me, Delete and More floating at the bottom with Reply beside them. Swiping left and right moves to the next and
/// previous thread. Beside the list, a swipe left instead slides the thread over the list to fill the screen; there,
/// swipes move between threads again, and a swipe right from the leading edge or Show List brings the list back.
struct ThreadScreen: View {
    @Environment(AppState.self) private var app
    @Bindable var model: AccountModel
    /// Beside the list (wide): whether this thread fills the screen. Nil when it is pushed over the list.
    var full: Binding<Bool>? = nil
    let back: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.hasRail) private var hasRail
    private var filling: Bool { full?.wrappedValue == true }

    private var position: Int? { model.selection.flatMap { id in model.rows.firstIndex { $0.id == id } } }
    // The open thread as it is, in the list or opened outside it by an alert, as Star and Mark Unread act on it.
    private var starred: Bool { model.selectedRow?.flagged == true }
    private var unread: Bool { (model.selectedRow?.unreadCount ?? 0) > 0 }
    private var replyStarted: Bool { model.hasThreadDraft }

    /// Quick add for Add event under a time found in the thread.
    @State private var eventCal: PhoneCalendar?

    var body: some View {
        ThreadDetailView(model: model, footer: model.hasCalendar && model.shownInvitation == nil
                         ? AnyView(FoundTimeStrip(model: model) { source, title in
                             let c = PhoneCalendar(model: model)
                             c.openQuickAdd(from: source, title: title)
                             eventCal = c
                         }) : nil)
            .sheet(isPresented: Binding(get: { eventCal?.quickAdd != nil }, set: {
                if !$0 {
                    eventCal?.quickAdd = nil
                    if eventCal?.editor == nil { eventCal = nil }
                }
            })) {
                if let eventCal { PhoneQuickAdd(cal: eventCal).presentationDetents([.large]).presentationDragIndicator(.visible) }
            }
            .sheet(isPresented: Binding(get: { eventCal?.editor != nil }, set: {
                if !$0 {
                    eventCal?.editor = nil
                    if eventCal?.quickAdd == nil { eventCal = nil }
                }
            }), onDismiss: {
                eventCal?.editorClosed()
                if eventCal?.quickAdd == nil && eventCal?.editor == nil { eventCal = nil }
            }) {
                if let eventCal { PhoneEventEditor(cal: eventCal).toggleStyle(ThemedSwitch()).presentationDragIndicator(.visible) }
            }
            .modifier(MailGround())
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 40).onEnded { g in
                let dx = g.translation.width
                guard abs(dx) > 2 * abs(g.translation.height), abs(dx) > 80 else { return }
                // A drag from the leading edge goes back to the list: the system's back swipe when the thread is
                // pushed over it, the list sliding back when the thread fills the screen beside it.
                let edge = g.startLocation.x <= 24
                if let full, !full.wrappedValue {
                    // Beside the list the list is the way between threads, so a swipe left is for room to read.
                    if dx < 0 { setFull(true) }
                    return
                }
                if edge {
                    if full != nil, dx > 0 { setFull(false) }
                    return
                }
                // A thread outside the list has no neighbors in it.
                if position != nil { model.moveSelection(dx < 0 ? 1 : -1) }
            })
            .accessibilityActions {
                if full != nil { Button(filling ? "Show List" : "Fill Screen") { setFull(!filling) } }
            }
            .overlay(alignment: .bottom) {
                VStack(spacing: 0) {
                    UndoToast(model: model)
                    bar
                }
                // One skyline on a two-column screen. The list already shows it beside an open thread.
                .modifier(BarGround(landscape: full == nil || filling))
            }
            .stillUnderKeyboard()
            .navigationBarTitleDisplayMode(.inline)
            .toolbarRole(.editor)
            .onChange(of: model.selection) { _, id in if id == nil { back() } }
            .toolbar {
                // Filling the screen hides the list, so the way back is shown.
                if filling {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { setFull(false) } label: { Image(systemName: "sidebar.left") }.accessibilityLabel("Show List")
                    }
                }
                // The position is a label, not a control: no glass behind it. Beside the list the highlighted row
                // already says where this is, and on the Duo unfolded upright the status bar leaves so little of
                // the bar that "3 of 123" would push up and down into an overflow menu.
                if let i = position, sizeClass != .regular || filling {
                    ToolbarItem(placement: .topBarTrailing) {
                        Text("\(i + 1) of \(model.rows.count)").scaledFont(14).foregroundStyle(Theme.secondary).fixedSize()
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                // On the rail when one runs beside a pushed thread.
                if !(hasRail && full == nil) {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { model.moveSelection(-1) } label: { Image(systemName: "chevron.up") }
                        .disabled(position.map { $0 == 0 } ?? true).accessibilityLabel("Previous Conversation")
                    Button { model.moveSelection(1) } label: { Image(systemName: "chevron.down") }
                        .disabled(position.map { $0 + 1 >= model.rows.count } ?? true).accessibilityLabel("Next Conversation")
                }
                }
            }
    }

    private func setFull(_ on: Bool) {
        guard let full, full.wrappedValue != on else { return }
        // A keyboard up for the list (its search field) would stay over the thread with nothing to type into.
        if on { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
        withAnimation(.snappy) { full.wrappedValue = on }
    }

    /// Reply keeps its word at every width: an arrow alone in a black circle reads as Compose, which sits beside it
    /// in the list. Beside the list on the open Duo held upright the column is about 334 points, so the buttons
    /// tighten there before the word goes; the arrow alone is only a last resort.
    private var bar: some View {
        let reminder = model.offersOpen(.remind) ? model.selection : nil
        return ViewThatFits(in: .horizontal) {
            barRow(slot: 50, replyPadding: 24, reminder: reminder)
            barRow(slot: 44, replyPadding: 16, reminder: reminder)
            barRow(slot: 44, replyPadding: 12, reminder: reminder, compact: true)
            barRow(slot: 44, replyPadding: 0, reminder: reminder, compact: true)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func barRow(slot: CGFloat, replyPadding: CGFloat, reminder: String?, compact: Bool = false) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                if model.offersOpen(.done) {
                    Button { model.archiveSelection() } label: { icon("checkmark", slot) }.accessibilityLabel(model.doneLabel)
                }
                Button { model.toggleStar() } label: { icon(starred ? "star.fill" : "star", slot) }.accessibilityLabel(starred ? "Unstar" : "Star")
                if let reminder {
                    Button { model.run(.remind, on: [reminder]) } label: { icon(RowAction.remind.icon(), slot) }
                        .accessibilityLabel(RowAction.remind.title())
                }
                if model.offersOpen(.trash), !compact {
                    Button { model.trashSelection() } label: { icon("trash", slot) }.accessibilityLabel("Delete")
                }
                Menu {
                    let quick = model.quickActions.filter(\.isRunnable)
                    if let id = model.selection, !quick.isEmpty {
                        // As the menu opens: the message the thread shows, which the action is checked against.
                        let expected = model.shownSourceIds([id], reading: true)
                        Section {
                            ForEach(quick) { q in
                                Button { app.run(q, on: [id], in: model, expected: expected) } label: {
                                    Label(q.name, systemImage: q.icon)
                                }
                            }
                        }
                    }
                    Button { if app.current === model { app.forward() } } label: { Label("Forward", systemImage: "arrowshape.turn.up.right") }
                        .disabled(!model.canReply)
                    if model.offersOpen(.inbox) {
                        Button { model.notDoneSelection() } label: { Label("Move to Inbox", systemImage: RowAction.inbox.icon()) }
                    }
                    Button { model.toggleUnread() } label: {
                        unread ? Label("Mark as Read", systemImage: "envelope.open") : Label("Mark as Unread", systemImage: "envelope.badge")
                    }
                    if let reminder {
                        Button(RowAction.remind.title(), systemImage: RowAction.remind.icon()) { model.run(.remind, on: [reminder]) }
                    }
                    if model.canLoadImages {
                        // The messages blocked as the menu was drawn: one arriving since isn't authorized unseen.
                        Button { [ids = model.imageBlockedIds] in model.loadImages(ids) } label: { Label("Load Images", systemImage: "photo") }
                    }
                    if let id = model.selection, let teach = model.laneMoves(for: id) {
                        LaneMoveMenu(model: model, target: teach.target, sender: teach.sender, moves: teach.moves)
                    }
                    FollowUpItems(model: model)
                    if full != nil {
                        Button { setFull(!filling) } label: {
                            Label(filling ? "Show List" : "Fill Screen", systemImage: filling ? "sidebar.left" : "arrow.up.left.and.arrow.down.right")
                        }
                    }
                    if model.offersOpen(.notSpam) {
                        Button { model.notSpamSelection() } label: { Label("Not Spam", systemImage: RowAction.notSpam.icon()) }
                    }
                    if compact, model.offersOpen(.trash) {
                        Button(role: .destructive) { model.trashSelection() } label: { Label("Delete", systemImage: "trash") }
                    }
                    // Last and apart: a drag through a long menu at large text mustn't end on it.
                    if model.offersOpen(.spam) {
                        Section {
                            Button(role: .destructive) { model.spamSelection() } label: { Label("Mark as Spam", systemImage: "xmark.bin") }
                        }
                    }
                } label: { icon("ellipsis", slot) }
                .accessibilityLabel("More")
            }
            .padding(.horizontal, slot >= 50 ? 8 : 4)
            .fixedSize()
            .modifier(FloatingPill())
            Spacer(minLength: 10)
            Button { if app.current === model { app.compose(reply: true, resume: replyStarted) } } label: {
                // A reply already started here is named, since the button opens it again.
                let icon = replyStarted ? "pencil.line" : "arrowshape.turn.up.left"
                Group {
                    if compact && replyPadding > 0 {
                        Text(replyStarted ? "Draft" : "Reply").padding(.horizontal, replyPadding)
                    } else if replyPadding > 0 {
                        Label(replyStarted ? "Draft" : "Reply", systemImage: icon).padding(.horizontal, replyPadding)
                    } else {
                        Image(systemName: icon).frame(width: 52)
                    }
                }
                .scaledFont(16, weight: .semibold)
                .foregroundStyle(Theme.current == .vellum ? Theme.onPrimary : Theme.ground)
                .lineLimit(1)
                .fixedSize()
                .frame(height: 52)
                .background(Theme.current == .vellum ? Theme.primary : Theme.ink, in: Capsule())
                .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
            }
            .buttonStyle(.plain)
            .disabled(!model.canReply)
            .accessibilityLabel(replyStarted ? "Continue Reply" : "Reply")
        }
    }

    private func icon(_ name: String, _ slot: CGFloat) -> some View {
        Image(systemName: name).scaledFont(18, weight: .medium).foregroundStyle(Theme.ink)
            .frame(width: slot, height: 52)
    }
}

/// An open stack (PhoneStack): its name and counts, its threads, and Delete. Swipes, held rows and selection
/// mode work as in the inbox.
struct StackScreen: View {
    @Environment(AppState.self) private var app
    @Bindable var model: AccountModel
    @State private var selecting = false
    @State private var picked: Set<String> = []
    @AppStorage(SwipeSettings.leadingKey) private var leading = SwipeSettings.defaultLeading
    @AppStorage(SwipeSettings.trailingKey) private var trailing = SwipeSettings.defaultTrailing
    @AppStorage(SwipeSettings.leading2Key) private var leading2 = SwipeSettings.defaultLeading2
    @AppStorage(SwipeSettings.trailing2Key) private var trailing2 = SwipeSettings.defaultTrailing2
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var wide: Bool { sizeClass == .regular }
    let laneId: String
    let open: (String) -> Void
    var reveal: String? = nil
    var revealToken = 0

    private var summary: LaneSummary? { model.lanes.first { $0.id == laneId } }

    private var laneHeader: AnyView? {
        if laneId == "marketing", model.learnsTriage {
            return AnyView(
                VStack(spacing: 8) {
                    MarketingRecapCard(model: model, open: open)
                    if !model.rollups.isEmpty { RollupCard(model: model, open: open) }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            )
        }
        if !model.rollups.isEmpty {
            return AnyView(
                RollupCard(model: model, open: open)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            )
        }
        return nil
    }

    private var laneHeaderKey: Int {
        var h = Hasher()
        h.combine(laneId)
        h.combine(model.learnsTriage)
        h.combine(model.marketingDigest?.id)
        h.combine(model.marketingDigest?.dismissed)
        h.combine(model.marketingDigest?.totalCount)
        h.combine(model.loadingDigest)
        h.combine(model.rollups.map(\.id))
        h.combine(model.rollups.map(\.count))
        h.combine(model.showRolledUpInCurrentLane)
        return h.finalize()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(summary?.lane.name ?? "").modifier(MailHeading(size: 30))
                    .lineLimit(1).minimumScaleFactor(0.65).allowsTightening(true)
                if let s = summary {
                    Text("\(s.count) conversation\(s.count == 1 ? "" : "s")" + (s.unread > 0 ? " · \(s.unread) new" : ""))
                        .scaledFont(13).foregroundStyle(Theme.secondary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            .padding(.leading, 24).padding(.bottom, 8)
            ThreadCollection(model: model, app: app, theme: Theme.current, selecting: selecting, picked: $picked,
                             startSelecting: { id in selecting = true; if let id { picked = [id] } },
                             leading: SwipeSettings.actions(leading, leading2), trailing: SwipeSettings.actions(trailing, trailing2),
                             header: laneHeader, headerKey: laneHeaderKey,
                             open: open, bottomInset: 80, showsSelection: wide, list: .lane(laneId),
                             reveal: reveal, revealToken: revealToken)
                .ignoresSafeArea(edges: .bottom)
        }
        .modifier(MailGround())
        .overlay(alignment: .bottom) {
            VStack(spacing: 0) {
                if !(wide && model.selection != nil) {
                    UndoToast(model: model)
                        .animation(.snappy, value: model.toast?.threadIds)
                        .animation(.snappy, value: model.undoSend?.id)
                        .animation(.snappy, value: model.notice)
                }
                if selecting { SelectionBar(model: model, picked: $picked) { selecting = false; picked = [] } }
            }
        }
        .stillUnderKeyboard()
        .navigationBarTitleDisplayMode(.inline)
        .toolbarRole(.editor)
        .navigationBarBackButtonHidden(selecting)
        .onAppear { if model.selectedMailbox != .lane(laneId) { model.selectedMailbox = .lane(laneId) } }
        .selectionFollows(model, selecting: $selecting, picked: $picked)
        .toolbar {
            if selecting {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { selecting = false; picked = [] } }
                ToolbarItem(placement: .principal) {
                    Text(picked.isEmpty ? "Select Messages" : "\(picked.count) Selected").scaledFont(17, weight: .semibold)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    let all = !model.rows.isEmpty && model.rows.allSatisfy { picked.contains($0.id) }
                    Button(all ? "Deselect All" : "Select All") { picked = all ? [] : Set(model.rows.map(\.id)) }
                }
            } else if model.clears(.lane(laneId)) {
                ToolbarItem(placement: .topBarTrailing) {
                // Bound to this stack's lane, whatever ⌘K selected meanwhile.
                Button { model.clearList(.lane(laneId)) } label: {
                    Text(model.rows.isEmpty ? "Delete" : "Delete \(model.clearCount(.lane(laneId)))").scaledFont(15, weight: .semibold).foregroundStyle(Theme.ink)
                        .padding(.horizontal, 16).padding(.vertical, 6).frame(minHeight: 36)
                        .background(Theme.fill, in: Capsule())
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.rows.isEmpty)
                }
            }
        }
    }
}

private struct RailKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// The inbox screen runs its rail down the trailing edge (Duo closed, any screen sideways).
    var hasRail: Bool {
        get { self[RailKey.self] }
        set { self[RailKey.self] = newValue }
    }
}
#endif
