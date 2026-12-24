#if os(iOS)
import MailCore
import MailUI
import SwiftUI
import UIKit

enum Route: Hashable {
    case thread(String)
    case agenda
    case search

    /// A route with its own list, which replaces the root list's rows while it is open.
    var hasList: Bool {
        switch self {
        case .search: true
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
/// The top bar holds the title and account switcher. Compose floats at the bottom or on the Duo rail.
struct InboxScreen: View {
    @ScaledMetric(relativeTo: .body) private var iconSide: CGFloat = 36
    @ScaledMetric(relativeTo: .body) private var barHeight: CGFloat = 50
    @Environment(AppState.self) private var app
    @Bindable var model: AccountModel
    @State private var path: [Route] = []
    @State private var managing = false
    @State private var showingScheduled = false
    @State private var orderDestination: OrderDestination?
    /// What the root list shows.
    @State private var root: MailboxSelector = .lane("important")
    @State private var lastSharedSplit: MailboxSelector?
    @State private var started = false
    /// Direction of the most recent split change (+1 next, -1 previous) for slide animation.
    @State private var splitDirection = 0
    /// The thread read last, shown again on the way back to the list.
    @State private var lastRead: String?
    @State private var revealToken = 0
    /// Selection mode, and the rows picked in it.
    @State private var selecting = false
    @State private var picked: Set<String> = []
    /// In 2-pane Duo layout, tracks whether the latest toast-producing action happened in the reader pane.
    @State private var toastOnReader = false
    /// Search term handed off when opening a conversation from SearchScreen.
    @State private var handedOffSearchTerm: String?
    @AppStorage(SwipeSettings.leadingKey) private var leading = SwipeSettings.defaultLeading
    @AppStorage(SwipeSettings.trailingKey) private var trailing = SwipeSettings.defaultTrailing
    @AppStorage(SwipeSettings.leading2Key) private var leading2 = SwipeSettings.defaultLeading2
    @AppStorage(SwipeSettings.trailing2Key) private var trailing2 = SwipeSettings.defaultTrailing2
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var wide: Bool { sizeClass == .regular }
    @Environment(\.colorSchemeContrast) private var contrast
    /// Wide only: the open thread fills the screen, the list slid off to the left (`ThreadScreen.full`).
    @State private var full = false
    /// The rail runs down the trailing edge, taking the header's and the bottom bar's controls.
    @State private var railShown = false
    /// The screen's size without the keyboard, so opening it doesn't flip the Duo to its rail.
    @State private var screenSize = CGSize.zero
    /// Scroll edge state for the splits strip leading/trailing fade mask.
    @State private var splitsCanScrollLeading = false
    @State private var splitsCanScrollTrailing = false
    // Keep Quick Add above both thread layouts so folding the Duo preserves the draft.
    @State private var phoneCalendar: PhoneCalendar

    init(model: AccountModel) {
        self.model = model
        _phoneCalendar = State(initialValue: PhoneCalendar(model: model))
    }

    private var showingCalendar: Bool { path.last == .agenda }
    private var owner: AccountModel { app.inboxOwner(for: model) }
    private var hasSplitsStrip: Bool { showingInbox && !mobileSplits.isEmpty }
    private var hasExternalSheet: Bool {
        app.composer != nil || app.paletteOpen || managing || showingScheduled
            || model.sidePanel != nil || orderDestination != nil || model.pendingReminder != nil
            || phoneCalendar.quickAdd != nil || phoneCalendar.editor != nil
    }
    private var showToastOnListPane: Bool {
        if selecting { return true }
        if wide && full { return false }
        if wide && model.selection != nil { return !toastOnReader }
        return true
    }
    private var showToastOnReaderPane: Bool {
        if !wide { return true }
        if full { return true }
        return !selecting && toastOnReader
    }

    /// Calendar links can open mail, so open the calendar on its own login's navigation stack.
    private func openCalendar() {
        let login = owner
        guard app.current === model, login.hasCalendar, !showingCalendar else { return }
        if login === model { path.append(.agenda) }
        else if app.switchAccount(to: login.id) { login.dayPanel = true }
    }

    private func openCalendarItem(_ item: CalendarItem) {
        let login = owner
        guard app.current === model, login.hasCalendar else { return }
        if login === model {
            phoneCalendar.go(item.start)
            phoneCalendar.open = item
            if !showingCalendar { path.append(.agenda) }
        } else if app.switchAccount(to: login.id) {
            login.agendaFocus = item.start
            login.dayPanel = true
        }
    }

    private func showPendingCalendar() {
        guard model.dayPanel else { return }
        model.dayPanel = false
        if !model.record.isShared, !showingCalendar { path.append(.agenda) }
    }

    var body: some View {
        GeometryReader { geo in
            let g = PhoneRailGeometry(
                size: geo.size,
                safeLeading: geo.safeAreaInsets.leading,
                safeTrailing: geo.safeAreaInsets.trailing,
                wide: wide,
                screenSize: screenSize
            )
            let calendar = wide && showingCalendar
            let listWidth = calendar ? g.contentWidth : wide ? min(420, max(320, (g.contentWidth - 1) / 2)) : g.contentWidth
            let filling = wide && full && !calendar
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if wide, !g.showsRail {
                        wideTopBar(calendar: calendar)
                        Divider()
                    }
                    HStack(spacing: 0) {
                        list.frame(width: listWidth).accessibilityHidden(filling)
                        if wide && !calendar {
                            Divider().ignoresSafeArea()
                            reader.frame(width: filling ? g.contentWidth : max(0, g.contentWidth - listWidth - 1)).clipped()
                        }
                    }
                    .offset(x: filling ? -(listWidth + 1) : 0)
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: .bottom) {
                        // Continuous Vellum mountain skyline spanning both list and reader panes on open Duo.
                        if wide && !calendar {
                            VellumLandscape(showsSun: false)
                                .frame(height: 92)
                                .opacity(0.78)
                                .ignoresSafeArea(edges: .bottom)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    if showingCalendar && !g.showsRail {
                        primaryButton(calendar: true, side: PhoneRailLayout.primary)
                            .padding(.trailing, 16).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .padding(.top, g.marginTop)
                .padding(.bottom, g.marginBottom)
                .padding(.leading, g.leadingMargin)
                .padding(.trailing, g.trailingMargin)
                .frame(width: g.showsRail ? g.contentWidth + g.leadingMargin : nil)
                if g.showsRail {
                    let layout = PhoneRailLayout(statusColumn: g.inColumn, wide: wide, sideways: g.sideways,
                                                 safeTop: geo.safeAreaInsets.top, height: geo.size.height, searching: path.last == .search)
                    railView
                        .padding(.top, layout.top)
                        .padding(.bottom, layout.bottom)
                        .frame(width: g.railWidth)
                        .background {
                            if Theme.current == .vellum {
                                LinearGradient(colors: [Theme.panel, Theme.panel.opacity(0)], startPoint: .top, endPoint: .bottom)
                                    .overlay(alignment: .leading) { Theme.rowRule.frame(width: 0.5) }
                                    .ignoresSafeArea(edges: .vertical)
                            }
                        }
                        .padding(.trailing, -g.railTrailingOutset)
                }
            }
            .environment(\.hasRail, g.showsRail)
            .background {
                Color.clear
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { screenSize = $0 }
                    .ignoresSafeArea(.keyboard)
            }
            .onChange(of: g.showsRail, initial: true) { _, now in railShown = now }
            .background(Theme.ground.ignoresSafeArea())
        }
        .onChange(of: wide) { _, now in
            full = false
            if now {
                path.removeAll { if case .thread = $0 { true } else { false } }
            } else if let id = model.selection, !path.contains(where: \.isThread) {
                path.insert(.thread(id), at: path.firstIndex(of: .agenda) ?? path.endIndex)
            }
        }
        .onChange(of: model.selection == nil) { _, none in
            if none, full { withAnimation(.snappy) { full = false } }
        }
    }

    private func openAppointment(_ source: EmailSource, _ title: String, _ pickedIndex: Int = 0) {
        guard app.current === model, owner === model, model.canLinkAppointments else { return }
        phoneCalendar.openQuickAdd(from: source, title: title, picked: pickedIndex)
    }

    private func addEventAndReplyFromQuickAdd() {
        let target = phoneCalendar.quickAdd?.source?.replyEmailId
        guard phoneCalendar.addQuickAdd(), var draft = model.replyDraft(messageId: target) else { return }
        draft.body = "See you then.\n" + draft.body
        model.save(draft)
        app.edit(draft, in: model)
    }

    private func addEventAndReplyFromStrip(_ source: EmailSource, _ title: String, _ pickedIndex: Int) {
        guard app.current === model, owner === model, model.canLinkAppointments else { return }
        phoneCalendar.openQuickAdd(from: source, title: title, picked: pickedIndex)
        addEventAndReplyFromQuickAdd()
    }

    /// The open thread beside the list, or a placeholder.
    @ViewBuilder private var reader: some View {
        if model.selection != nil {
            NavigationStack {
                ThreadScreen(
                    model: model,
                    openAppointment: openAppointment,
                    addAndReply: addEventAndReplyFromStrip,
                    openCalendar: openCalendarItem,
                    initialFind: handedOffSearchTerm,
                    full: $full,
                    showToast: showToastOnReaderPane,
                    suppressKeyboard: hasExternalSheet || path.contains(.search),
                    onAction: { toastOnReader = true }
                ) {}
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "envelope.open").scaledFont(30, weight: .light).accessibilityHidden(true)
                Text("No conversation open").scaledFont(15)
            }
            .foregroundStyle(Theme.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(MailGround())
        }
    }

    private var splitIsEmpty: Bool {
        showingInbox && !selecting && model.rows.isEmpty && model.rollups.isEmpty && model.orders.isEmpty && model.marketingDigest == nil
    }

    private var emptySplit: some View {
        Text("All done").scaledFont(15, weight: .medium).foregroundStyle(Theme.secondary)
            .allowsHitTesting(false)
            .accessibilityAddTraits(.isStaticText)
    }

    private var headerTopPadding: CGFloat { wide && !railShown ? 10 : 16 }
    private var headerBottomPadding: CGFloat { wide && !railShown ? 6 : 10 }

    private var rowMetaKey: Int {
        var h = Hasher()
        h.combine(model.snoozeCount)
        h.combine(model.openedThreadIds.count)
        return h.finalize()
    }

    private var list: some View {
        let showsChrome = PhoneTimelineLayout.showsBarGround(selecting: selecting, wide: wide, railShown: railShown, hasSplits: hasSplitsStrip)
        let inset = PhoneTimelineLayout.listBottomInset(selecting: selecting, wide: wide, railShown: railShown, hasSplits: hasSplitsStrip)
        return NavigationStack(path: $path) {
            VStack(spacing: 0) {
                if selecting {
                    SelectionHeader(model: model, picked: $picked, finish: endSelecting)
                        .padding(.top, headerTopPadding)
                        .padding(.bottom, headerBottomPadding)
                } else {
                    header
                }
                if owner.hasCalendar {
                    InboxMeetingPill(owner: owner, openEvent: openCalendarItem)
                }
                SendIssuesView(model: model)
                if InboxListHeader.status(model) == .pinned { StatusLine(model: model).padding(.horizontal, 14) }
                ThreadCollection(
                    model: model, app: app, theme: Theme.current,
                    selecting: selecting, picked: $picked, startSelecting: startSelecting,
                    leading: SwipeSettings.actions(leading, leading2),
                    trailing: SwipeSettings.actions(trailing, trailing2),
                    header: AnyView(InboxListHeader(
                        model: model, root: root, beacon: root == Self.inbox(model),
                        copy: copyBeacon, open: openThread,
                        edit: { app.edit($0, in: model) },
                        openScheduled: { showingScheduled = true },
                        openOrders: { orderDestination = $0 }
                    )),
                    headerKey: InboxListHeader.key(model, root: root, beacon: root == Self.inbox(model)),
                    rowMetaKey: rowMetaKey,
                    open: { id in
                        handedOffSearchTerm = nil
                        openThread(id)
                    },
                    bottomInset: inset, showsSelection: wide, list: root,
                    splitDirection: splitDirection,
                    reveal: lastRead, revealToken: revealToken,
                    pull: PullActions(search: { model.selectedMailbox = .search("") }, commands: { app.paletteOpen = true }),
                    onSplitSwipe: { stepSplit($0) },
                    onAction: { toastOnReader = false }
                )
                .ignoresSafeArea(edges: .bottom)
                .overlay { if splitIsEmpty { emptySplit } }
            }
            .modifier(MailGround())
            .overlay(alignment: .bottom) {
                VStack(spacing: 0) {
                    if showToastOnListPane {
                        UndoToast(model: model)
                    }
                    if selecting {
                        SelectionBar(model: model, picked: $picked, onAction: { toastOnReader = false }, finish: endSelecting)
                    } else if showsChrome {
                        bottomBar
                    }
                }
                .modifier(OptionalBarGround(enabled: showsChrome, landscape: !wide))
            }
            .stillUnderKeyboard()
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .thread:
                    ThreadScreen(
                        model: model,
                        openAppointment: openAppointment,
                        addAndReply: addEventAndReplyFromStrip,
                        openCalendar: openCalendarItem,
                        initialFind: handedOffSearchTerm,
                        showToast: true,
                        suppressKeyboard: hasExternalSheet,
                        onAction: { toastOnReader = true }
                    ) {
                        path.removeLast(path.count - (path.firstIndex { if case .thread = $0 { true } else { false } } ?? path.count))
                    }
                case .agenda:
                    PhoneCalendarScreen(cal: phoneCalendar, embeddedWide: wide, close: { path.removeAll { $0 == .agenda } }) { id in
                        path.removeAll { $0 == .agenda }
                        if !wide, path.last?.isThread == true { path.removeLast() }
                        handedOffSearchTerm = nil
                        openThread(id)
                    }
                case .search:
                    SearchScreen(
                        model: model,
                        open: { id in
                            handedOffSearchTerm = model.searchTerms.first
                            openThread(id)
                        },
                        openEvent: openCalendarItem,
                        close: closeSearch,
                        reveal: lastRead,
                        revealToken: revealToken
                    )
                }
            }
            .sheet(isPresented: $managing) { SettingsSheet().toggleStyle(ThemedSwitch()) }
            .sheet(isPresented: $showingScheduled) {
                PhoneScheduledSendsSheet(model: model)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
        .tint(Theme.ink)
        .sheet(isPresented: Binding(get: { phoneCalendar.quickAdd != nil }, set: { if !$0 { phoneCalendar.quickAdd = nil } })) {
            PhoneQuickAdd(cal: phoneCalendar, addAndReply: addEventAndReplyFromQuickAdd)
                .presentationDetents([.large]).presentationDragIndicator(.visible)
        }
        .sheet(isPresented: Binding(get: { phoneCalendar.editor != nil }, set: { if !$0 { phoneCalendar.editor = nil } }),
               onDismiss: { phoneCalendar.editorClosed() }) {
            PhoneEventEditor(cal: phoneCalendar).toggleStyle(ThemedSwitch()).presentationDragIndicator(.visible)
        }
        .selectionFollows(model, selecting: $selecting, picked: $picked)
        .onAppear {
            model.reloadSnoozed()
            model.reloadScheduledSends()
            if owner.hasCalendar { owner.reloadAgenda() }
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
        .onChange(of: model.rowsVersion) {
            if !AppState.isSample(model.id), !model.rows.isEmpty {
                SpotlightIndexer.indexThreads(model.rows, accountId: model.id)
            }
        }
        .onChange(of: model.lanes.map(\.id), initial: true) { _, ids in
            if case .lane(let id) = root, !ids.isEmpty, !ids.contains(id) { root = Self.inbox(model) }
        }
        .onChange(of: root) {
            if model.record.isShared, showingInbox { lastSharedSplit = root }
            if root == .role("snoozed") { model.reloadSnoozed() }
            if root == .role("sent") || root == .role("drafts") { model.reloadScheduledSends() }
        }
        .onChange(of: needsVisibleSplit, initial: true) { _, needed in
            if needed { openInbox() }
        }
        .onDisappear { LeftAt.places[model.id] = (path, root, lastSharedSplit) }
        .onChange(of: model.dayPanel) { showPendingCalendar() }
        .onChange(of: model.importedEventDay, initial: true) { _, day in
            guard let day else { return }
            model.importedEventDay = nil
            phoneCalendar.open = nil
            phoneCalendar.go(day)
            openCalendar()
        }
        .onChange(of: model.selectedMailbox) { _, now in
            if now.isSearch {
                if !path.contains(.search) { path = [.search] }
                return
            }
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
        .sheet(item: $orderDestination) { destination in
            OrdersView(model: model, destination: destination) { orderDestination = nil }
                .background(Theme.ground)
                .safeAreaInset(edge: .bottom) { UndoToast(model: model) }
                .presentationDetents(destination == .history ? [.large] : [.height(450), .large])
                .presentationDragIndicator(.visible)
        }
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
        .onChange(of: path) { old, now in
            if old.contains(.agenda), !now.contains(.agenda) { phoneCalendar.open = nil }
            if wide, full { withAnimation(.snappy) { full = false } }
            func threads(_ p: [Route]) -> Int { p.filter { if case .thread = $0 { true } else { false } }.count }
            if threads(now) < threads(old) { revealToken += 1 }
            if !wide, !now.contains(where: { if case .thread = $0 { true } else { false } }), model.selection != nil {
                model.selection = nil
            }
            if !now.contains(where: \.hasList), model.selectedMailbox != root {
                model.selectedMailbox = root
            }
        }
    }

    /// Upright at regular width, compact top bar holding the service switch, search, compose, and accounts.
    private func wideTopBar(calendar: Bool) -> some View {
        HStack(spacing: 8) {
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
                primaryButton(calendar: false, side: min(iconSide, 40) + 2)
            }
            if calendar { topIconButton("gearshape", label: "Settings") { managing = true } }
            accounts
        }
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .padding(.vertical, 4)
    }

    @ViewBuilder private func serviceSwitch(inRail: Bool) -> some View {
        if showingCalendar || owner.hasCalendar {
            let title = showingCalendar ? "Mail" : "Calendar"
            let icon = showingCalendar ? "envelope" : "calendar"
            let flip: () -> Void = {
                Haptics.light()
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
                .frame(width: min(iconSide, 40), height: min(iconSide, 40))
                .background { MailIconDisc() }
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var header: some View {
        HStack(spacing: 6) {
            mailboxMenu.layoutPriority(1)
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                if model.clears(root), !model.rows.isEmpty {
                    Button {
                        Haptics.rigid()
                        toastOnReader = false
                        model.clearList(root)
                    } label: {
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
        .frame(minHeight: 44)
        .animation(.easeOut(duration: 0.2), value: OfflineMarker.shows(app, model))
        .padding(.leading, 16).padding(.trailing, wide ? 14 : 10)
        .padding(.top, headerTopPadding).padding(.bottom, headerBottomPadding)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { g in
            guard showingInbox, abs(g.translation.width) > 2 * abs(g.translation.height), abs(g.translation.width) > 48 else { return }
            stepSplit(g.translation.width < 0 ? 1 : -1)
        })
    }

    private func copyBeacon() {
        guard let b = model.beacon, case .code(let code) = b.kind else { return }
        Pasteboard.copy(code)
        Haptics.success()
        model.markCodeUsed(b.emailId)
    }

    private func startSelecting(_ id: String?) {
        Haptics.selection()
        selecting = true
        if let id { picked = [id] }
    }

    private func endSelecting() {
        selecting = false
        picked = []
    }

    private func openThread(_ id: String) {
        guard wide || path.last?.isThread != true else { return }
        model.selection = id
        Frecency.shared.record(Frecency.thread(id, account: model.id))
        if !wide { path.append(.thread(id)) }
    }

    private func showSelection() {
        guard !wide, let id = model.selection, !path.contains(where: \.isThread) else { return }
        path.append(.thread(id))
    }

    private func closeSearch(_ command: Command?) {
        handedOffSearchTerm = nil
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

    private var needsVisibleSplit: Bool {
        guard started, app.current === model, showingInbox, path.isEmpty, !managing, !selecting,
              app.composer == nil, model.pinned == nil, model.record.isShared || !model.lanes.isEmpty else { return false }
        let tabs = mobileSplits
        return !tabs.isEmpty && !tabs.contains { selected($0) }
    }

    private func openInbox() {
        splitDirection = 0
        let tabs = mobileSplits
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
        let tabs = mobileSplits
        let oldIdx = tabs.firstIndex(where: { selected($0) })
        let newIdx = tabs.firstIndex(where: { $0.id == tab.id })
        if let oldIdx, let newIdx, oldIdx != newIdx {
            splitDirection = newIdx > oldIdx ? 1 : -1
        } else {
            splitDirection = 0
        }
        if let target = app.routeInboxTab(tab, from: model) { show(target) }
        else if app.current === model { return }
        Haptics.light()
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
        case .role("snoozed"): "Snoozed"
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
                    splitDirection = 0
                    if item.role == "inbox" { openInbox() }
                    else { show(.role(item.role)) }
                } label: { Label(item.title, systemImage: item.icon) }
                if item.role == "inbox" {
                    Button {
                        splitDirection = 0
                        show(.starred)
                    } label: { Label("Starred", systemImage: "star") }
                    if model.canSnooze {
                        Button {
                            splitDirection = 0
                            show(.role("snoozed"))
                        } label: {
                            Label(model.snoozeCount > 0 ? "Snoozed (\(model.snoozeCount))" : "Snoozed", systemImage: "clock")
                        }
                    }
                    if !model.scheduledSends.isEmpty {
                        Button {
                            showingScheduled = true
                        } label: {
                            Label("Scheduled (\(model.scheduledSends.count))", systemImage: "calendar.badge.clock")
                        }
                    }
                }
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
                    ForEach(others) { m in
                        Button {
                            splitDirection = 0
                            show(.id(m.id))
                        } label: { Label(m.name, systemImage: "folder") }
                    }
                }
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(mailboxTitle).modifier(MailHeading(size: wide && !railShown ? 22 : 26))
                    .foregroundStyle(Theme.ink).lineLimit(1).minimumScaleFactor(0.6).allowsTightening(true)
                    .layoutPriority(1)
                Image(systemName: "chevron.down").scaledFont(13, weight: .bold).foregroundStyle(Theme.secondary)
            }
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityHint("Shows the other places")
    }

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
        let logins = app.loginModels
        guard app.current === model else { return }
        guard logins.count > 1, let i = logins.firstIndex(where: { $0 === owner }) else {
            managing = true
            return
        }
        if app.switchAccount(to: logins[(i + 1) % logins.count].id) {
            Haptics.light()
        }
    }

    private func primaryButton(calendar: Bool, side: CGFloat) -> some View {
        let enabled = calendar || model.access.canDraft
        return Button {
            guard app.current === model else { return }
            Haptics.light()
            if calendar { phoneCalendar.openQuickAdd() }
            else { app.compose(reply: false) }
        } label: {
            Image(systemName: calendar ? "plus" : "pencil")
                .scaledFont(side > 48 ? 20 : 17, weight: .medium)
                .foregroundStyle(Theme.onPrimary)
                .frame(width: side, height: side)
                .background(Theme.primary, in: Circle())
                .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
                .frame(minWidth: 48, minHeight: 48).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(calendar ? "New event" : "New Message")
    }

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
            let disabled = position.map { !model.rows.indices.contains($0 + step) } ?? true
            Button {
                Haptics.selection()
                model.moveSelection(step)
            } label: {
                if inMenu { Label(step < 0 ? "Previous" : "Next", systemImage: icon) } else { railIcon(icon) }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .disabled(disabled)
            .opacity(disabled ? 0.35 : 1)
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

    private var bottomBar: some View {
        VStack(spacing: 8) {
            if hasSplitsStrip {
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

    /// Scrollable row of split names along the bottom with graceful leading AND trailing edge fades.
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
            .onScrollGeometryChange(for: [Bool].self) { geo in
                let lead = geo.contentOffset.x + geo.contentInsets.leading > 4
                let trail = geo.contentOffset.x + geo.containerSize.width < geo.contentSize.width - 4
                return [lead, trail]
            } action: { _, edges in
                splitsCanScrollLeading = edges[0]
                splitsCanScrollTrailing = edges[1]
            }
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: splitsCanScrollLeading ? .clear : Theme.ink, location: 0),
                        .init(color: Theme.ink, location: 0.08),
                        .init(color: Theme.ink, location: 0.90),
                        .init(color: splitsCanScrollTrailing ? .clear : Theme.ink, location: 1),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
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

/// Compact in-app Join pill in Mail Inbox appearing within 5 minutes of an upcoming meeting with a video link.
private struct InboxMeetingPill: View {
    let owner: AccountModel
    let openEvent: (CalendarItem) -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date
            let agenda = MeetingAgenda(owner.agenda, now: now, calendars: owner.calendars, hidden: owner.hiddenCalendars)
            let upcoming = agenda.soon(at: now) ?? agenda.upcomingStrip(at: now, lead: 5 * 60).flatMap { $0.joinURL != nil ? $0 : nil }
            if let meeting = upcoming, let url = meeting.joinURL {
                let countdown = CalendarText.countdown(meeting, now: now).map { $0 == "now" ? "Now" : "In " + $0.dropFirst(3) } ?? "Starting"
                HStack(spacing: 10) {
                    Image(systemName: "video.fill").scaledFont(13).foregroundStyle(Theme.stripAction)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(meeting.shownTitle).scaledFont(14, weight: .semibold).foregroundStyle(Theme.onStrip).lineLimit(1)
                        Text("\(countdown) · \(CalendarText.host(url))").scaledFont(12).foregroundStyle(Theme.stripSecondary).lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    Button("Join") {
                        Haptics.light()
                        MeetingLink.open(url)
                    }
                    .scaledFont(13.5, weight: .semibold).foregroundStyle(Theme.onStripButton)
                    .padding(.horizontal, 14).frame(minHeight: 34)
                    .background(Theme.onStrip, in: Capsule())
                    .buttonStyle(.plain)
                }
                .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
                .background(Theme.strip, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.stripEdge, lineWidth: 1))
                .padding(.horizontal, 16).padding(.bottom, 8)
                .contentShape(Rectangle())
                .onTapGesture { openEvent(meeting) }
            }
        }
    }
}

/// Lists pending scheduled sends (`HOLDUNTIL`) with 1-tap cancellation.
private struct PhoneScheduledSendsSheet: View {
    let model: AccountModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if model.scheduledSends.isEmpty {
                    Text("No scheduled sends")
                        .foregroundStyle(Theme.secondary)
                        .listRowBackground(Theme.card)
                } else {
                    ForEach(model.scheduledSends) { item in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.subject.isEmpty ? "(no subject)" : item.subject)
                                    .scaledFont(15.5, weight: .semibold).foregroundStyle(Theme.ink).lineLimit(1)
                                if !item.recipients.isEmpty {
                                    Text("To " + item.recipients.map(\.displayName).joined(separator: ", "))
                                        .scaledFont(13).foregroundStyle(Theme.secondary).lineLimit(1)
                                }
                                Label("Sends \(RowDate.when(item.sendAt))", systemImage: "clock")
                                    .scaledFont(12.5).foregroundStyle(Theme.accent)
                            }
                            Spacer(minLength: 8)
                            Button("Cancel") {
                                Haptics.rigid()
                                model.cancelScheduledSend(item.submissionId)
                            }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .tint(Theme.danger)
                            .frame(minHeight: 44)
                        }
                        .padding(.vertical, 4)
                        .listRowBackground(Theme.card)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.ground)
            .navigationTitle("Scheduled Sends")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear { model.reloadScheduledSends() }
        }
        .tint(Theme.accent)
    }
}

/// What scrolls above the inbox's rows: first sync progress, sign-in code, scheduled sends pill, marketing recap, and rollups.
struct InboxListHeader: View {
    let model: AccountModel
    let root: MailboxSelector
    let beacon: Bool
    let copy: () -> Void
    let open: (String) -> Void
    let edit: (Draft) -> Void
    var openScheduled: () -> Void = {}
    var openOrders: (OrderDestination) -> Void = { _ in }

    enum Placement { case hidden, scrolls, pinned }

    static func status(_ model: AccountModel) -> Placement {
        switch model.status {
        case .signedOut, .failed: return .pinned
        default: break
        }
        if model.lastError != nil || model.heldAfterRestore > 0 { return .pinned }
        if case .syncing = model.status, model.lastUpdated == nil, model.unreachableSince == nil { return .scrolls }
        return .hidden
    }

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
        h.combine(model.ordersExpanded)
        h.combine(model.ordersVersion)
        if root == .role("drafts") || root == .role("sent") {
            h.combine(model.scheduledSends.count)
        }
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
            if (root == .role("sent") || root == .role("drafts")), !model.scheduledSends.isEmpty {
                Button(action: openScheduled) {
                    HStack(spacing: 8) {
                        Image(systemName: "calendar.badge.clock").foregroundStyle(Theme.accent)
                        Text("\(model.scheduledSends.count) scheduled send\(model.scheduledSends.count == 1 ? "" : "s")")
                            .scaledFont(14, weight: .medium).foregroundStyle(Theme.ink)
                        Spacer()
                        Text("Manage").scaledFont(13.5, weight: .semibold).foregroundStyle(Theme.accent)
                    }
                    .padding(.horizontal, 14).frame(minHeight: 44)
                    .background(Theme.fill, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 8)
            }
            if root == .lane("marketing"), model.learnsTriage {
                MarketingRecapCard(model: model, open: open)
                    .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 8)
            }
            if root == model.selectedMailbox, root.isLane, !model.orders.isEmpty {
                OrderRollupCard(model: model, open: openOrders)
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

struct OfflineMarker: View {
    @Environment(AppState.self) private var app
    let model: AccountModel
    @State private var explaining = false

    static func shows(_ app: AppState, _ model: AccountModel) -> Bool {
        !AppState.isSample(model.id) && (app.networkDown || model.unreachableSince != nil)
    }

    var body: some View {
        Button { explaining = true } label: {
            ViewThatFits(in: .horizontal) {
                mark(words: true)
                mark(words: false)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Offline")
        .accessibilityHint("Says why, and what waits to go out")
        .popover(isPresented: $explaining) {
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
    func stillUnderKeyboard(_ active: Bool = true) -> some View {
        ignoresSafeArea(active ? .keyboard : [])
    }
}

private struct MailGround: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background { VellumPaper().ignoresSafeArea(edges: .vertical).accessibilityHidden(true) }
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

private struct OptionalBarGround: ViewModifier {
    let enabled: Bool
    var landscape = true

    func body(content: Content) -> some View {
        if enabled {
            content.modifier(BarGround(landscape: landscape))
        } else {
            content
        }
    }
}

struct BarGround: ViewModifier {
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
                        .accessibilityHidden(true)
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }
}

/// The open thread (PhoneThread): shared conversation view, in-thread Find bar, smart Reply / Reply All,
/// Done, Star, Remind Me, Delete, and More floating at the bottom.
struct ThreadScreen: View {
    @Environment(AppState.self) private var app
    @Bindable var model: AccountModel
    let openAppointment: (EmailSource, String, Int) -> Void
    var addAndReply: ((EmailSource, String, Int) -> Void)? = nil
    var openCalendar: ((CalendarItem) -> Void)? = nil
    var initialFind: String? = nil
    /// Beside the list (wide): whether this thread fills the screen. Nil when pushed over the list.
    var full: Binding<Bool>? = nil
    var showToast = true
    var suppressKeyboard = false
    var onAction: () -> Void = {}
    let back: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.hasRail) private var hasRail
    @State private var cursor = ThreadCursor()
    @State private var finding = false
    @State private var findQuery = ""
    @FocusState private var findFocused: Bool
    @State private var keyboardVisible = false
    @State private var swipePreviewOffset: CGFloat = 0
    private var filling: Bool { full?.wrappedValue == true }

    private var position: Int? { model.selection.flatMap { id in model.rows.firstIndex { $0.id == id } } }
    private var starred: Bool { model.selectedRow?.flagged == true }
    private var unread: Bool { (model.selectedRow?.unreadCount ?? 0) > 0 }
    private var replyStarted: Bool { model.hasThreadDraft }
    private var activeSnooze: SnoozedThread? { model.selection.flatMap { model.activeSnooze(for: $0) } }

    /// Auto-defaults Reply pill to Reply All on multi-recipient threads (when >1 person besides me is on the message).
    private var defaultsToReplyAll: Bool {
        guard let target = model.replyTarget() else { return false }
        let me = Set(model.identities.map { $0.email.lowercased() })
        let others = Set((target.from + target.to + target.cc).map { $0.email.lowercased() }.filter { !me.contains($0) })
        return others.count > 1
    }

    var body: some View {
        ThreadDetailView(
            model: model,
            cursor: cursor,
            footer: model.canLinkAppointments
                ? AnyView(FoundTimeStrip(model: model, add: openAppointment, addAndReply: addAndReply)) : nil,
            appointment: { src, title in openAppointment(src, title, 0) },
            onOpenCalendar: openCalendar
        )
        .offset(x: swipePreviewOffset)
        .modifier(MailGround())
        .contentShape(Rectangle())
        .safeAreaInset(edge: .top, spacing: 0) {
            if finding {
                findBar
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 36)
                .onChanged { g in
                    let dx = g.translation.width
                    guard abs(dx) > 1.8 * abs(g.translation.height) else {
                        if swipePreviewOffset != 0 { swipePreviewOffset = 0 }
                        return
                    }
                    // Subtle damped preview while dragging horizontally.
                    let canPrev = position.map { $0 > 0 } ?? false
                    let canNext = position.map { $0 + 1 < model.rows.count } ?? false
                    let allowed = (full != nil && !filling && dx < 0)
                        || (full != nil && filling && g.startLocation.x <= 24 && dx > 0)
                        || (dx < 0 && canNext) || (dx > 0 && canPrev)
                    if allowed {
                        swipePreviewOffset = max(-36, min(36, dx * 0.22))
                    }
                }
                .onEnded { g in
                    withAnimation(.snappy(duration: 0.2)) { swipePreviewOffset = 0 }
                    let dx = g.translation.width
                    guard abs(dx) > 2 * abs(g.translation.height), abs(dx) > 80 else { return }
                    let edge = g.startLocation.x <= 24
                    if let full, !full.wrappedValue {
                        if dx < 0 { setFull(true) }
                        return
                    }
                    if edge {
                        if full != nil, dx > 0 { setFull(false) }
                        return
                    }
                    if position != nil {
                        Haptics.selection()
                        model.moveSelection(dx < 0 ? 1 : -1)
                    }
                }
        )
        .accessibilityActions {
            if full != nil { Button(filling ? "Show List" : "Fill Screen") { setFull(!filling) } }
            Button("Find in Conversation") { openFind() }
        }
        .overlay(alignment: .bottom) {
            if !(keyboardVisible && !suppressKeyboard) {
                VStack(spacing: 0) {
                    if showToast {
                        UndoToast(model: model)
                    }
                    bar
                }
                .modifier(BarGround(landscape: full == nil || filling))
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay {
            // Hidden hardware-keyboard ⌘F trigger for in-thread find.
            Button("") { openFind() }
                .keyboardShortcut("f", modifiers: .command)
                .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
        // Only ignore keyboard when an external sheet or list search owns it; allow in-thread notes & Find to push above keyboard!
        .stillUnderKeyboard(suppressKeyboard)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarRole(.editor)
        .userActivity(CourierActivityType.viewThread, isActive: model.selection != nil) { activity in
            guard let id = model.selection else { return }
            let subject = model.messages.first?.subject ?? model.selectedRow?.subject ?? ""
            CourierHandoff.configureThread(activity, accountId: model.id, threadId: id, subject: subject)
        }
        .onAppear { applyInitialFindIfNeeded() }
        .onChange(of: model.selection) { _, id in
            if id == nil {
                back()
            } else {
                applyInitialFindIfNeeded()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            withAnimation(.easeOut(duration: 0.2)) { keyboardVisible = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(.easeOut(duration: 0.2)) { keyboardVisible = false }
        }
        .toolbar {
            if filling {
                ToolbarItem(placement: .topBarLeading) {
                    Button { setFull(false) } label: { Image(systemName: "sidebar.left") }.accessibilityLabel("Show List")
                }
            }
            // On the rail when one runs beside a pushed thread.
            if !(hasRail && full == nil) {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Haptics.selection()
                        model.moveSelection(-1)
                    } label: { Image(systemName: "chevron.up") }
                        .disabled(position.map { $0 == 0 } ?? true).accessibilityLabel("Previous Conversation")
                    Button {
                        Haptics.selection()
                        model.moveSelection(1)
                    } label: { Image(systemName: "chevron.down") }
                        .disabled(position.map { $0 + 1 >= model.rows.count } ?? true).accessibilityLabel("Next Conversation")
                }
            }
        }
    }

    private func applyInitialFindIfNeeded() {
        guard let term = initialFind?.trimmingCharacters(in: .whitespacesAndNewlines), !term.isEmpty else { return }
        findQuery = term
        cursor.find = term
        cursor.send(.find(0))
    }

    private func openFind() {
        withAnimation(.snappy(duration: 0.2)) { finding = true }
        if !findQuery.isEmpty {
            cursor.find = findQuery
            cursor.send(.find(0))
        }
        DispatchQueue.main.async { findFocused = true }
    }

    private func closeFind() {
        findFocused = false
        withAnimation(.snappy(duration: 0.2)) { finding = false }
        findQuery = ""
        cursor.find = nil
        cursor.found = nil
        cursor.findOccurrence = 0
        cursor.findCounts = [:]
    }

    private var findBar: some View {
        let hits = ThreadDetailView.findMatches(model, cursor.find)
        let total = cursor.totalFindMatches(in: hits)
        let ordinal = cursor.currentFindOrdinal(in: hits)
        return HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").scaledFont(14).foregroundStyle(Theme.secondary)
                TextField("Find in conversation", text: $findQuery)
                    .scaledFont(15)
                    .focused($findFocused)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    .onSubmit {
                        Haptics.selection()
                        cursor.send(.find(1))
                    }
                    .onChange(of: findQuery) { _, next in
                        let trimmed = next.trimmingCharacters(in: .whitespaces)
                        cursor.find = trimmed.isEmpty ? nil : trimmed
                        cursor.findCounts = [:]
                        cursor.send(.find(0))
                    }
                if !findQuery.isEmpty {
                    Text(hits.isEmpty ? "0" : "\(ordinal ?? 1)/\(total)")
                        .scaledFont(12, weight: .medium).monospacedDigit()
                        .foregroundStyle(Theme.secondary)
                }
            }
            .padding(.horizontal, 10).frame(minHeight: 38)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 10))
            Button {
                Haptics.selection()
                cursor.send(.find(-1))
            } label: {
                Image(systemName: "chevron.up").scaledFont(15, weight: .medium).foregroundStyle(Theme.ink)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(hits.isEmpty)
            .opacity(hits.isEmpty ? 0.35 : 1)
            .accessibilityLabel("Previous match")
            Button {
                Haptics.selection()
                cursor.send(.find(1))
            } label: {
                Image(systemName: "chevron.down").scaledFont(15, weight: .medium).foregroundStyle(Theme.ink)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(hits.isEmpty)
            .opacity(hits.isEmpty ? 0.35 : 1)
            .accessibilityLabel("Next match")
            Button("Done", action: closeFind)
                .scaledFont(15, weight: .semibold).foregroundStyle(Theme.accent)
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                .keyboardShortcut(.escape, modifiers: [])
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
        .background(Theme.ground)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func setFull(_ on: Bool) {
        guard let full, full.wrappedValue != on else { return }
        Haptics.light()
        if on { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
        withAnimation(.snappy) { full.wrappedValue = on }
    }

    private var bar: some View {
        let reminder = model.offersOpen(.remind) ? model.selection : nil
        return ViewThatFits(in: .horizontal) {
            barRow(slot: 50, replyPadding: 20, reminder: reminder)
            barRow(slot: 44, replyPadding: 14, reminder: reminder)
            barRow(slot: 44, replyPadding: 10, reminder: reminder, compact: true)
            barRow(slot: 44, replyPadding: 0, reminder: reminder, compact: true)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func barRow(slot: CGFloat, replyPadding: CGFloat, reminder: String?, compact: Bool = false) -> some View {
        let primaryReplyAll = defaultsToReplyAll
        let replyTitle = replyStarted ? "Draft" : (primaryReplyAll ? "Reply All" : "Reply")
        let replyIcon = replyStarted ? "pencil.line" : (primaryReplyAll ? "arrowshape.turn.up.left.2" : "arrowshape.turn.up.left")
        return HStack(spacing: 0) {
            HStack(spacing: 0) {
                if let snooze = activeSnooze {
                    Button {
                        Haptics.light()
                        onAction()
                        model.unsnooze([snooze.id])
                    } label: { icon("bell.slash", slot) }.accessibilityLabel("Unsnooze")
                } else if model.offersOpen(.done) {
                    Button {
                        Haptics.medium()
                        onAction()
                        model.archiveSelection()
                    } label: { icon("checkmark", slot) }.accessibilityLabel(model.doneLabel)
                }
                Button {
                    Haptics.light()
                    onAction()
                    model.toggleStar()
                } label: { icon(starred ? "star.fill" : "star", slot) }.accessibilityLabel(starred ? "Unstar" : "Star")
                if let reminder {
                    Button {
                        Haptics.light()
                        onAction()
                        model.run(.remind, on: [reminder])
                    } label: { icon(RowAction.remind.icon(), slot) }
                        .accessibilityLabel(RowAction.remind.title())
                }
                if model.offersOpen(.trash), !compact {
                    Button {
                        Haptics.rigid()
                        onAction()
                        model.trashSelection()
                    } label: { icon("trash", slot) }.accessibilityLabel("Delete")
                }
                Menu {
                    let quick = model.quickActions.filter(\.isRunnable)
                    if let id = model.selection, !quick.isEmpty {
                        let expected = model.shownSourceIds([id], reading: true)
                        Section {
                            ForEach(quick) { q in
                                Button {
                                    Haptics.light()
                                    onAction()
                                    app.run(q, on: [id], in: model, expected: expected)
                                } label: { Label(q.name, systemImage: q.icon) }
                            }
                        }
                    }
                    Section {
                        Button { if app.current === model { app.compose(reply: true, all: false) } } label: {
                            Label("Reply", systemImage: "arrowshape.turn.up.left")
                        }
                        .disabled(!model.canReply)
                        Button { if app.current === model { app.compose(reply: true, all: true) } } label: {
                            Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
                        }
                        .disabled(!model.canReply)
                        Button { if app.current === model { app.forward() } } label: {
                            Label("Forward", systemImage: "arrowshape.turn.up.right")
                        }
                        .disabled(!model.canReply)
                    }
                    Button { openFind() } label: { Label("Find in Conversation", systemImage: "magnifyingglass") }
                    if model.offersOpen(.inbox) {
                        Button {
                            Haptics.medium()
                            onAction()
                            model.notDoneSelection()
                        } label: { Label("Move to Inbox", systemImage: RowAction.inbox.icon()) }
                    }
                    Button {
                        Haptics.light()
                        onAction()
                        model.toggleUnread()
                    } label: {
                        unread ? Label("Mark as Read", systemImage: "envelope.open") : Label("Mark as Unread", systemImage: "envelope.badge")
                    }
                    if let reminder {
                        Button(RowAction.remind.title(), systemImage: RowAction.remind.icon()) {
                            Haptics.light()
                            onAction()
                            model.run(.remind, on: [reminder])
                        }
                    }
                    if model.canLoadImages {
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
                        Button {
                            Haptics.medium()
                            onAction()
                            model.notSpamSelection()
                        } label: { Label("Not Spam", systemImage: RowAction.notSpam.icon()) }
                    }
                    if compact, model.offersOpen(.trash) {
                        Button(role: .destructive) {
                            Haptics.rigid()
                            onAction()
                            model.trashSelection()
                        } label: { Label("Delete", systemImage: "trash") }
                    }
                    if model.offersOpen(.spam) {
                        Section {
                            Button(role: .destructive) {
                                Haptics.rigid()
                                onAction()
                                model.spamSelection()
                            } label: { Label("Mark as Spam", systemImage: "xmark.bin") }
                        }
                    }
                } label: { icon("ellipsis", slot) }
                .accessibilityLabel("More")
            }
            .padding(.horizontal, slot >= 50 ? 8 : 4)
            .fixedSize()
            .modifier(FloatingPill())
            Spacer(minLength: 10)
            Button {
                if app.current === model {
                    Haptics.light()
                    app.compose(reply: true, all: primaryReplyAll, resume: replyStarted)
                }
            } label: {
                Group {
                    if compact && replyPadding > 0 {
                        Text(replyTitle).padding(.horizontal, replyPadding)
                    } else if replyPadding > 0 {
                        Label(replyTitle, systemImage: replyIcon).padding(.horizontal, replyPadding)
                    } else {
                        Image(systemName: replyIcon).frame(width: 52)
                    }
                }
                .scaledFont(16, weight: .semibold)
                .foregroundStyle(Theme.onPrimary)
                .lineLimit(1)
                .fixedSize()
                .frame(height: 52)
                .background(Theme.primary, in: Capsule())
                .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
            }
            .buttonStyle(.plain)
            .disabled(!model.canReply)
            .opacity(model.canReply ? 1 : 0.4)
            .contextMenu {
                Button { if app.current === model { app.compose(reply: true, all: false) } } label: {
                    Label("Reply", systemImage: "arrowshape.turn.up.left")
                }
                Button { if app.current === model { app.compose(reply: true, all: true) } } label: {
                    Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
                }
                Button { if app.current === model { app.forward() } } label: {
                    Label("Forward", systemImage: "arrowshape.turn.up.right")
                }
            }
            .accessibilityLabel(replyStarted ? "Continue Reply" : replyTitle)
        }
    }

    private func icon(_ name: String, _ slot: CGFloat) -> some View {
        Image(systemName: name).scaledFont(18, weight: .medium).foregroundStyle(Theme.ink)
            .frame(width: slot, height: 52)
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
