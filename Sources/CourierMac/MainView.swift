import AppKit
import CoreSpotlight
import MailCore
import MailUI
import SwiftUI

struct RootView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        Group {
            if let model = app.current {
                // A new view per account: the list's table coordinator and the window's key state hold its model.
                MainView(window: MacWindow(app: app, model: model), model: model).id(model.id)
            } else if app.loaded {
                SignInView()
            } else {
                Theme.ground
            }
        }
        .onAppear {
            #if DEBUG
            if let size = DebugFlags.windowSize {
                DispatchQueue.main.async {
                    guard let w = NSApp.windows.first(where: { $0.isVisible }) else { return }
                    w.setFrame(NSRect(origin: w.frame.origin, size: size), display: true)
                }
            }
            #endif
        }
    }
}

/// The Mac window: a 56 pt rail with the account avatars and the places, then either the inbox (its lanes as
/// split tabs across the top, Superhuman's way, the beacon, 32 pt rows under day headings) or one thread in a
/// centered column. Every action has a key (`KeyMap`, `?` lists them) and a command in ⌘K (design.md "Navigation").
struct MainView: View {
    @Environment(AppState.self) private var app
    @Environment(\.openSettings) private var openSettings
    @State var window: MacWindow
    @Bindable var model: AccountModel
    @FocusState private var pageFocused: Bool
    /// The search field's text while Search is the place shown.
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    /// The labels the picker marks as set, read when it opens.
    @State private var pickerLabels: Set<String>?
    /// Bumped whenever the inline reply composer opens or refocuses so `ThreadDetailView` scrolls it into view.
    @State private var replyScroll = 0
    /// The mail pane's height: how tall the floating composer may grow.
    @State private var paneHeight: CGFloat = 800
    @State private var searchEvents: [CalendarItem] = []
    @State private var searchEventsGeneration = 0
    @State private var seenSendClosures = 0
    @State private var dismissedMeetingId: String?
    @SceneStorage("sidePanel.shown") private var storedPanelShown = true
    @SceneStorage("sidePanel.tab") private var storedPanelTab = MacWindow.PanelTab.opens.rawValue

    private var mailLayout: some View {
        HStack(spacing: 0) {
            Group {
                if window.calendarOpen { CalendarView(screen: window.calendar).overlay(alignment: .bottom) { capsule.padding(.bottom, 32) } }
                else if window.place == .thread { threadPage } else { inbox }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if !window.calendarOpen { MacMailPaper(showsLandscape: !window.panelShown) }
            }
            .overlay(alignment: .top) {
                // `B` and `⇧B` in the mail: quick add over the thread, the day panel beside it.
                if window.mailQuickAdd { QuickAddPanel(screen: window.calendar, addAndReply: model.record.isShared || model.selection == nil ? nil : { window.addAndReply() }).padding(.top, 96).transition(.opacity) }
            }
            .overlay(alignment: .topTrailing) {
                if !window.calendarOpen { upcomingMeetingPill }
            }
            .overlay(alignment: .bottom) {
                if window.gPending { gChordHUD }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { paneHeight = $0 }
            .overlay(alignment: .bottomTrailing) { composer }
            .animation(.snappy(duration: 0.22), value: app.composer?.id)
            .animation(.snappy(duration: 0.18), value: app.composerMinimized)
            .animation(.easeOut(duration: 0.14), value: window.gPending)
            .onChange(of: app.composer?.id) { _, id in
                window.composerBlurred = false
                // The keys go back to the page once the card closes, however it closed.
                // Not when the user has moved on to a text field, such as search, while the send went out.
                if id == nil, MacWindow.focusIsFree { if window.reading { pageFocused = true } else { window.listFocus += 1 } }
            }
            // The side panel (design.md "Layout"): Recent opens or Today beside the list, the sender beside a
            // message. The list and the reading column give it the room.
            if !window.calendarOpen, window.panelShown {
                Rectangle().fill(Theme.hairline).frame(width: 1)
                SidePanel(window: window, model: model)
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.snappy(duration: 0.2), value: window.panelShown)
        // A day asked for (an event alert, the palette) shows in the panel's Today, beside the list.
        .onChange(of: window.owner.dayPanelAsked) { _, _ in window.showToday() }
        // The shared commands, alerts and quick add ask for the day with `dayPanel`, Recent opens and a person with
        // `sidePanel`: on the Mac all three are the side panel, never a sheet. `MacWindow` keeps `dayPanel` true
        // exactly while Today shows, so only a change from outside acts here.
        .onChange(of: window.owner.dayPanel) { _, on in
            if on { if !window.todayVisible { window.showToday() } } else if window.todayVisible { window.panelShown = false }
        }
        .onChange(of: model.sidePanel) { _, panel in
            guard let panel else { return }
            model.sidePanel = nil
            switch panel {
            case .opens: window.showOpens()
            case .contact(let a):
                window.panelContact = a
                window.panelShown = true
            }
        }
        .onChange(of: model.selection) { _, id in
            window.panelContact = nil
            if id != nil { window.orderDestination = nil }
        }
        // Each window keeps whether its panel shows, and which tab: restored at once, tab first, and a day an alert
        // already asked for still shows.
        .onAppear {
            let asked = window.owner.dayPanel
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) {
                window.batchPanel {
                    window.panelTab = MacWindow.PanelTab(rawValue: storedPanelTab) ?? .opens
                    window.panelShown = storedPanelShown
                    if asked { window.showToday() }
                }
            }
        }
        .onChange(of: model.importedEventDay, initial: true) { _, day in
            guard let day else { return }
            model.importedEventDay = nil
            window.openCalendar()
            window.calendar.goTo(day)
        }
        .onChange(of: window.panelShown) { _, on in storedPanelShown = on }
        .onChange(of: window.panelTab) { _, tab in storedPanelTab = tab.rawValue }
        .background(Theme.ground)
        .background(WindowReader { window.window = $0 })
        .ignoresSafeArea(edges: .top)
    }

    private var presentedLayout: some View {
        mailLayout
        .sheet(isPresented: Bindable(app).paletteOpen) {
            CommandPalette(commands: window.paletteCommands(), search: { text in
                window.reading = false
                window.searchFromCalendar = false
                model.selectedMailbox = .search(text)
            }, lookup: { window.paletteLookup($0) }) { app.paletteOpen = false }
        }
        .sheet(item: $window.splitPicker) { picker in
            CommandPalette(commands: picker.moves, prompt: picker.prompt) { window.splitPicker = nil }
        }
        .sheet(isPresented: Binding(get: { window.overlay == .snooze }, set: { if !$0 { window.overlay = .none } })) {
            SnoozePicker { window.snooze(until: $0) } close: { window.overlay = .none }
        }
        .sheet(isPresented: Binding(get: { window.overlay == .help }, set: { if !$0 { window.overlay = .none } })) {
            HelpSheet(place: window.place) { window.overlay = .none }
        }
        .sheet(isPresented: $window.scheduledSheetOpen) {
            ScheduledSendsSheet(model: model) { window.scheduledSheetOpen = false }
        }
        .sheet(isPresented: Binding(get: { pickerKind != nil }, set: { if !$0 { window.overlay = .none } })) {
            if let kind = pickerKind {
                MailboxPicker(kind: kind, model: model, current: pickerLabels) { choice, on in
                    window.pick(kind, choice: choice, on: on)
                } close: { window.overlay = .none }
                .task(id: window.pickerToken) {
                    pickerLabels = nil
                    let token = window.pickerToken
                    let ids = window.pickerTargets
                    guard kind == .label, !ids.isEmpty else { return }
                    let labels = await model.labels(of: ids)
                    // A lookup for an earlier showing of the picker is dropped.
                    if token == window.pickerToken { pickerLabels = labels }
                }
            }
        }
    }

    private var mailboxContent: some View {
        presentedLayout
        .onAppear {
            model.readsOnSelect = false
            seenSendClosures = app.sendClosures
            window.openSettings = { openSettings() }
            window.install()
            MailWebView.onHoverLink = { [window] url in window.hoveredLinkURL = url }
            if app.takeStackNavigation(for: model) { window.go(model.selectedMailbox) }
            else if case .role("inbox") = model.selectedMailbox { window.goInbox() }
            openAlert()
        }
        .onDisappear {
            MailWebView.onHoverLink = nil
            window.hoveredLinkURL = nil
            window.uninstall()
        }
        .onChange(of: window.tabs.map(\.id)) { _, _ in
            // The lanes arrive after the first draw: Inbox then opens the first tab. A split deleted or hidden in
            // Settings while open does the same.
            guard window.selectedTab == nil else { return }
            switch model.selectedMailbox {
            // Moves the list without taking the keys: text being edited, a reply's say, keeps them.
            // Not while something is picked: that would drop the picks and leave Delete on an unpicked row. It
            // happens once they clear.
            case .role("inbox"): if !window.reading, window.picked.isEmpty, !window.picksDropped { window.goInbox(focus: false) }
            case .lane: window.goInbox(focus: false)
            default: break
            }
        }
        // An alert opened a thread: it opens in the reader, and earlier picks don't ride along, even when the alert
        // names the row already focused.
        .onChange(of: model.alertOpens) { openAlert() }
        .onChange(of: window.picked.isEmpty) { _, empty in
            // Not once sync dropped the picks: that guard holds until the user moves, picks or presses Esc.
            if empty, !window.reading, !window.picksDropped, case .role("inbox") = model.selectedMailbox, window.selectedTab == nil {
                window.goInbox(focus: false)
            }
        }
        .onChange(of: model.selection) { _, id in
            window.hoveredLinkURL = nil
            if id == nil {
                if app.sendClosures != seenSendClosures {
                    seenSendClosures = app.sendClosures
                    window.readerClosedBySend()
                } else {
                    window.readerLost()
                }
            }
            // Done or Trash on the open thread opens the next one, which is then read.
            else if window.reading { model.markSelectionRead() }
        }
        .onChange(of: model.rowsVersion) { _, _ in
            if !model.rows.isEmpty { SpotlightIndexer.indexThreads(model.rows, accountId: model.id) }
        }
        .onChange(of: window.owner.agenda) { _, items in
            if !items.isEmpty { SpotlightIndexer.indexEvents(items, accountId: window.owner.id) }
        }
        // Only while something is picked: any change to which rows are shown drops picks that left.
        .onChange(of: window.picked.isEmpty ? [] : model.rows.map(\.id)) { window.reconcilePicks() }
        .userActivity(CourierActivityType.viewThread, isActive: window.place == .thread && model.selection != nil) { activity in
            guard let id = model.selection else { return }
            CourierHandoff.configureThread(activity, accountId: model.id, threadId: id, subject: model.selectedRow?.subject ?? "")
        }
        .userActivity(CourierActivityType.viewCalendar, isActive: window.calendarOpen) { activity in
            CourierHandoff.configureCalendar(activity, accountId: window.owner.id, day: window.calendar.span.start)
        }
        .onContinueUserActivity(CourierActivityType.viewThread) { app.handleUserActivity($0) }
        .onContinueUserActivity(CourierActivityType.composeDraft) { app.handleUserActivity($0) }
        .onContinueUserActivity(CourierActivityType.viewCalendar) { app.handleUserActivity($0) }
        .onContinueUserActivity(CSSearchableItemActionType) { app.handleUserActivity($0) }
        .onChange(of: app.paletteOpen, initial: true) { _, open in window.paletteChanged(open: open) }
        .onChange(of: model.selectedMailbox) { old, now in
            window.orderDestination = nil
            // The window's first move to its split, landing after an alert opened its thread: the reader stays.
            if window.keepsAlertReader(in: now) { return }
            window.reading = false
            window.picked = []
            // Search begun on the calendar ends when the search does.
            if !now.isSearch { window.searchFromCalendar = false }
            // A new search starts with nothing focused, so no row from the last list rides along into its results.
            if now.isSearch, old != now { model.selection = nil }
            if case .search(let text) = now {
                if text != query { query = text }
                if !old.isSearch { window.searchFocus += 1 }
            }
        }
    }

    var body: some View {
        mailboxContent
        .onChange(of: window.searchFocus) { searchFocused = true }
        .onChange(of: window.reading) { _, now in
            if now, app.composer?.accountId != model.id, !window.hasPendingWrite { pageFocused = true }
        }
        .onChange(of: window.pageFocus) { pageFocused = true }
        .onChange(of: inlineReply?.1.id, initial: true) { _, id in
            if id != nil {
                pageFocused = false
                replyScroll += 1
            }
        }
        .onChange(of: app.composerFocus) {
            if inlineReply != nil {
                pageFocused = false
                replyScroll += 1
            }
        }
        .onChange(of: query) { _, text in
            if model.selectedMailbox.isSearch, model.selectedMailbox != .search(text) { model.selectedMailbox = .search(text) }
            loadSearchEvents(text)
        }
    }

    private var pickerKind: MailboxPicker.Kind? {
        if case .picker(let k) = window.overlay { k } else { nil }
    }

    // MARK: Header

    /// The window's only header (design.md "Layout", R2MacInbox): the split tabs, roomy, under the traffic lights.
    /// Another place (Starred, Sent, Drafts, Done…) shows its name the same way beside a quiet Inbox to go back.
    /// Search shows its own field instead.
    @ViewBuilder private var header: some View {
        if model.selectedMailbox.isSearch {
            searchHeader.padding(.horizontal, Metrics.gutter + 34).padding(.top, 48).padding(.bottom, 10)
            Rectangle().fill(Theme.hairline).frame(height: 1)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 30) {
                    if model.selectedMailbox.isLane || model.selectedMailbox == .role("inbox") {
                        LaneTabs(window: window)
                    } else {
                        Button { window.goInbox() } label: {
                            Text(window.inboxName).lineLimit(1).font(.system(size: 18)).foregroundStyle(Theme.secondary).frame(height: 48)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help("\(window.inboxName)  G I").accessibilityLabel(spokenLabel("\(window.inboxName)  G I"))
                        Text(Self.title(model)).font(.system(size: 18, weight: .semibold)).foregroundStyle(Theme.ink)
                            .frame(height: 48)
                            .overlay(alignment: .bottom) { MailTabUnderline() }
                            .lineLimit(1)
                        if (model.selectedMailbox == .role("sent") || model.selectedMailbox == .role("drafts")), !model.scheduledSends.isEmpty {
                            Button { window.scheduledSheetOpen = true } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "calendar.badge.clock")
                                    Text("\(model.scheduledSends.count) scheduled")
                                }
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Theme.accent)
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(Theme.accent.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer(minLength: 0)
                    }
                    RefreshMark(model: model)
                }
                // Roomy, with no rule under it: the list starts after a gap, as Superhuman's does.
                .padding(.leading, Metrics.gutter + 34).padding(.trailing, 48).padding(.top, 60).padding(.bottom, 4)
            }
        }
    }

    /// The MacSearch artboard's field: the query in Gmail's syntax, the account it searches, and the filter chips under it.
    private var searchHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").font(.system(size: 15)).foregroundStyle(Theme.secondary)
                TextField(window.searchFromCalendar ? "Search events and mail" : "Search mail", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($searchFocused)
                    .onSubmit {
                        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { model.recordRecentSearch(trimmed) }
                        // Return opens the top row: the calendar's first event, or mail's top hit.
                        if window.searchFromCalendar, let e = searchEvents.first { window.openSearchEvent(e) }
                        else if let e = searchTopHit { window.openSearchEvent(e) }
                        else { toResults() }
                    }
                    .onKeyPress(.downArrow) { toResults(); return .handled }
                    .onKeyPress(.escape) { window.back(); return .handled }
                    .onKeyPress(.tab) {
                        guard let s = model.searchStatus.suggestion, SearchChips.lastWord(query) != nil else { return .ignored }
                        query = SearchChips.accept(s, in: query)
                        return .handled
                    }
                if app.models.count > 1 { Text(model.record.name).font(.system(size: 13)).foregroundStyle(Theme.secondary) }
                ButtonKey("esc")
            }
            .padding(.leading, 16).padding(.trailing, 14).frame(height: 44)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 12))
            HStack(spacing: 16) {
                SearchChipRow(text: $query, suggestion: model.searchStatus.suggestion, height: 26).font(.system(size: 12.5))
                Spacer(minLength: 12)
            }
            if query.trimmingCharacters(in: .whitespaces).isEmpty, !model.recentSearches.isEmpty {
                RecentSearchesRow(queries: model.recentSearches, height: 26,
                                  onSelect: { query = $0 },
                                  onRemove: { model.removeRecentSearch($0) },
                                  onClear: { model.clearRecentSearches() })
                    .font(.system(size: 12.5))
            }
            if model.searchStatus.asked {
                SearchStatusLine(model: model, showsTime: true).font(.system(size: 12.5))
            }
        }
    }

    /// From the field to the results: the focus bar goes to the result opened most recently and often on this Mac,
    /// else to the first row (ranked first rows, design.md "Layout").
    private func toResults() {
        // Not until this query's results are in: the rows shown may still be the last query's.
        guard !model.searchStatus.searching, let first = model.rows.first else { return }
        if let likely = Frecency.shared.best(model.rows.map { Frecency.thread($0.id, account: model.id) }) {
            model.selection = model.rows[likely].id
        } else if model.selection == nil || !model.rows.contains(where: { $0.id == model.selection }) {
            model.selection = first.id
        }
        window.listFocus += 1
    }

    // MARK: Inbox

    private var inbox: some View {
        VStack(spacing: 0) {
            header
            SendIssuesView(model: model)
                .padding(.leading, Metrics.gutter + 34).padding(.trailing, 48)
            if model.selectedMailbox.isLane, let b = model.beacon {
                BeaconView(beacon: b, copy: window.copyCode, dismiss: model.dismissBeacon)
                    .padding(.leading, Metrics.gutter + 34).padding(.trailing, 48).padding(.top, 12).padding(.bottom, 2)
            }
            // Without highlights the card is only Delete: no card, and no margin, with nothing to delete.
            if model.selectedMailbox == .lane("marketing"), model.learnsTriage || model.marketingClearCount > 0 {
                MarketingRecapCard(model: model) { id in window.open(id, fromAlert: true) }
                    .modifier(ReadingWidthCard())
            }
            if model.selectedMailbox.isLane, !model.orders.isEmpty {
                OrderRollupCard(model: model, selected: window.panelShown ? window.orderDestination : nil,
                                open: window.showOrders)
                    .modifier(ReadingWidthCard())
            }
            if model.selectedMailbox.isLane, !model.rollups.isEmpty {
                RollupCard(model: model) { id in window.open(id, fromAlert: true) }
                    .modifier(ReadingWidthCard())
            }
            if model.selectedMailbox == .role("drafts"), !model.localDrafts.isEmpty {
                LocalDraftsList(model: model) { app.edit($0, in: model) }
                    .padding(.leading, Metrics.gutter + 34).padding(.trailing, 48)
            }
            if model.selectedMailbox.isSearch { searchEventsAbove }
            // The capsule floats at the window's bottom, under the events that follow mail's results.
            VStack(spacing: 0) {
                threadList
                    .overlay { if model.rows.isEmpty, !model.orders.contains(where: \.active), !(model.selectedMailbox == .role("drafts") && !model.localDrafts.isEmpty), !(model.selectedMailbox.isSearch && !searchEvents.isEmpty) { emptyList } }
                if model.selectedMailbox.isSearch, !window.searchFromCalendar { searchEventsBelow }
            }
            .overlay(alignment: .bottom) { if window.picked.isEmpty { capsule.padding(.bottom, 32) } else { selectionBar } }
            .overlay(alignment: toastAlignment) { toast.padding(.bottom, window.picked.isEmpty ? 84 : 0) }
            statusLine
        }
        .frame(maxWidth: .infinity)
        // On the stack, not the card: a card with nothing to show yet is no view to run a task on.
        .task(id: MarketingClearKey(model)) {
            if model.selectedMailbox == .lane("marketing") { await model.refreshMarketingClearCount() }
        }
    }

    // MARK: Events in search

    /// On the calendar's search: its events, upcoming first, then "Mail". In mail's: an upcoming event whose title
    /// holds every word typed, as the top hit (design.md "Search", R6MacCalendarSearch, R6MacMailSearch).
    @ViewBuilder private var searchEventsAbove: some View {
        if window.searchFromCalendar {
            if !searchEvents.isEmpty {
                SearchEventsSection(title: "Events", items: Array(searchEvents.prefix(6)), firstKey: true) { window.openSearchEvent($0) }
                if !model.rows.isEmpty { SearchSectionTitle(title: "Mail") }
            }
        } else if let top = searchTopHit {
            SearchEventsSection(title: "Top hit", items: [top], firstKey: true) { window.openSearchEvent($0) }
            if !model.rows.isEmpty { SearchSectionTitle(title: "Mail") }
        }
    }

    /// In mail's search, up to three events under the mail.
    @ViewBuilder private var searchEventsBelow: some View {
        let rest = searchEvents.filter { $0.id != searchTopHit?.id }.prefix(3)
        if !rest.isEmpty {
            Rectangle().fill(Theme.hairline).frame(height: 1)
            SearchEventsSection(title: "Events", items: Array(rest), firstKey: false) { window.openSearchEvent($0) }
                .padding(.bottom, 84) // clear of the capsule
        }
    }

    private var searchTopHit: CalendarItem? {
        window.searchFromCalendar ? nil : EventResults.topHit(searchEvents, query: query)
    }

    /// The events matching the query, read from the store off the main actor as it changes; a later keystroke's
    /// read wins. Enough are read that ranking can still find a top hit among them.
    private func loadSearchEvents(_ text: String) {
        searchEventsGeneration += 1
        let calendar = window.owner
        guard calendar.hasCalendar, !text.trimmingCharacters(in: .whitespaces).isEmpty else { searchEvents = []; return }
        let generation = searchEventsGeneration, mail = calendar.context.mail, account = calendar.id, hidden = calendar.hiddenCalendars
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                (try? mail.read { try $0.searchEvents(EventQuery.parse(text), limit: 50, hidden: hidden) }) ?? []
            }.value
            guard generation == searchEventsGeneration else { return }
            searchEvents = EventResults.ranked(found, account: account)
        }
    }

    /// The bottom capsule (R2MacInbox): account, Search, Commands, Calendar, Compose.
    private var capsule: some View {
        BottomCapsule(model: model, window: window)
    }

    /// The picked conversations' actions, floating over the list: buttons with their keys in tooltips.
    @ViewBuilder private var selectionBar: some View {
        if !window.picked.isEmpty {
            HStack(spacing: 2) {
                Text("\(window.picked.count) selected").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.onStrip)
                    .padding(.leading, 6).padding(.trailing, 8)
                BarIcon("checkmark", model.doneLabel + "  E") { window.act(.done) }
                if model.canSnooze, !model.snoozable(window.targets).isEmpty {
                    BarIcon("clock", "Snooze  H") { window.openSnooze() }
                }
                BarIcon("star", "Star  S") { window.act(.star) }
                BarIcon("envelope.badge", "Read or unread  U") { window.act(.read) }
                BarIcon("tag", "Label  L") { window.openPicker(.label) }
                BarIcon("folder", "Move  V") { window.openPicker(.move) }
                BarIcon("trash", "Delete  #") { window.act(.trash) }
                if model.learnsTriage {
                    let moves = model.bulkLaneMoves()
                    if !moves.isEmpty {
                        Menu {
                            ForEach(moves) { m in
                                Button(m.title) {
                                    let ids = model.rows.map(\.id).filter(window.picked.contains)
                                    model.teachBulk(m, threadIds: ids)
                                    window.picked.removeAll()
                                }
                            }
                        } label: {
                            Image(systemName: "tray.and.arrow.down").font(.system(size: 13)).foregroundStyle(Theme.onStrip)
                                .frame(width: 28, height: 28).contentShape(Rectangle())
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .help("Move to Split  M").accessibilityLabel(spokenLabel("Move to Split"))
                    }
                }
                Rectangle().fill(Theme.stripSecondary.opacity(0.4)).frame(width: 1, height: 16).padding(.horizontal, 4)
                BarIcon("xmark", "Clear  esc") { window.clearPicks() }
            }
            .padding(.horizontal, 6).frame(height: 40)
            .stripSurface(RoundedRectangle(cornerRadius: Metrics.cardRadius))
            .padding(.bottom, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// No permanent sync line: one shows only while offline or when something fails (mail-refresh.md).
    @ViewBuilder private var statusLine: some View {
        if showsStatus {
            HStack(spacing: 12) { StatusLine(model: model) }
                .padding(.horizontal, Metrics.gutter).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// No permanent sync line: shows during first sync, while offline or rate-limited, or when something fails
    /// or needs attention (mail-refresh.md). Routine syncs stay quiet so the list never shifts or blinks.
    private var showsStatus: Bool {
        if model.heldAfterRestore > 0 { return true }
        switch model.status {
        case .idle: return false
        case .syncing(let message): return model.lastUpdated == nil || message != "Syncing"
        case .offline, .signedOut, .failed: return true
        }
    }

    private var emptyList: some View {
        let isInboxView = model.selectedMailbox.isLane || model.selectedMailbox == .role("inbox")
        return VStack(spacing: 10) {
            if Theme.current == .vellum, isInboxView {
                Image(systemName: "checkmark.circle").font(.system(size: 25, weight: .light))
                    .foregroundStyle(Theme.emphasis).accessibilityHidden(true)
            }
            Text(emptyListMessage)
                .font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.secondary)
        }
        .allowsHitTesting(false)
    }

    private var emptyListMessage: String {
        switch model.selectedMailbox {
        case .search: query.trimmingCharacters(in: .whitespaces).isEmpty ? "" : "No matching mail"
        case .lane, .role("inbox"): "All done"
        case .role("snoozed"): "No snoozed mail"
        case .role("drafts"): "No drafts"
        case .role("sent"): "No sent mail"
        case .role("archive"): "No archived mail"
        case .role("trash"): "No trash"
        case .role("junk"): "No spam"
        case .starred: "No starred mail"
        default: "No messages"
        }
    }

    static func title(_ model: AccountModel) -> String {
        switch model.selectedMailbox {
        case .lane(let id): model.lanes.first { $0.id == id }?.lane.name ?? "Inbox"
        case .starred: "Starred"
        case .search: "Search"
        case .role("snoozed"): "Snoozed"
        case .role(let r): PrimaryMailbox.all.first { $0.role == r }?.title ?? r.capitalized
        case .id(let id): model.mailboxes.first { $0.id == id }?.name ?? "Mailbox"
        }
    }

    // MARK: Composer, G-Chord HUD & Upcoming Meeting Banner

    /// Vertical clearance above the bottom capsule / thread action bar (accounting for the offline status line).
    private var bottomChromeClearance: CGFloat {
        if window.place == .thread && !window.calendarOpen { return 82 }
        return (showsStatus && !window.calendarOpen ? 30 : 0) + 100
    }

    /// Visible chord hint while `G` waits for its second key.
    private var gChordHUD: some View {
        HStack(spacing: 12) {
            Text("Go to").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.onStrip)
            Group {
                chordItem("I", "Inbox")
                if model.canSnooze { chordItem("H", "Snoozed") }
                chordItem("S", "Starred")
                chordItem("D", "Drafts")
                chordItem("T", "Sent")
                chordItem("E", "Done")
                if window.owner.hasCalendar {
                    chordItem("C", "Calendar")
                    chordItem("B", "Day")
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .stripSurface(Capsule())
        .padding(.bottom, bottomChromeClearance)
        .allowsHitTesting(false)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private func chordItem(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            ButtonKey(key, dark: true)
            Text(label).font(.system(size: 12)).foregroundStyle(Theme.stripSecondary)
        }
    }

    /// Floating Join banner when a meeting starts within 5 minutes or is live.
    @ViewBuilder private var upcomingMeetingPill: some View {
        if window.owner.hasCalendar {
            TimelineView(.periodic(from: .now, by: 30)) { ctx in
                Group {
                    let agenda = MeetingAgenda(window.owner.agenda, now: ctx.date,
                                               calendars: window.owner.calendars, hidden: window.owner.hiddenCalendars)
                    if let soon = agenda.upcomingStrip(at: ctx.date) ?? agenda.soon(at: ctx.date),
                       soon.id != dismissedMeetingId, let join = soon.joinURL {
                        HStack(spacing: 8) {
                            Circle().fill(Theme.free).frame(width: 7, height: 7)
                            Text(soon.shownTitle).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                            Text(soon.start <= ctx.date ? "Now" : soon.start.formatted(date: .omitted, time: .shortened))
                                .font(.system(size: 12)).foregroundStyle(Theme.secondary).monospacedDigit()
                            Button("Join") { MeetingLink.open(join) }
                                .buttonStyle(PrimaryButtonStyle())
                                .controlSize(.small)
                                .help("Join  ⌘J")
                            Button { dismissedMeetingId = soon.id } label: {
                                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss meeting banner")
                        }
                        .padding(.leading, 12).padding(.trailing, 10).padding(.vertical, 6)
                        .modifier(MailCapsule(shadow: 0.08, radius: 10))
                        .padding(.top, 58).padding(.trailing, 32)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
        }
    }

    /// The open draft as a card over the thread or the list (or compact minimized pill), in this account's window only.
    @ViewBuilder private var composer: some View {
        if let open = app.composer, inlineReply == nil, let (m, draft) = app.openDraft() {
            if app.composerMinimized {
                HStack(spacing: 8) {
                    Button {
                        if app.current !== m { _ = app.switchAccount(to: m.id) }
                        app.composerMinimized = false
                        window.composerBlurred = false
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "square.and.pencil").font(.system(size: 12)).foregroundStyle(Theme.accent)
                            Text(draft.subject.isEmpty ? "Draft" : draft.subject)
                                .font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.ink)
                                .lineLimit(1).frame(maxWidth: 180, alignment: .leading)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Restore draft")
                    Button { closeComposer(open.id) } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.secondary)
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Save and close draft")
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .modifier(MailCapsule(shadow: 0.12, radius: 12))
                .padding(.trailing, 24).padding(.bottom, bottomChromeClearance)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if open.accountId == model.id {
                // About 330 pt of the card is its header, fields, footer and margin: the text gets what is left.
                ComposerCard(model: m, draft: draft, editorMax: max(80, min(320, paneHeight - 360)),
                             onMinimize: {
                                 app.composerSession?.flush()
                                 app.composerMinimized = true
                                 window.composerBlurred = true
                                 if window.place == .list { window.listFocus += 1 } else { window.pageFocus += 1 }
                             }) {
                    closeComposer(open.id)
                }
                    .id(open.id)
                    // Where it is, so Esc blurs it only from its own fields (MacWindow.inComposer).
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { window.composerFrame = $0 }
                    // Always lifted cleanly above the bottom capsule / thread action bar so it never overlaps them.
                    .padding(.trailing, 24).padding(.bottom, bottomChromeClearance)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    /// The undo toast sits at the bottom center, or under the thread's column while the composer is open.
    private var toastAlignment: Alignment { app.composer == nil ? .bottom : .bottomLeading }

    private var toast: some View {
        UndoToast(model: model)
            .padding(.leading, app.composer == nil ? 0 : 72)
    }

    /// Closes the card for `draftId`, if it is still the one open.
    private func closeComposer(_ draftId: String) {
        if app.composer?.id == draftId { app.composer = nil }
    }

    // MARK: Thread

    /// A thread opens alone (design.md "Layout"): a centered reading column about 800 pt wide on the window's own
    /// ground, scrolling the full width so the scroller sits at the window's edge,
    /// back to the split at the top left, its place and Previous and Next at the top right, and the action bar
    /// with Reply floating at the bottom. A reply pops out at the lower right, so the thread scrolls while you write.
    private var threadPage: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { window.back() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                        Text(Self.backTitle(model, window)).font(.system(size: 13))
                    }
                    .foregroundStyle(Theme.secondary)
                    .padding(.horizontal, 8).frame(height: Metrics.control)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Back  esc")
                Spacer(minLength: 12)
                if let i = model.rows.firstIndex(where: { $0.id == model.selection }) {
                    Text("\(i + 1) of \(model.rows.count)\(model.hasMore ? "+" : "")").font(.system(size: 12.5)).foregroundStyle(Theme.secondary)
                        .padding(.trailing, 8)
                }
                RowIcon("chevron.up", "Previous Conversation  K") { window.move(-1) }
                RowIcon("chevron.down", "Next Conversation  J") { window.move(1) }
            }
            .padding(.leading, 30).padding(.trailing, 32).padding(.top, 58).frame(height: 98, alignment: .top)
            VStack(spacing: 0) {
                if window.cursor.find != nil { FindBar(window: window, model: model) }
                ThreadDetailView(model: model, cursor: window.cursor, footer: AnyView(threadFooter), scrollToFooter: replyScroll,
                                 appointment: { source, title in
                                     guard app.current === model, window.owner === model else { return }
                                     window.calendar.openQuickAdd(from: source, title: title)
                                 },
                                 onOpenCalendar: window.owner.hasCalendar ? { item in window.showInCalendar(item) } : nil)
            }
            // Instant URL hover preview pill in the bottom-left corner of the thread pane.
            .overlay(alignment: .bottomLeading) {
                if let url = window.hoveredLinkURL, !url.isEmpty {
                    Text(url)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.edge, lineWidth: 0.75))
                        .frame(maxWidth: 460, alignment: .leading)
                        .padding(.leading, 14).padding(.bottom, 8)
                        .allowsHitTesting(false)
                }
            }
            // With an expanded reply popped out at the lower right, the bar moves to the column's left edge (R2MacReply).
            .overlay(alignment: .bottom) {
                let expandedComposer = app.composer?.accountId == model.id && !app.composerMinimized
                HStack(spacing: 0) {
                    actionBar.padding(.leading, expandedComposer ? 4 : 0)
                    if expandedComposer { Spacer(minLength: 0) }
                }
                .frame(maxWidth: Metrics.sheet)
                .padding(.bottom, 22)
            }
            .overlay(alignment: toastAlignment) { toast.padding(.bottom, 80) }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($pageFocused)
        .onAppear {
            if app.composer?.accountId != model.id, !window.hasPendingWrite { pageFocused = true }
        }
    }

    /// The thread action bar (R2MacThread): Done, Star, Delete and More, each with its key, then Reply.
    private var actionBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 2) {
                if model.offers(.done) {
                    BarButton("checkmark", model.doneLabel, key: "E") { window.act(.done) }
                } else if model.offers(.inbox) {
                    BarButton("tray.and.arrow.up", "Inbox", key: nil) { window.act(.inbox) }
                }
                if let selectedId = model.selection, model.activeSnooze(for: selectedId) != nil {
                    BarButton("bell.slash", "Unsnooze", key: nil) { model.unsnooze([selectedId]) }
                } else if model.canSnooze, !model.snoozable(window.targets).isEmpty {
                    BarButton("clock", "Snooze", key: "H") { window.openSnooze() }
                }
                BarButton(starred ? "star.fill" : "star", starred ? "Unstar" : "Star", key: "S") { window.act(.star) }
                BarButton("tag", "Label", key: "L") { window.openPicker(.label) }
                if model.offers(.trash) { BarButton("trash", "Delete", key: "#") { window.act(.trash) } }
                threadMore
            }
            .padding(.horizontal, 6).frame(height: 46)
            .modifier(MailCapsule(shadow: 0.08, radius: 12))
            // Reply hides only while the open composer answers this thread: a new message or another thread's reply
            // leaves it.
            if !(app.composer?.accountId == model.id && app.composer.map { model.repliedThread($0.draft) == model.selection } == true) {
                Button { window.reply(all: false) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrowshape.turn.up.left").font(.system(size: 13, weight: .semibold))
                        Text("Reply").font(.system(size: 15, weight: .semibold))
                        ButtonKey("R", dark: true)
                    }
                    .foregroundStyle(Theme.onPrimary)
                    .padding(.horizontal, 20).frame(height: 46)
                    .background(Theme.primary, in: Capsule())
                    .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Reply  R").accessibilityLabel("Reply")
            }
        }
    }

    /// Every thread action the header doesn't show, with its key.
    private var threadMore: some View {
        Menu {
            Button(starred ? "Unstar  S" : "Star  S") { window.act(.star) }
            Button(model.messages.contains(where: { !$0.seen }) ? "Mark as Read  U" : "Mark as Unread  U") { window.act(.read) }
            Button("Label…  L") { window.openPicker(.label) }
            Button("Move…  V") { window.openPicker(.move) }
            if model.canSnooze, !model.snoozable(window.targets).isEmpty { Button("Snooze…  H") { window.openSnooze() } }
            FollowUpItems(model: model)
            if let id = model.selection, let teach = model.laneMoves(for: id) {
                Menu("Move to Split  M") {
                    ForEach(teach.moves) { m in Button(m.title) { model.teach(m, target: teach.target, forSender: false) } }
                    if !teach.sender.isEmpty {
                        Divider()
                        Menu("Always for \(teach.sender)") {
                            ForEach(teach.moves) { m in Button(m.title) { model.teach(m, target: teach.target, forSender: true) } }
                        }
                    }
                }
            }
            Divider()
            Button("Print…  ⌘P") { window.printCurrentThread() }
            Divider()
            Button("Reply  R") { window.reply(all: false) }
            Button("Reply All  ↩") { window.reply(all: true) }
            Button("Forward  F") { window.forward() }
            Divider()
            Button("Previous Conversation  K") { window.move(-1) }
            Button("Next Conversation  J") { window.move(1) }
            Divider()
            if model.offers(.trash) { Button("Delete  #") { window.act(.trash) } }
            if model.offers(.spam) { Divider(); Button("Mark as Spam  !") { window.act(.spam) } }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink)
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("More").accessibilityLabel(spokenLabel("More"))
    }

    /// Under the last message: a started reply to go back to. Replies themselves pop out at the lower right.
    @ViewBuilder private var threadFooter: some View {
        if app.composer?.accountId != model.id, model.hasThreadDraft {
            HStack(spacing: 8) {
                Button { app.compose(reply: true, resume: true) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "pencil.line").font(.system(size: 13))
                        Text("Continue draft")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.system(size: 14)).foregroundStyle(Theme.ink)
                    .padding(.horizontal, 14).frame(height: 44)
                    .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius).strokeBorder(Theme.edge, lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button { deleteThreadDraft() } label: {
                    Image(systemName: "trash").font(.system(size: 13)).foregroundStyle(Theme.secondary)
                        .frame(width: 44, height: 44)
                        .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius).strokeBorder(Theme.edge, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Delete draft").accessibilityLabel(spokenLabel("Delete draft"))
                .accessibilityLabel("Delete draft")
                Button { window.reply(all: false) } label: {
                    HStack(spacing: 8) { Text("Reply"); ButtonKey("R") }
                        .font(.system(size: 14)).foregroundStyle(Theme.secondary)
                        .padding(.horizontal, 14).frame(height: 44)
                        .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius).strokeBorder(Theme.edge, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 18)
        }
    }

    /// The thread's started reply, deleted with Undo.
    private func deleteThreadDraft() {
        if let d = model.activeThreadDraft() { model.deleteDraft(d) } else if let m = model.serverDraftMessage() { model.deleteServerDraft(m) }
    }

    /// Who a reply to `m` goes to, by first name: its sender, or for one's own message its first recipient.
    static func firstName(_ m: MessageSummary, me: Set<String>) -> String {
        let fromMe = m.from.contains { me.contains($0.email.lowercased()) }
        let who = fromMe ? (m.to.first ?? m.from.first) : m.from.first
        guard let who else { return "" }
        return ComposerSession.firstName(who)
    }

    /// Replies never open in place: they pop out at the lower right like any draft (design.md "Layout").
    private var inlineReply: (AccountModel, Draft)? { nil }

    /// An alert opened a thread, maybe before this window was up: it opens in the reader, and earlier picks don't
    /// ride along, even when the alert names the row already focused.
    private func openAlert() {
        guard let id = model.takeAlert() else { return }
        window.picked = []
        window.open(id, fromAlert: true)
    }

    private var starred: Bool { model.selectedRow?.flagged == true }

    /// What `Esc` goes back to: the split or mailbox the thread was opened from.
    static func backTitle(_ model: AccountModel, _ window: MacWindow) -> String {
        window.selectedTab?.name ?? title(model)
    }

    /// The thread list: a recycling table (spike C1, docs/spikes/phase0-bench.md). Debug builds can host it in
    /// SwiftUI's `List` or a `LazyVStack` instead, to measure again (`--list-host list|lazy`).
    @ViewBuilder private var threadList: some View {
        #if DEBUG
        switch DebugFlags.listHost {
        case "lazy": LazyThreadList(model: model)
        case "list": nativeList
        default: ThreadTable(model: model, window: window, focus: window.listFocus, density: app.density, theme: Theme.current)
        }
        #else
        ThreadTable(model: model, window: window, focus: window.listFocus, density: app.density, theme: Theme.current)
        #endif
    }

    #if DEBUG
    private var nativeList: some View {
        List(model.rows, selection: $model.selection) { row in
            ThreadRowView(row: row).equatable().tag(row.id)
                .onAppear { if row.id == model.rows.last?.id { model.loadMore() } }
        }
    }
    #endif
}

/// Keep the illustration on one surface, behind both the text and the floating controls.
struct MacMailPaper: View {
    var panel = false
    var showsLandscape: Bool

    var body: some View {
        ZStack(alignment: .bottom) {
            VellumPaper()
            if showsLandscape {
                VellumLandscape(showsSun: true)
                    .frame(height: panel ? 146 : 94)
                    .opacity(panel ? 1 : 0.67)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct MailTabUnderline: View {
    var body: some View {
        let vellum = Theme.current == .vellum
        RoundedRectangle(cornerRadius: vellum ? 1.25 : 0)
            .fill(Theme.emphasis)
            .frame(height: vellum ? 2.5 : 2)
            .rotationEffect(.degrees(vellum ? -0.8 : 0))
            .offset(y: vellum ? -1 : 0)
    }
}

private struct MailCapsule: ViewModifier {
    let shadow: Double
    let radius: CGFloat

    func body(content: Content) -> some View {
        let vellum = Theme.current == .vellum
        content
            .background(Theme.raised, in: Capsule())
            .overlay {
                Capsule().strokeBorder(Theme.raisedEdge, lineWidth: vellum ? 1 : 0.5)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(shadow), radius: radius, y: vellum ? 8 : 4)
            .shadow(color: .black.opacity(vellum ? 0.06 : 0), radius: 2.5, y: 2)
    }
}

/// A quiet icon button with its key in the tooltip.
struct HeaderIcon: View {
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
            Image(systemName: name).font(.system(size: 14.5))
                .foregroundStyle(hover ? Theme.ink : Theme.secondary)
                .frame(width: 30, height: 28)
                .background(hover ? Theme.tabOn : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help).accessibilityLabel(spokenLabel(help))
    }
}

/// Reports the window a view is in.
struct WindowReader: NSViewRepresentable {
    let found: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = Probe()
        v.found = found
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Probe: NSView {
        var found: (NSWindow?) -> Void = { _ in }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let w = window
            DispatchQueue.main.async { [found] in found(w) }
        }
    }
}

/// The bottom capsule (design.md "Layout", R2MacInbox), centered under the list: the account (a click or ⌃Tab
/// cycles to the next), Search (`/`), Commands (⌘K), Calendar (`G C`) and Compose (`C`).
struct BottomCapsule: View {
    @Environment(AppState.self) private var app
    let model: AccountModel
    let window: MacWindow
    @State private var accountsOpen = false

    var body: some View {
        let owner = window.owner
        let logins = app.loginModels
        HStack(spacing: 6) {
            Button {
                accountsOpen.toggle()
            } label: {
                AccountAvatar(name: owner.record.name, color: app.color(of: owner), current: false, size: 32,
                              badge: logins.filter { $0 !== owner }.reduce(0) { $0 + $1.importantUnread })
            }
            .buttonStyle(.plain)
            .help(logins.count > 1 ? "\(owner.record.name): switch account  ⌃Tab" : owner.record.name)
            .accessibilityLabel(logins.count > 1 ? "\(owner.record.name), switch account" : owner.record.name)
            .popover(isPresented: $accountsOpen, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(logins) { account in
                        Button {
                            accountsOpen = false
                            _ = app.switchAccount(to: account.id)
                        } label: {
                            HStack(spacing: 10) {
                                AccountAvatar(name: account.record.name, color: app.color(of: account),
                                              current: account.id == owner.id, size: 26, badge: 0)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(account.record.name).font(.system(size: 13, weight: account.id == owner.id ? .semibold : .regular))
                                        .foregroundStyle(Theme.ink)
                                    Text(account.record.username).font(.system(size: 11)).foregroundStyle(Theme.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 10)
                                if account.importantUnread > 0 {
                                    Text("\(account.importantUnread)")
                                        .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.secondary).monospacedDigit()
                                }
                                if account.id == owner.id {
                                    Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.accent)
                                }
                            }
                            .padding(.horizontal, 8).padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Divider().padding(.vertical, 2)
                    Button {
                        accountsOpen = false
                        window.openSettings()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "gearshape").font(.system(size: 12)).foregroundStyle(Theme.secondary)
                            Text("Settings…").font(.system(size: 13)).foregroundStyle(Theme.ink)
                            Spacer()
                            ButtonKey("⌘,")
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .frame(minWidth: 230)
            }
            field("magnifyingglass", "Search", key: "/") { window.openSearch() }
            Rectangle().fill(Theme.raisedEdge).frame(width: 1, height: 20)
            field("command", "Commands", key: "⌘K") { app.paletteOpen = true }
            if owner.hasCalendar {
                Button { window.calendarOpen ? window.calendarEscapeToMail() : window.openCalendar() } label: {
                    Image(systemName: window.calendarOpen ? "tray" : "calendar").font(.system(size: 15))
                        .foregroundStyle(Theme.ink).frame(width: 36, height: 36).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(window.calendarOpen ? "Mail  G I" : "Calendar  G C")
                .accessibilityLabel(spokenLabel(window.calendarOpen ? "Mail  G I" : "Calendar  G C"))
            }
            // In the calendar it starts an event, as `C` does there.
            let event = window.calendarOpen && owner.calendars.contains { !$0.readOnly }
            Button { if event { window.calendar.openQuickAdd() } else { app.compose(reply: false) } } label: {
                Image(systemName: event ? "plus" : "pencil").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.onPrimary)
                    .frame(width: 36, height: 36).background(Theme.primary, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!event && !model.access.canDraft)
            .help(event ? "New event  C" : "New message  C").accessibilityLabel(event ? "New event" : "New message")
        }
        .padding(.horizontal, 6).frame(height: 48)
        .modifier(MailCapsule(shadow: 0.10, radius: 14))
    }

    private func field(_ icon: String, _ title: String, key: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 12.5, weight: .medium))
                Text(title).frame(maxWidth: .infinity, alignment: .leading)
                ButtonKey(key)
            }
            .font(.system(size: 14)).foregroundStyle(Theme.secondary)
            .padding(.horizontal, 10).frame(width: 168, height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(title)  \(key)").accessibilityLabel(spokenLabel("\(title)  \(key)"))
    }
}

/// A labeled button on the thread action bar, its key after the label.
struct BarButton: View {
    let icon: String
    let title: String
    let key: String?
    let action: () -> Void
    @State private var hover = false

    init(_ icon: String, _ title: String, key: String?, action: @escaping () -> Void) {
        self.icon = icon
        self.title = title
        self.key = key
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 13))
                Text(title).font(.system(size: 14))
                if let key { ButtonKey(key) }
            }
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 12).frame(height: 36)
            .background(hover ? Theme.fill : .clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(key.map { "\(title)  \($0)" } ?? title).accessibilityLabel(title)
    }
}

/// Bold names mark new mail. The underline marks the open split, even after its last unread message is read.
struct LaneTabs: View {
    let window: MacWindow

    private func tabButton(_ tab: InboxTab, index: Int) -> some View {
        let active = window.selected(tab)
        let weight: Font.Weight = tab.unread > 0 ? .bold : (active ? .semibold : .regular)
        let hint = index < 9 ? "\(tab.label)  ⌘\(index + 1)" : tab.label
        return Button { window.goTab(tab) } label: {
            // Keep the tabs still when mail arrives or a split is marked read.
            ZStack(alignment: .leading) {
                Text(tab.name).font(.system(size: 18, weight: .bold)).hidden()
                Text(tab.name).font(.system(size: 18, weight: weight))
            }
            .foregroundStyle(active || tab.unread > 0 ? Theme.ink : Theme.secondary)
            .frame(height: 48)
            .overlay(alignment: .bottom) { if active { MailTabUnderline() } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(window.leavesMailbox(tab) && window.app.composer != nil && !window.app.composerMinimized)
        .help(hint)
        .accessibilityLabel(spokenLabel(hint))
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 30) {
                ForEach(Array(window.tabs.enumerated()), id: \.element.id) { i, s in
                    tabButton(s, index: i).id(s.id)
                }
            }
            .padding(.trailing, 24)
        }
        // In a narrow window the tabs that don't fit fade out at the edge, and the open one is scrolled into view.
        .mask(HStack(spacing: 0) { Rectangle(); LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 24) })
        .onChange(of: window.selectedTab?.id, initial: true) { _, id in
            if let id {
                withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The right panel's toggle in a header: pressed while the panel shows.
struct PanelToggle: View {
    let on: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "sidebar.right").font(.system(size: 13.5)).foregroundStyle(on ? Theme.ink : Theme.secondary)
                .frame(width: Metrics.control, height: Metrics.control)
                .background(on ? Theme.tabOn : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Day panel  G B").accessibilityLabel(spokenLabel("Day panel  G B"))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// A white icon button on the floating selection bar.
struct BarIcon: View {
    let name: String
    let help: String
    let action: () -> Void

    init(_ name: String, _ help: String, action: @escaping () -> Void) {
        self.name = name
        self.help = help
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 13)).foregroundStyle(Theme.onStrip)
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help).accessibilityLabel(spokenLabel(help))
    }
}

#if DEBUG
/// The work app's list host for spike C1: a `LazyVStack` in a scroll view, rows keyed by id, the selected row
/// scrolled into view.
struct LazyThreadList: View {
    @Bindable var model: AccountModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.rows) { row in
                        ThreadRowView(row: row).equatable()
                            .padding(.horizontal, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(row.id == model.selection ? Color.accentColor.opacity(0.18) : .clear)
                            .contentShape(Rectangle())
                            .onTapGesture { model.selection = row.id }
                            .onAppear { if row.id == model.rows.last?.id { model.loadMore() } }
                            .id(row.id)
                    }
                }
            }
            .focusable()
            .onChange(of: model.selection) { _, id in if let id { proxy.scrollTo(id) } }
        }
    }
}
#endif

/// Roll-up and recap cards at a reading width (R6MacDev, R6MacMarketing): at most 720 pt, their left edge on the
/// rows' text, not the full width of the list.
struct ReadingWidthCard: ViewModifier {
    static let maxWidth: CGFloat = 720
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: Self.maxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, Metrics.gutter + 34).padding(.trailing, 48).padding(.top, 8).padding(.bottom, 4)
    }
}


/// A section of events in search: a quiet title, then rows of a color dot, the title, when and where. The first row of
/// the leading section shows ↩, which opens it.
struct SearchEventsSection: View {
    let title: String
    let items: [CalendarItem]
    let firstKey: Bool
    let open: (CalendarItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SearchSectionTitle(title: title)
            ForEach(Array(items.enumerated()), id: \.element.id) { i, e in
                Button { open(e) } label: {
                    HStack(spacing: 10) {
                        Circle().fill(CalendarStyle.color(e.color)).frame(width: 8, height: 8)
                        Text(e.shownTitle).font(.system(size: 13.5, weight: .medium)).foregroundStyle(Theme.ink).lineLimit(1)
                            .strikethrough(e.cancelled)
                        if let place = e.location, !place.isEmpty {
                            Text(place).font(.system(size: 13)).foregroundStyle(Theme.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 12)
                        Text(Self.when(e)).font(.system(size: 12.5)).foregroundStyle(Theme.secondary).monospacedDigit()
                        if firstKey, i == 0 { ButtonKey("↩") }
                    }
                    .padding(.leading, Metrics.gutter + 34).padding(.trailing, 48)
                    .frame(height: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show in the calendar")
            }
        }
    }

    /// "Tue Dec 15, 2 PM", "Mon Dec 14" for an all-day event, with the year when it isn't this one.
    static func when(_ e: CalendarItem, now: Date = Date()) -> String {
        let sameYear = Calendar.current.isDate(e.start, equalTo: now, toGranularity: .year)
        var f = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day()
        if !sameYear { f = f.year() }
        if !e.allDay { f = f.hour().minute() }
        return e.start.formatted(f)
    }
}

struct SearchSectionTitle: View {
    let title: String
    var body: some View {
        Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, Metrics.gutter + 34).padding(.top, 12).padding(.bottom, 4)
    }
}

/// Lists pending scheduled sends (`HOLDUNTIL`) with exact delivery time and 1-click cancellation.
struct ScheduledSendsSheet: View {
    let model: AccountModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Scheduled Sends").font(.headline).foregroundStyle(Theme.ink)
                Spacer()
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            if model.scheduledSends.isEmpty {
                Text("No scheduled sends")
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(model.scheduledSends) { item in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.subject.isEmpty ? "(no subject)" : item.subject)
                                .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                            if !item.recipients.isEmpty {
                                Text("To " + item.recipients.map(\.displayName).joined(separator: ", "))
                                    .font(.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                            }
                            Label("Sends \(RowDate.when(item.sendAt))", systemImage: "clock")
                                .font(.caption).foregroundStyle(Theme.accent)
                        }
                        Spacer(minLength: 8)
                        Button("Cancel") {
                            model.cancelScheduledSend(item.submissionId)
                        }
                        .buttonStyle(OutlineButtonStyle())
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.inset)
            }
        }
        .frame(width: 460, height: 340)
        .onAppear { model.reloadScheduledSends() }
    }
}

/// The Marketing list as its Delete sees it: any change to its rows (a star, a new message), its lane, or another
/// account counts again.
private struct MarketingClearKey: Hashable {
    let account: String, list: MailboxSelector, rows: Int, lane: LaneSummary?
    @MainActor init(_ model: AccountModel) {
        account = model.id; list = model.selectedMailbox; rows = model.rowsVersion
        lane = model.lanes.first { $0.id == "marketing" }
    }
}
