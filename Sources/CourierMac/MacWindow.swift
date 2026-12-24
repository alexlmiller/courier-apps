import AppKit
import MailCore
import MailUI
import SwiftUI
import WebKit

/// The Mac window's state and the actions its keys run (design.md "Navigation"): a thread open full width or the
/// list, the conversations picked for a bulk action, the overlay shown, and one key router for the whole window.
/// Keys go to the list and the thread page only while nothing is being typed and no sheet is up, the way the work
/// app's `KeyHandler` does it.
@MainActor @Observable
final class MacWindow {
    enum Overlay: Equatable { case none, help, picker(MailboxPicker.Kind), snooze }

    let app: AppState
    let model: AccountModel
    /// Mail and compose actions use model. The login owns the avatar, calendar and account switcher.
    var owner: AccountModel { app.inboxOwner(for: model) }
    /// A thread is open full width.
    var reading = false { didSet { syncDayPanel() } }

    /// The side panel at the right (R6MacInboxPanel, R6MacThreadContact): Recent opens or Today beside the list, the
    /// sender beside an open message. `I` shows and hides it; the window keeps both choices (`MainView`).
    enum PanelTab: String { case opens, today }
    enum ThreadPanelTab: String { case contact, today }
    var panelShown = true { didSet { syncDayPanel() } }
    var panelTab: PanelTab = .opens { didSet { syncDayPanel() } }
    var threadPanelTab: ThreadPanelTab = .contact { didSet { syncDayPanel() } }
    /// A person whose name was clicked in the open thread, shown in place of its sender until the thread changes.
    var panelContact: EmailAddress?
    var orderDestination: OrderDestination? { didSet { syncDayPanel() } }

    func showOrders(_ destination: OrderDestination) {
        // Mail shortcuts must not act on the conversation that was focused before the order.
        clearPicks()
        model.selection = nil
        batchPanel {
            orderDestination = destination
            panelShown = true
        }
    }
    /// Shows the Scheduled Sends management sheet.
    var scheduledSheetOpen = false
    /// URL currently hovered in a message's WebView, for the instant bottom-left preview pill.
    var hoveredLinkURL: String?

    /// `I` and ⌘K: never from the calendar, where the panel isn't drawn.
    func togglePanel() {
        guard !calendarOpen else { return }
        panelShown.toggle()
    }

    /// Today shows: the panel is drawn beside the list on Today, or beside an open thread on Today.
    var todayVisible: Bool {
        panelShown && !calendarOpen && ((!reading && orderDestination == nil && panelTab == .today) || (reading && threadPanelTab == .today))
    }
    /// Recent opens show: the panel is drawn beside the list, on its Opens tab.
    var opensVisible: Bool { panelShown && orderDestination == nil && panelTab == .opens && !calendarOpen && !reading }

    /// Out of the calendar or a thread, back to the list the panel stands beside.
    private func toList() {
        if calendarOpen { calendarEscapeToMail() }
        if reading { reading = false; listFocus += 1 }
    }

    /// `G B`, ⌘K and alerts: Today in the panel beside the list. One change, so a day asked for stays asked for.
    func showToday() {
        guard owner.hasCalendar else { return }
        batchPanel {
            toList()
            showPanel(.today)
        }
    }

    func toggleToday() { if todayVisible { panelShown = false } else { showToday() } }

    /// ⌘K Recent Opens: the panel's Opens tab beside the list.
    func showOpens() {
        batchPanel {
            toList()
            showPanel(.opens)
        }
        model.reloadRecentOpens()
    }

    func toggleOpens() { if opensVisible { panelShown = false } else { showOpens() } }

    func showPanel(_ tab: PanelTab) {
        batchPanel {
            orderDestination = nil
            panelTab = tab
            panelShown = true
        }
    }

    /// Several panel and place changes as one: `owner.dayPanel` is brought in line once, at the end. Turning it off
    /// part way would drop the day an alert or ⌘K asked for (`agendaFocus`) before Today shows it.
    func batchPanel(_ change: () -> Void) {
        panelBatch += 1
        change()
        panelBatch -= 1
        syncDayPanel()
    }
    @ObservationIgnored private var panelBatch = 0

    /// Today belongs to the same calendar even when a shared split is in front.
    private func syncDayPanel() {
        guard panelBatch == 0 else { return }
        let today = todayVisible
        if owner.dayPanel != today { owner.dayPanel = today }
    }

    /// Whom the panel shows beside the open thread: a name clicked in it, else the newest message's sender that
    /// isn't the account, else who the account wrote to.
    var panelAddress: EmailAddress? {
        if let panelContact { return panelContact }
        let mine = Set(model.identities.map { $0.email.lowercased() })
        let messages = model.messages
        if let a = messages.reversed().lazy.compactMap(\.from.first).first(where: { !mine.contains($0.email.lowercased()) }) { return a }
        return messages.last?.to.first { !mine.contains($0.email.lowercased()) }
    }
    /// Conversations picked with X or Space, ⇧J/⇧K, ⌘A or ⌘-click; triage keys act on them instead of the focused one.
    var picked: Set<String> = [] {
        // A new pick ends the dropped-picks guard; emptying the set, as a mailbox change does, keeps it.
        didSet { if picked.isEmpty { anchor = nil } else { picksDropped = false }; if picked != oldValue { pickChanges += 1 } }
    }
    /// The open thread left the list under the reader (read in an `is:unread` split, say). Nothing the user can see
    /// is chosen now: list actions, Delete included, act on nothing until they pick or move.
    func readerLost() {
        if reading { picked = []; picksDropped = true }
        reading = false
    }

    /// Called when Send / Send and Done intentionally closed the reader: leaves reader cleanly and restores list focus.
    func readerClosedBySend() {
        reading = false
        picked = []
        picksDropped = false
        listFocus += 1
    }

    /// The user's own reset of the picks (Esc, a click, a move to another list): also ends the dropped-picks guard.
    func clearPicks() {
        picked = []
        picksDropped = false
    }
    /// Counts changes to `picked`, by the user, sync or an alert, so a command captured on picks can tell they moved.
    @ObservationIgnored private var pickChanges = 0
    @ObservationIgnored private var palettePicks = 0
    @ObservationIgnored private var pickerPicks = 0
    /// Sync took every picked conversation away: list actions act on nothing until the user picks, moves or presses
    /// Esc, rather than falling back to the focused row the user never picked.
    private(set) var picksDropped = false
    /// ⇧J/⇧K is extending a range begun at `anchor`; any other move or pick ends it.
    private var extending = false
    /// The Reply or Forward waiting for its message to load; a newer one replaces it.
    private var pendingWrite: UUID?
    /// True while a Reply/Forward opened from the list is waiting for its message to load and open the composer.
    var hasPendingWrite: Bool { pendingWrite != nil }
    /// The open label or move picker was opened on picked conversations.
    private var pickerFromPicks = false
    /// Where a range from ⇧-click or ⇧J/⇧K starts.
    private var anchor: String?
    var overlay: Overlay = .none
    struct SplitPicker: Identifiable {
        let id = UUID()
        let prompt: String
        let moves: [Command]
    }
    var splitPicker: SplitPicker?
    /// `G` was pressed and the next key finishes the pair.
    var gPending = false
    /// Bumped to make the list first responder again.
    var listFocus = 0 { didSet { wantsList = true } }
    /// Bumped to put the keys in the search field.
    var searchFocus = 0 { didSet { wantsList = false } }
    /// The last focus asked for was the list, not the search field: a table's deferred focus request runs only then,
    /// so a table made as search opens can't take the keys back and turn Backspace into Trash.
    private(set) var wantsList = true

    /// Automatic focus changes must leave both editors and selectable text alone.
    static var focusIsFree: Bool {
        guard let w = NSApp.keyWindow, let r = w.firstResponder, r !== w else { return true }
        // The closing composer's own field or button, already out of the window or on its way out.
        guard let v = r as? NSView else { return false }
        return v.window == nil || v.isHiddenOrHasHiddenAncestor
    }
    static var editingField: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.isEditable == true
    }
    let cursor = ThreadCursor()
    /// The window this state belongs to; keys from any other window (Settings, a sheet) are left alone.
    weak var window: NSWindow?
    /// Bound from `MainView`'s `@Environment(\.openSettings)` so ⌘K, Help, and the rail open Settings on macOS 14+.
    @ObservationIgnored var openSettings: () -> Void = {}
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var gTask: Task<Void, Never>?

    init(app: AppState, model: AccountModel) {
        self.app = app
        self.model = model
    }

    private static func inWebView(_ r: NSResponder?) -> Bool {
        var v = r as? NSView
        while let view = v {
            if view is WKWebView { return true }
            v = view.superview
        }
        return false
    }

    /// The window whose keys are installed, for the menu bar's commands.
    static weak var active: MacWindow?
    /// What the menu bar item asked of a mail window that was closed, run once one opens.
    static var pending: (@MainActor (MacWindow) -> Void)?

    /// The mail window, when the menu bar's commands may act on it: it is the key window and nothing covers it.
    static var forMenu: MacWindow? {
        guard let w = active, let nw = w.window, nw.isKeyWindow, nw.attachedSheet == nil, !w.app.paletteOpen,
              !w.calendarOpen, w.overlay == .none, w.splitPicker == nil else { return nil }
        // While this account's composer is open, triage waits until the list has the keys again.
        if w.app.composer?.accountId == w.model.id, !w.composerBlurred, !(nw.firstResponder is MailTable) { return nil }
        if nw.firstResponder is NSTextView { return nil }
        if nw.firstResponder is NSControl, !(nw.firstResponder is MailTable) { return nil }
        return w
    }

    /// The conversations the label or move picker was opened on, and the list it was opened in, kept while it is up.
    private(set) var pickerTargets: [String] = []
    private var pickerList: MailboxSelector?
    /// Names one showing of the picker, so a lookup started for an earlier one is dropped.
    private(set) var pickerToken = UUID()
    /// The conversations ⌘K acts on, taken when it opens, so a list change under it can't retarget a command.
    private var paletteTargets: [String]?
    /// The account ⌘K opened in.
    @ObservationIgnored private weak var paletteModel: AccountModel?
    /// The conversation focused as ⌘K opened.
    @ObservationIgnored private var paletteSelection: String?
    /// The open thread came from an alert, not the list behind it.
    private var alertReader = false
    /// The list an alert's thread opened over, until the first mailbox change after it.
    @ObservationIgnored private var alertList: MailboxSelector?

    /// A mailbox change to the list an alert's thread opened over, made before it opened (the window's first move to
    /// its split) but seen after: the reader stays. Once only.
    func keepsAlertReader(in list: MailboxSelector) -> Bool {
        defer { alertList = nil }
        return reading && alertReader && alertList == list
    }

    /// Called as ⌘K opens and closes.
    func paletteChanged(open: Bool) {
        paletteTargets = open ? targets : nil
        if open { paletteModel = model; paletteSelection = model.selection }
        if open { palettePicks = pickChanges }
        // What a quick action would answer in each, so a message arriving while ⌘K is up isn't answered unseen.
        paletteSources = open ? model.shownSourceIds(targets, reading: reading) : [:]
        // Not a row of a list being replaced: its preview may not be what the new list shows.
        paletteThread = open && selectionShown && !staleRows ? model.selection : nil
        // The message a reply would answer now, so a message arriving meanwhile can't change whom it goes to. A
        // selected message that can't be answered (a draft) leaves Reply and Forward with nothing to answer.
        // From the list, the message the row shows, which may not have loaded yet.
        paletteMessage = open && paletteThread != nil ? (reading ? model.replyTarget(displayedMessage)?.id : shownRow?.shownId) : nil
        paletteList = open ? model.selectedMailbox : nil
        paletteSource = open ? sourceMailbox() : nil
        paletteImages = open && reading && paletteThread != nil && !staleRows ? model.imageBlockedIds : []
    }
    private var paletteImages: [String] = []
    private var paletteSources: [String: String] = [:]
    /// The mailbox the list showed as ⌘K opened, which its Move to Inbox, Not Spam and Move take messages out of.
    private var paletteSource: String?
    private var paletteList: MailboxSelector?
    private var paletteThread: String?
    private var paletteMessage: String?

    /// A palette reply or forward, only to the thread and message shown when ⌘K opened.
    private func fromPalette(_ run: (String?) -> Void) {
        // In the account ⌘K opened in: an alert may have switched accounts since, and email ids are per account.
        guard paletteModel === model, app.current === model, model.selection == paletteThread, paletteThread != nil,
              let id = paletteMessage else { return }
        run(id)
    }

    /// The message the reading page shows as current: the one picked with ⇧N, P or a click, else the newest non-draft.
    var displayedMessage: String? {
        guard reading else { return nil }
        if let m = cursor.message, model.messages.contains(where: { $0.id == m && !$0.isDraft }) { return m }
        return model.messages.last { !$0.isDraft }?.id
    }

    /// The selected thread is one the user can see: open, or a row of the list.
    var selectionShown: Bool {
        guard let id = model.selection else { return false }
        // After sync took every pick away, the focused row isn't the user's choice yet.
        if !reading, picksDropped { return false }
        return reading || model.rows.contains { $0.id == id }
    }

    var place: KeyPlace { calendarOpen ? .calendar : reading && model.selection != nil ? .thread : .list }

    // MARK: Calendar

    /// The full calendar (`G C`) is the place shown instead of the mail.
    var calendarOpen = false { didSet { syncDayPanel() } }
    @ObservationIgnored private var calendarScreen: CalendarScreen?
    /// Made on first use, so its remembered state is read once per window.
    var calendar: CalendarScreen {
        if let calendarScreen { return calendarScreen }
        let login = owner
        let s = CalendarScreen(model: login)
        s.showThread = { [weak self] id in
            // A linked email ID belongs to the calendar's mailbox, even if the calendar
            // opened over a shared split. Never resolve it against the shared store.
            guard let self, app.current === model, owner === login else { return }
            if login === model { fromCalendar = id }
            else if !app.switchAccount(to: login.id) { return }
            calendarOpen = false
            login.showAlertThread(id)
        }
        calendarScreen = s
        return s
    }

    /// `B` in a thread: quick add over the mail, written from the thread (spec "Event from an email").
    func eventFromEmail() {
        guard model.hasCalendar, let t = model.threadForEvent() else { return }
        let checked = model.checkFound(t.found)
        calendar.openQuickAdd(from: EmailSource(found: checked.map(\.found), notes: checked.map { ($0.note, $0.free) }, guests: t.guests,
                                                messageId: t.messageId), title: t.title)
    }

    /// `⇧B` in the mail: a blank quick add over it.
    func newEventFromMail() {
        guard owner.hasCalendar else { return }
        calendar.openQuickAdd()
    }

    /// Quick add is open over the mail rather than the calendar.
    var mailQuickAdd: Bool { !calendarOpen && owner.hasCalendar && calendar.quickAdd != nil }

    /// `⌘↩` on an event from an email: it is added, and a reply opens saying so.
    func addAndReply() {
        let target = calendar.quickAdd?.source?.replyEmailId
        guard calendar.commitQuickAdd(openEditor: false), var d = model.replyDraft(messageId: target) else { return }
        d.body = "See you then.\n" + d.body
        model.save(d)
        app.edit(d, in: model)
    }

    /// The open thread came from Open Email in the calendar: `Esc` goes back there, the event still selected.
    /// Its thread id; moving to another thread ends it.
    var fromCalendar: String?

    /// `⌘J` in the mail: the current or next meeting with a link, as the menu bar item would join it.
    func joinNext() {
        let items = CalendarGrid.merge(owner.agenda, calendars: owner.calendars, hidden: owner.hiddenCalendars).map(\.item)
        guard let url = MeetingAgenda(items, now: Date()).joinTarget?.joinURL else { return }
        MeetingLink.open(url)
    }

    func openCalendar() {
        guard owner.hasCalendar else { return }
        if !calendarOpen { calendar.load() }
        calendarOpen = true
    }

    /// A click on an event in the day panel: the full calendar on that day, the event selected.
    func showInCalendar(_ item: CalendarItem) {
        openCalendar()
        guard calendarOpen else { return }
        calendar.showDay(item.start)
        calendar.selected = item.id
    }

    /// `Esc` in the calendar: one layer at a time, then back to the mail.
    func calendarEscape() {
        if calendar.escape() { return }
        calendarEscapeToMail()
    }

    func calendarEscapeToMail() {
        calendarOpen = false
        if reading { pageFocus += 1 } else { listFocus += 1 }
    }
    /// Bumped to give the open thread's page the keys again.
    var pageFocus = 0
    /// Esc moved the keys out of the open composer: they reach the mail until the composer's text is focused again.
    @ObservationIgnored var composerBlurred = false
    /// The floating composer's frame in the window's content, top-left origin.
    @ObservationIgnored var composerFrame = CGRect.null

    /// The keys are in one of the composer's own fields, not the search field or another text box.
    private func inComposer(_ w: NSWindow) -> Bool {
        guard app.composer?.accountId == model.id, let v = w.firstResponder as? NSView, let content = w.contentView else { return false }
        var r = v.convert(v.bounds, to: content)
        if !content.isFlipped { r.origin.y = content.bounds.height - r.maxY }
        return composerFrame.contains(CGPoint(x: r.midX, y: r.midY))
    }
    var findFocus = 0

    // MARK: Key router

    func install() {
        MacWindow.active = self
        if let act = MacWindow.pending {
            MacWindow.pending = nil
            DispatchQueue.main.async { act(self) }
        }
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            return self.handle(e) ? nil : e
        }
    }

    func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if MacWindow.active === self { MacWindow.active = nil }
    }

    /// True when the key was this window's.
    func handle(_ e: NSEvent) -> Bool {
        guard let w = e.window, w === window, w.attachedSheet == nil else { return false }
        let spec = KeyMap.spec(e)
        // Accounts cycle from anywhere in the window, even while typing in a search.
        if spec == "ctrl+tab" || spec == "ctrl+shift+tab" {
            cycleAccount(spec == "ctrl+tab" ? 1 : -1)
            return true
        }
        // ⌘↩ in a calendar panel saves, even from a text field, which otherwise keeps it from the button's shortcut.
        if mailQuickAdd, !app.paletteOpen, overlay == .none {
            if spec == "cmd+return" {
                if calendar.quickAdd?.source != nil { addAndReply() } else { calendar.commitQuickAdd(openEditor: false) }
                return true
            }
            // ⌘1…⌘9: a time found in the thread.
            if spec.hasPrefix("cmd+"), let n = Int(spec.dropFirst(4)), (1...9).contains(n), calendar.quickAdd?.source != nil {
                calendar.pickFound(n - 1)
                return true
            }
        }
        if calendarOpen, spec == "cmd+return", !app.paletteOpen, overlay == .none {
            if calendar.editor != nil { calendar.saveEditor(); return true }
            if calendar.quickAdd != nil { calendar.commitQuickAdd(openEditor: true); return true }
        }
        let editing = (w.firstResponder as? NSTextView)?.isEditable == true
        // Esc in the composer: an untouched draft closes immediately; a dirty draft passes Esc through to ComposerCard's
        // inline save/minimize/discard strip (where a second Esc saves and closes cleanly).
        if editing, spec == "escape", inComposer(w), !app.paletteOpen, overlay == .none {
            if app.composerSession?.untouched == true {
                app.composer = nil
                w.makeFirstResponder(nil)
                if place == .list { listFocus += 1 } else { pageFocus += 1 }
                return true
            }
            return false
        }
        if editing, inComposer(w) { composerBlurred = false }
        if editing || app.paletteOpen || overlay != .none || splitPicker != nil { return false }
        // A calendar panel (quick add, the editor, a question) takes its own keys.
        if calendarOpen, calendar.modalOpen { return false }
        if mailQuickAdd { return false }
        if spec == "escape", place == .list, panelShown, orderDestination != nil {
            orderDestination = nil
            return true
        }
        // A click on selectable text (subject, address, code) leaves a read-only text view
        // as first responder. Route printable shortcuts, but leave copy, selection,
        // navigation and deletion to AppKit. Escape still releases the text selection.
        if w.firstResponder is NSTextView {
            if spec == "escape" {
                w.makeFirstResponder(nil)
                if place == .list { listFocus += 1 }
                return true
            }
            guard e.modifierFlags.isDisjoint(with: [.command, .option, .control]),
                  let c = e.characters?.first, c.isLetter || c.isNumber || c.isPunctuation || c.isSymbol
            else { return false }
        }
        // A button or other control with the keys (the day panel's, say) keeps them; mail keys need the list or page.
        if w.firstResponder is NSControl, !(w.firstResponder is MailTable) { return false }
        // Delete inside a message (a form field the mail carries) is never Trash.
        if spec == "delete" || spec == "cmd+delete", Self.inWebView(w.firstResponder) { return false }
        // With an expanded composer open, its buttons keep Space, Return and Esc; keys reach the mail when minimized or from the list.
        if app.composer?.accountId == model.id, !app.composerMinimized, !composerBlurred, !(w.firstResponder is MailTable) { return false }
        var key = spec
        // A held G repeats; the repeat must not finish its own pair.
        if gPending, e.isARepeat { return true }
        if gPending {
            gPending = false
            gTask?.cancel()
            key = "g " + spec
        } else if spec == "g" {
            if !e.isARepeat { startG() }
            return true
        }
        guard let b = KeyMap.binding(for: key, in: place) else { return key.hasPrefix("g ") }
        if e.isARepeat, !b.repeats { return true }
        b.run(self, key)
        return true
    }

    /// `G` waits 1.5 s for its second key, as in the work app.
    private func startG() {
        gPending = true
        gTask?.cancel()
        gTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { self?.gPending = false }
        }
    }

    // MARK: Lists and lanes

    var tabs: [InboxTab] { app.inboxTabs(for: model) }

    func selected(_ tab: InboxTab) -> Bool {
        app.isSelected(tab, for: model, mailbox: model.selectedMailbox)
    }

    var selectedTab: InboxTab? { tabs.first { selected($0) } }

    private var sharedInboxTab: InboxTab? {
        let tabs = tabs
        return tabs.first { app.isSelected($0, for: model, mailbox: .role("inbox")) } ?? tabs.first {
            if case .stack(let pin) = $0 { return pin.shareID == model.id }
            return false
        }
    }

    var inboxName: String {
        guard model.record.isShared else { return "Inbox" }
        return sharedInboxTab?.name ?? model.record.name
    }

    func leavesMailbox(_ tab: InboxTab) -> Bool {
        if case .stack(let pin) = tab { return pin.shareID != model.id }
        return model.record.isShared
    }

    /// `focus`: also give the list the keys; false for a move the app makes on its own.
    func go(_ s: MailboxSelector, focus: Bool = true) {
        if focus { calendarOpen = false }
        let wasReading = reading
        reading = false
        if focus { clearPicks() } else if !picked.isEmpty || wasReading {
            // Picks or a reader dropped by a move the app made: list actions act on nothing until the user picks or
            // moves.
            picked = []
            picksDropped = true
        }
        if model.selectedMailbox != s { model.selectedMailbox = s }
        if focus { listFocus += 1 }
    }

    /// `Esc` in a search begun on the calendar: the inbox under it, and the calendar back on top.
    func closeSearchToCalendar() {
        searchFromCalendar = false
        goInbox(focus: false)
        openCalendar()
    }

    /// An event picked in search: the calendar on its day, the event selected; remembered for ranking.
    func openSearchEvent(_ item: CalendarItem) {
        Frecency.shared.record(Frecency.event(item.id, account: owner.id))
        searchFromCalendar = false
        goInbox(focus: false)
        showInCalendar(item)
    }

    /// Prefer the whole shared Inbox. If hidden, use its first visible split, then the login's first tab.
    func goInbox(focus: Bool = true) {
        let tab = model.record.isShared ? sharedInboxTab ?? tabs.first : tabs.first
        guard let tab else { return }
        if let box = app.routeInboxTab(tab, from: model) { go(box, focus: focus) }
    }

    func moveLane(_ delta: Int) {
        let tabs = tabs
        guard !tabs.isEmpty else { return }
        guard let i = tabs.firstIndex(where: { selected($0) }) else {
            return goTab(tabs[delta > 0 ? 0 : tabs.count - 1])
        }
        goTab(tabs[(i + delta + tabs.count) % tabs.count])
    }

    func goLane(index: Int) {
        let tabs = tabs
        guard tabs.indices.contains(index) else { return }
        goTab(tabs[index])
    }

    func goTab(_ tab: InboxTab) {
        if let mailbox = app.routeInboxTab(tab, from: model) { go(mailbox) }
    }

    func cycleAccount(_ delta: Int) {
        let all = app.loginModels
        guard app.current === model, all.count > 1, let i = all.firstIndex(where: { $0 === owner }) else { return }
        app.switchAccount(to: all[(i + delta + all.count) % all.count].id)
    }

    /// Find in conversation: the find bar over the open thread, focused. `findFocus` bumps focus to it.
    func openFind() {
        guard reading else { return openSearch() }
        if cursor.find == nil { cursor.find = "" }
        findFocus += 1
    }

    func findStep(_ delta: Int) {
        guard reading, cursor.find != nil else { return }
        cursor.send(.find(delta))
    }

    func closeFind() {
        cursor.find = nil
        cursor.found = nil
        pageFocus += 1
    }

    /// Search opened from the calendar (`/` there): events lead, mail follows, and `Esc` goes back to the calendar.
    var searchFromCalendar = false

    func openSearch() {
        searchFromCalendar = calendarOpen
        calendarOpen = false
        reading = false
        if !model.selectedMailbox.isSearch { model.selectedMailbox = .search("") }
        searchFocus += 1
    }

    /// `Esc`: out of the thread, then the selection, then search or another mailbox back to the inbox, then the beacon.
    func back() {
        if reading, let id = fromCalendar, id == model.selection {
            fromCalendar = nil
            reading = false
            openCalendar()
            return
        }
        if reading { reading = false; listFocus += 1; return }
        if !picked.isEmpty || picksDropped { clearPicks(); return }
        if model.selectedMailbox.isSearch, searchFromCalendar { closeSearchToCalendar(); return }
        if model.selectedMailbox.isSearch || !model.selectedMailbox.isLane { goInbox(); return }
        if model.beacon != nil { model.dismissBeacon() }
    }

    // MARK: Moving and opening

    func move(_ delta: Int) {
        picksDropped = false
        extending = false
        if model.selection == nil, let first = model.rows.first, delta > 0, abs(delta) == 1 {
            model.selection = first.id
        } else {
            model.moveSelection(delta)
        }
        // In a thread, the next one is marked read by MainView's selection watch.
    }

    func open(_ id: String, fromAlert: Bool = false) {
        guard !staleRows else { return }
        let handedOffTerm: String?
        if !fromAlert, model.selectedMailbox.isSearch {
            let trimmed = model.searchStatus.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { model.recordRecentSearch(trimmed) }
            handedOffTerm = model.searchTerms.first
        } else {
            handedOffTerm = nil
        }
        alertReader = fromAlert
        alertList = fromAlert ? model.selectedMailbox : nil
        extending = false
        if model.selection != id { model.selection = id }
        reading = true
        model.markSelectionRead()
        Frecency.shared.record(Frecency.thread(id, account: model.id))
        if let term = handedOffTerm, !term.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reading, self.model.selection == id else { return }
                self.cursor.find = term
                self.cursor.found = nil
                self.cursor.findOccurrence = 0
                self.cursor.findCounts = [:]
                self.cursor.send(.find(0))
            }
        }
    }

    /// `Return` in the list: acts on the beacon while one shows, else opens the focused thread.
    func openFocused() {
        guard !staleRows else { return }
        if model.selectedMailbox.isLane, let b = model.beacon, case .code(let code) = b.kind {
            Pasteboard.copy(code)
            model.markCodeUsed(b.emailId)
            model.dismissBeacon()
            return
        }
        if let id = model.selection, selectionShown { open(id) } else if let first = model.rows.first { model.selection = first.id }
    }

    /// `⌘⇧C`: the open message's code in a thread, the beacon's in the list.
    func copyCode() {
        if place == .thread {
            let m = cursor.message.flatMap { id in model.messages.first { $0.id == id } } ?? model.messages.last
            if let m, let code = m.signInCode() {
                Pasteboard.copy(code)
                model.markCodeUsed(m.id)
            }
            return
        }
        if model.selectedMailbox.isLane, let b = model.beacon, case .code(let code) = b.kind {
            Pasteboard.copy(code)
            model.markCodeUsed(b.emailId)
            model.dismissBeacon()
        }
    }

    // MARK: Picking

    /// The conversations an action applies to: those picked, in list order, else the focused one.
    var targets: [String] {
        if staleRows { return [] }
        if place == .list, !picked.isEmpty { return model.rows.map(\.id).filter(picked.contains) }
        if place == .list, picksDropped { return [] }
        // In the list, only a row it shows: an undo or sync can leave a selection that no row has.
        if place == .list, let id = model.selection, !model.rows.contains(where: { $0.id == id }) { return [] }
        return model.selection.map { [$0] } ?? []
    }

    /// A new search is still reading: the rows shown belong to the previous query, so nothing picks or acts on them.
    var staleRows: Bool { model.selectedMailbox.isSearch && model.searchStatus.searching }

    func togglePick() {
        extending = false
        guard !staleRows, let id = model.selection else { return }
        if picked.contains(id) { picked.remove(id) } else { picked.insert(id) }
        // A range starts at the last row picked; with nothing picked there is no range.
        anchor = picked.isEmpty ? nil : id
    }

    func extendPick(_ delta: Int) {
        guard !staleRows else { return }
        guard let id = model.selection else { return move(delta) }
        // A keyboard range starts where it is begun, so a later ⇧-click extends it from there.
        if !extending || anchor == nil { anchor = id }
        extending = true
        picked.insert(id)
        model.moveSelection(delta)
        if let next = model.selection { picked.insert(next) }
    }

    /// Drops picks whose rows have left the list, as sync or another device took them out.
    func reconcilePicks() {
        guard !picked.isEmpty else { return }
        let shown = Set(model.rows.map(\.id))
        if !picked.isSubset(of: shown) {
            picked.formIntersection(shown)
            if picked.isEmpty { picksDropped = true }
        }
        if let a = anchor, !shown.contains(a) { anchor = nil }
    }

    /// Every page of the list, so ⌘A and ⌘⇧A pick the whole mailbox rather than the rows loaded so far.
    private func loadAll() {
        guard !model.selectedMailbox.isSearch else { return }
        while model.hasMore {
            let n = model.rows.count
            model.loadMore()
            if model.rows.count == n { break }
        }
    }

    func pickFromHere() {
        extending = false
        guard !staleRows else { return }
        loadAll()
        let ids = model.rows.map(\.id)
        // From the focused row only: one sync just took away starts nothing, rather than the whole mailbox.
        guard let from = model.selection.flatMap({ ids.firstIndex(of: $0) }) else { return }
        picked = Set(ids[from...])
        // A later ⇧-click extends from where this selection starts, not an earlier pick.
        anchor = ids[from]
    }

    func pickAll() {
        extending = false
        guard !staleRows else { return }
        loadAll()
        picked = Set(model.rows.map(\.id))
        anchor = model.rows.first?.id
    }

    /// ⇧-click: everything from the anchor to `id`.
    func pickRange(to id: String) {
        extending = false
        guard !staleRows else { return }
        let ids = model.rows.map(\.id)
        guard let to = ids.firstIndex(of: id) else { return }
        let from = (anchor ?? model.selection).flatMap { ids.firstIndex(of: $0) } ?? to
        picked.formUnion(ids[min(from, to)...max(from, to)])
        model.selection = id
    }

    /// ⌘-click.
    func pickToggle(_ id: String) {
        extending = false
        guard !staleRows else { return }
        if picked.contains(id) { picked.remove(id) } else { picked.insert(id) }
        anchor = picked.isEmpty ? nil : id
        model.selection = id
    }

    // MARK: Triage

    /// A triage key on the picked conversations or the focused one. Spam in Spam is Not Spam.
    func act(_ action: RowAction, on given: [String]? = nil, shown: String? = nil, fromPalette: Bool = false) {
        let ids = given ?? targets
        // Captured by ⌘K from picks that sync has since changed: not what the user still chose.
        guard !ids.isEmpty, !fromPalette || given.map({ !picksChanged(since: $0) && !paletteStale }) ?? true else { return }
        // Spam in Spam is Not Spam, but not for a thread an alert opened over that list.
        let action = reading && alertReader ? action : model.swiped(action)
        guard model.offers(action) else { return }
        if ids.count == 1, ids.first == model.selection, given == nil, picked.isEmpty {
            switch action {
            case .done: model.archiveSelection()
            case .trash: model.trashSelection()
            case .spam: model.spamSelection()
            case .notSpam: model.notSpamSelection()
            case .star: model.toggleStar()
            case .read: model.toggleUnread()
            default: model.run(action, on: ids, shown: shown)
            }
        } else {
            model.run(action, on: ids, shown: shown)
        }
        picked = []
        // The last thread of the list left: back to the empty list.
        if reading, model.selection == nil { reading = false; listFocus += 1 }
    }

    /// Picks captured as `ids` (by ⌘K or a picker) that sync has since taken some or all of away. Ids captured from
    /// the focused row, with nothing picked, never change.
    func picksChanged(since ids: [String]) -> Bool {
        picksDropped || (!picked.isEmpty && Set(ids) != picked)
    }

    /// The picks changed since ⌘K opened, even to none: its captured targets are no longer what the user chose.
    private var paletteStale: Bool { palettePicks != pickChanges }

    /// `⇧E`: Clear All in a split, Move to Inbox elsewhere.
    func shiftE() {
        if model.selectedMailbox.isLane, place == .list, picked.isEmpty, !picksDropped {
            // Only a bulk split clears at once; in Important or Reply the key does nothing.
            if model.clears() { model.clearList() }
            return
        }
        let ids = targets
        guard !ids.isEmpty, model.offers(.inbox) else { return }
        model.run(.inbox, on: ids)
        picked = []
        if reading, model.selection == nil { reading = false; listFocus += 1 }
        else if !reading { listFocus += 1 }
    }

    /// The mailbox a move from this list takes messages out of, by id, so a role moving to another mailbox meanwhile
    /// can't change it: the list's own, or for a split, Starred or a search the inbox there is now.
    private func sourceMailbox() -> String? {
        // A thread an alert opened came from no list: the one behind it is not where its messages are.
        if reading, alertReader { return nil }
        return switch model.selectedMailbox {
        case .role: model.shownMailboxId
        case .id(let id): id
        default: model.mailboxes.first { $0.role == "inbox" }?.id
        }
    }

    /// `source`: the list's mailbox as ⌘K captured it when it opened.
    func openPicker(_ kind: MailboxPicker.Kind, on given: [String]? = nil, source: String? = nil, fromPalette: Bool = false) {
        let from = source ?? sourceMailbox()
        // A move needs the mailbox it takes messages out of, by id, as it opens: never one resolved later.
        if kind == .move, from == nil { return }
        if fromPalette, let given, picksChanged(since: given) || paletteStale { return }
        pickerFromPicks = !picked.isEmpty
        pickerPicks = pickChanges
        pickerTargets = kind == .go ? [] : (given ?? targets)
        pickerList = from.map { .id($0) } ?? model.selectedMailbox
        pickerToken = UUID()
        if kind != .go, pickerTargets.isEmpty { return }
        overlay = .picker(kind)
    }

    /// M never falls back to the cursor if sync removes a picked conversation.
    func openSplitPicker(on given: [String]? = nil) {
        let ids = given ?? targets
        guard app.current === model, !calendarOpen, !ids.isEmpty, !staleRows,
              given == nil || (!paletteStale && !picksChanged(since: ids)) else { return }
        let moves = Commands.splitMoves(model, targets: ids) { [weak self, revision = pickChanges] in
            guard let self, app.current === model, !calendarOpen, !staleRows, revision == pickChanges,
                  !picksChanged(since: ids), targets == ids else { return false }
            picked.removeAll()
            if !reading { listFocus += 1 }
            return true
        }
        guard !moves.isEmpty else { model.show(notice: "No available splits for this selection"); return }
        splitPicker = SplitPicker(prompt: ids.count == 1 ? "Move to Split" : "Move \(ids.count) conversations to split", moves: moves)
    }

    /// `H`: the snooze picker for the threads acted on, captured as it opens.
    func openSnooze(on given: [String]? = nil) {
        guard model.canSnooze else { return }
        pickerTargets = model.snoozable(given ?? targets)
        pickerPicks = pickChanges
        pickerFromPicks = !picked.isEmpty
        if pickerTargets.isEmpty { return }
        overlay = .snooze
    }

    func snooze(until: Date) {
        overlay = .none
        if pickerPicks != pickChanges || (pickerFromPicks && picksChanged(since: pickerTargets)) { return }
        model.snooze(pickerTargets, until: until)
        picked = []
        if reading, model.selection == nil { reading = false; listFocus += 1 }
        else if !reading { listFocus += 1 }
    }

    func pick(_ kind: MailboxPicker.Kind, choice: MailboxPicker.Choice, on: Bool) {
        switch choice {
        case .snoozed:
            overlay = .none
            go(.role("snoozed"))
        case .scheduled:
            overlay = .none
            scheduledSheetOpen = true
        case .mailbox(let mailbox):
            pick(kind, mailbox: mailbox, on: on)
        }
    }

    func pick(_ kind: MailboxPicker.Kind, mailbox: MailboxInfo, on: Bool) {
        overlay = .none
        // Opened on picks that sync has since taken away: the user's choice is gone, so nothing is filed.
        if kind != .go, pickerPicks != pickChanges || (pickerFromPicks && picksChanged(since: pickerTargets)) { return }
        switch kind {
        // A role mailbox opens by its role, so Done, Spam and the rest know where they are.
        case .go:
            if mailbox.role == "inbox" { goInbox() }
            else { go(mailbox.role.map { .role($0) } ?? .id(mailbox.id)) }
        case .label:
            model.label(pickerTargets, mailboxId: mailbox.id, on: on)
            picked = []
            if !reading { listFocus += 1 }
        case .move:
            model.move(pickerTargets, to: mailbox.id, from: pickerList)
            picked = []
            if reading, model.selection == nil { reading = false; listFocus += 1 }
            else if !reading { listFocus += 1 }
        }
    }

    /// Prints the currently open conversation using a clean temporary WebView print operation.
    @ObservationIgnored private var printHolder: PrintRunner?

    func printCurrentThread() {
        guard reading, !model.messages.isEmpty, let win = window else { return }
        let subject = model.messages.first?.subject ?? "(no subject)"
        func escape(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        var chunks: [String] = [
            "<!doctype html><html><head><meta charset='utf-8'><style>",
            "body{font-family:-apple-system,sans-serif;color:#111;margin:24px;line-height:1.45;font-size:13px}",
            "h1{font-size:18px;margin:0 0 16px 0;padding-bottom:8px;border-bottom:1px solid #ddd}",
            ".msg{margin-bottom:20px;padding-bottom:16px;border-bottom:1px solid #e5e5e5;page-break-inside:avoid}",
            ".meta{color:#555;font-size:12px;margin-bottom:8px}",
            "pre{white-space:pre-wrap;font-family:-apple-system,sans-serif;margin:0}",
            "</style></head><body>",
            "<h1>\(escape(subject))</h1>",
        ]
        for m in model.messages {
            let from = m.from.map { addr in addr.name.map { "\($0) <\(addr.email)>" } ?? addr.email }.joined(separator: ", ")
            let to = m.to.map(\.email).joined(separator: ", ")
            let date = m.receivedAt.formatted(date: .abbreviated, time: .shortened)
            let bodyText = model.bodies[m.id]?.text ?? m.preview
            chunks.append("<div class='msg'><div class='meta'><strong>\(escape(from))</strong> &middot; \(escape(date))")
            if !to.isEmpty { chunks.append("<br>To: \(escape(to))") }
            chunks.append("</div><pre>\(escape(bodyText))</pre></div>")
        }
        chunks.append("</body></html>")
        let html = chunks.joined()
        let runner = PrintRunner(html: html, window: win) { [weak self] in
            self?.printHolder = nil
        }
        printHolder = runner
        runner.start()
    }

    @MainActor private final class PrintRunner: NSObject, WKNavigationDelegate {
        private let webView: WKWebView
        private let html: String
        private weak var window: NSWindow?
        private let onFinish: () -> Void

        init(html: String, window: NSWindow, onFinish: @escaping () -> Void) {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.defaultWebpagePreferences.allowsContentJavaScript = false
            self.webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 612, height: 792), configuration: config)
            self.html = html
            self.window = window
            self.onFinish = onFinish
            super.init()
            self.webView.navigationDelegate = self
        }

        func start() {
            webView.loadHTMLString(html, baseURL: nil)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let window else { onFinish(); return }
            let info = NSPrintInfo.shared.copy() as? NSPrintInfo ?? NSPrintInfo.shared
            info.horizontalPagination = .fit
            info.verticalPagination = .automatic
            let op = webView.printOperation(with: info)
            op.showsPrintPanel = true
            op.showsProgressPanel = true
            op.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
            onFinish()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onFinish()
        }
    }

    // MARK: Writing

    /// Reply and Reply All answer the message selected in the open thread (`⇧N`/`P`), else the newest. Keys, ⌘K and
    /// the menu bar all come here.
    func reply(all: Bool, message given: String?? = nil) {
        guard selectionShown, !staleRows else { return }
        // From the list, the message the row shows: the open thread's loaded messages may still end with an older one.
        let message = given ?? (reading ? displayedMessage : shownRow?.shownId)
        guard let message else { return }
        // Reserve the pending write before `open(id)` flips `reading`, so `threadPage` doesn't steal focus from the reply.
        let token = UUID()
        pendingWrite = token
        if !reading, let id = model.selection { open(id) }
        whenLoaded(message, token: token) { [weak self] in self?.app.compose(reply: true, all: all, messageId: message) }
    }

    /// The selected row as the list shows it.
    private var shownRow: ThreadSummary? { model.selection.flatMap { id in model.rows.first { $0.id == id } } }

    /// Runs once the open thread has loaded `message`, for a Reply or Forward started from the list before it has; a
    /// selection that moves on meanwhile, or a message that never loads, runs nothing.
    private func whenLoaded(_ message: String, token: UUID = UUID(), _ run: @escaping () -> Void) {
        let thread = model.selection, account = model, composer = app.requestComposer()
        pendingWrite = token
        if model.messages.contains(where: { $0.id == message }) {
            pendingWrite = nil
            return run()
        }
        Task { @MainActor [weak self] in
            defer { if self?.pendingWrite == token { self?.pendingWrite = nil } }
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(50))
                // Only in the account it was started in (another's thread may use the same email id), while the reader
                // it opened is still up, and while no other reply, forward or draft has started since.
                guard let self, model === account, app.current === account, model.selection == thread, reading,
                      pendingWrite == token, app.composerRequests == composer else { return }
                if model.messages.contains(where: { $0.id == message }) {
                    pendingWrite = nil
                    return run()
                }
            }
        }
    }

    func forward(message given: String?? = nil) {
        guard selectionShown, !staleRows else { return }
        let message = given ?? (reading ? displayedMessage : shownRow?.shownId)
        guard let message else { return }
        if !reading, let id = model.selection { open(id) }
        let thread = model.selection, account = model
        whenLoaded(message) { [weak self] in
            // Its files may still be fetched: the card opens only over the reader it was asked from.
            self?.app.forward(messageId: message) { [weak self] in
                guard let self else { return false }
                return reading && model === account && model.selection == thread
            }
        }
    }

    // MARK: ⌘K

    /// The palette's commands: the shared table, with its triage acting on the picked conversations, plus the Mac's
    /// own keys that the shared table doesn't list.
    func paletteCommands() -> [Command] {
        let ids = paletteTargets ?? targets
        let n = ids.count
        let many = n > 1 ? " \(n) Conversations" : ""
        var shared = Commands.all(app, model, targets: ids) { [weak self] in
            guard let self, app.current === model, !picksChanged(since: ids), !paletteStale else { return false }
            self.picked.removeAll()
            return true
        }
        let overrides: [String: (String, RowAction, [String])] = [
            "done": ("Done\(many)", .done, ["archive"]), "star": ("Star\(many)", .star, ["flag", "unstar"]),
            "read": ("Mark Read or Unread\(many)", .read, ["seen"]), "trash": ("Trash\(many)", .trash, ["delete", "bin"]),
            "spam": ("Mark\(many) as Spam", .spam, ["junk"]), "notspam": ("Not Spam\(many)", .notSpam, ["junk"]),
            "notdone": ("Move\(many) to Inbox", .inbox, ["unarchive", "not done"]),
        ]
        shared = shared.map { c in
            switch c.id {
            case "reply": return Command(c.id, c.title, keys: c.keys, icon: c.icon, enabled: c.enabled && paletteMessage != nil) { [weak self] in
                self?.fromPalette { m in self?.reply(all: false, message: m) }
            }
            case "clear":
                let list = paletteList ?? model.selectedMailbox
                return Command(c.id, c.title, keys: c.keys, icon: c.icon, enabled: c.enabled && model.selectedMailbox == list && !picksDropped && !(reading && alertReader)) { [weak self] in
                    // Never under a thread an alert opened: the split behind it is not what the user is looking at.
                    guard let self, app.current === model, model.selectedMailbox == list, !picksDropped, !paletteStale,
                          !(reading && alertReader) else { return }
                    model.clearList()
                }
            case "search": return Command(c.id, c.title, keys: c.keys, icon: c.icon) { [weak self] in self?.openSearch() }
            case "go.inbox": return Command(c.id, c.title, keys: c.keys, icon: c.icon) { [weak self] in self?.goInbox() }
            case "go.snoozed": return Command(c.id, c.title, keys: c.keys, icon: c.icon, enabled: c.enabled, keywords: c.keywords) { [weak self] in
                self?.go(.role("snoozed"))
            }
            case "remind":
                let snoozableIds = model.snoozable(ids)
                return Command(c.id, n > 1 ? "Snooze\(many)…" : "Snooze…", keys: "H", icon: "clock",
                               enabled: model.canSnooze && !snoozableIds.isEmpty,
                               keywords: ["snooze", "later", "remind", "defer"]) { [weak self] in
                    self?.openSnooze(on: ids)
                }
            // Today and Recent opens are the side panel's tabs: leave the calendar or a thread to show them.
            case "calendar":
                return Command(c.id, todayVisible ? "Hide Today" : "Show Today", keys: c.keys, icon: c.icon, enabled: owner.hasCalendar,
                               keywords: ["day panel", "agenda", "side panel"]) { [weak self] in self?.toggleToday() }
            case "opens":
                return Command(c.id, opensVisible ? "Hide Recent Opens" : "Recent Opens", keys: c.keys, icon: c.icon, enabled: c.enabled,
                               keywords: ["tracking", "read status", "send tracking", "side panel"]) { [weak self] in self?.toggleOpens() }
            case "forward": return Command(c.id, c.title, keys: c.keys, icon: c.icon, enabled: c.enabled && paletteMessage != nil) { [weak self] in
                self?.fromPalette { m in self?.forward(message: m) }
            }
            case "images":
                let ids = paletteImages
                return Command(c.id, c.title, keys: c.keys, icon: c.icon, enabled: !ids.isEmpty) { [weak self] in
                    self?.model.loadImages(ids)
                }
            default: break
            }
            if c.id.hasPrefix("quick."), let q = model.quickActions.first(where: { "quick.\($0.id)" == c.id }) {
                // One reviewed at a time: a quick action that opens the composer runs on one conversation.
                return Command(c.id, c.title, keys: c.keys, icon: c.icon, enabled: q.review ? n == 1 : n > 0) { [weak self] in
                    // In the account ⌘K was opened in: an alert may have switched accounts since.
                    guard let self, app.current === model, model.selection == paletteSelection, !picksChanged(since: ids),
                          !paletteStale else { return }
                    picked = []
                    app.run(q, on: ids, in: model, expected: paletteTargets == nil ? nil : paletteSources)
                }
            }
            guard let (title, action, words) = overrides[c.id] else { return c }
            return Command(c.id, title, keys: c.keys, icon: c.icon, enabled: n > 0 && model.offers(action),
                           keywords: words) { [weak self, source = paletteSource] in self?.act(action, on: ids, shown: source, fromPalette: true) }
        }.filter { $0.id != "next" && $0.id != "previous" }
        let snoozableIds = model.snoozable(ids)
        let hasCode: Bool = {
            if place == .thread {
                let m = cursor.message.flatMap { id in model.messages.first { $0.id == id } } ?? model.messages.last
                return m?.signInCode() != nil
            }
            if model.selectedMailbox.isLane, let b = model.beacon, case .code = b.kind { return true }
            return false
        }()
        let unsubMessage = reading ? model.messages.last(where: { !$0.unsubscribed && Unsubscribe(header: $0.listUnsubscribe) != nil }) : nil
        let inviteAnswerable = reading && model.shownInvitation?.answerable == true
        var extra: [Command] = [
            Command("mac.label", n > 1 ? "Label\(many)…" : "Label…", keys: "L", icon: "tag", enabled: n > 0 && !userMailboxes.isEmpty,
                    keywords: ["tag", "folder"]) { [weak self] in self?.openPicker(.label, on: ids, fromPalette: true) },
            // Only with the source mailbox captured as ⌘K opened, never one resolved later.
            Command("mac.move", n > 1 ? "Move\(many)…" : "Move…", keys: "V", icon: "folder",
                    enabled: n > 0 && paletteSource != nil && !MailboxPicker.moveTargets(model).isEmpty,
                    keywords: ["folder", "file"]) { [weak self, source = paletteSource] in self?.openPicker(.move, on: ids, source: source, fromPalette: true) },
            Command("mac.split", "Move to Split…", keys: "M", icon: "tray.and.arrow.down",
                    enabled: !calendarOpen && shared.contains { $0.id.hasPrefix("teach.") },
                    keywords: ["reassign", "lane", "sort"]) { [weak self] in self?.openSplitPicker(on: ids) },
            Command("mac.goto", "Go to Mailbox or Label…", keys: "G L", icon: "folder", keywords: ["folder", "label"]) { [weak self] in
                self?.openPicker(.go)
            },
            Command("mac.scheduled", "Scheduled Sends", icon: "calendar.badge.clock", enabled: !model.scheduledSends.isEmpty,
                    keywords: ["schedule", "send later", "outbox"]) { [weak self] in
                self?.scheduledSheetOpen = true
            },
            Command("mac.replyall", "Reply All", keys: "↩", icon: "arrowshape.turn.up.left.2", enabled: paletteMessage != nil,
                    keywords: ["everyone"]) { [weak self] in self?.fromPalette { m in self?.reply(all: true, message: m) } },
            Command("mac.find", "Find in Conversation", keys: "⌘F", icon: "magnifyingglass", enabled: reading,
                    keywords: ["search", "text"]) { [weak self] in self?.openFind() },
            Command("mac.print", "Print Conversation…", keys: "⌘P", icon: "printer", enabled: reading && !model.messages.isEmpty,
                    keywords: ["print", "pdf"]) { [weak self] in self?.printCurrentThread() },
            Command("mac.copycode", "Copy Sign-in Code", keys: "⌘⇧C", icon: "doc.on.doc", enabled: hasCode,
                    keywords: ["otp", "2fa", "verification"]) { [weak self] in self?.copyCode() },
            Command("mac.unsubscribe", "Unsubscribe", icon: "envelope.badge.shield.half.filled", enabled: unsubMessage != nil,
                    keywords: ["newsletter", "mailing list"]) { [weak self, msg = unsubMessage] in
                guard let self, let msg else { return }
                Task {
                    let result = await self.model.context.unsubscribe(emailId: msg.id)
                    if result == .accepted { self.model.show(notice: "Unsubscribed") }
                    else if let u = Unsubscribe(header: msg.listUnsubscribe), let web = u.web { NSWorkspace.shared.open(web) }
                    else { self.model.show(notice: "Check sender instructions in the message") }
                }
            },
            Command("mac.eventFromEmail", "Event from Email", keys: "B", icon: "calendar.badge.plus",
                    enabled: reading && model.hasCalendar, keywords: ["schedule", "meeting", "calendar"]) { [weak self] in
                self?.eventFromEmail()
            },
            Command("mac.newEvent", "New Event", keys: "⇧B", icon: "calendar.badge.plus",
                    enabled: owner.hasCalendar, keywords: ["quick add", "create", "meeting"]) { [weak self] in
                self?.newEventFromMail()
            },
            Command("mac.joinNext", "Join Next Meeting", keys: "⌘J", icon: "video",
                    enabled: owner.hasCalendar, keywords: ["zoom", "meet", "teams", "webex", "call"]) { [weak self] in
                self?.joinNext()
            },
            Command("mac.rsvp.yes", "RSVP Yes", keys: "⌥Y", icon: "checkmark.circle", enabled: inviteAnswerable,
                    keywords: ["accept", "invitation", "calendar"]) { [weak self] in self?.model.answerInvitation("ACCEPTED") },
            Command("mac.rsvp.maybe", "RSVP Maybe", keys: "⌥M", icon: "questionmark.circle", enabled: inviteAnswerable,
                    keywords: ["tentative", "invitation", "calendar"]) { [weak self] in self?.model.answerInvitation("TENTATIVE") },
            Command("mac.rsvp.no", "RSVP No", keys: "⌥N", icon: "xmark.circle", enabled: inviteAnswerable,
                    keywords: ["decline", "invitation", "calendar"]) { [weak self] in self?.model.answerInvitation("DECLINED") },
            Command("mac.selectall", "Select All", keys: "⌘⇧A", icon: "checklist", enabled: place == .list && !model.rows.isEmpty && !staleRows) { [weak self] in
                self?.pickAll()
            },
            Command("mac.panel", panelShown ? "Hide Side Panel" : "Show Side Panel", keys: "I", icon: "sidebar.right",
                    enabled: !calendarOpen, keywords: ["opens", "contact", "today", "sidebar", "info"]) { [weak self] in self?.togglePanel() },
            Command("mac.help", "Keyboard Shortcuts", keys: "?", icon: "keyboard", keywords: ["help", "keys"]) { [weak self] in
                self?.overlay = .help
            },
            Command("mac.nextaccount", "Next Account", keys: "⌃Tab", icon: "person.2", enabled: app.loginModels.count > 1,
                    keywords: ["switch"]) { [weak self] in self?.cycleAccount(1) },
            Command("mac.settings", "Settings", keys: "⌘,", icon: "gearshape", keywords: ["preferences", "lanes", "splits", "access", "routing"]) { [weak self] in
                self?.openSettings()
            },
        ]
        if !shared.contains(where: { $0.id == "remind" }) {
            extra.insert(Command("mac.snooze", n > 1 ? "Snooze\(many)…" : "Snooze…", keys: "H", icon: "clock",
                                 enabled: model.canSnooze && !snoozableIds.isEmpty,
                                 keywords: ["later", "remind", "defer"]) { [weak self] in self?.openSnooze(on: ids) }, at: 0)
        }
        // The calendar: Go to Calendar from anywhere, and its keys while it is open.
        let calendarCommands: [Command] = !owner.hasCalendar ? [] : [
            Command("mac.calendar", "Calendar", keys: "G C", icon: "calendar", keywords: ["week", "events", "schedule"]) { [weak self] in self?.openCalendar() },
        ] + (!calendarOpen ? [] : KeyMap.bindings.filter { $0.scope == .calendar }.map { b in
            Command("mac.calendar.\(b.title)", b.title, keys: b.keys, icon: "calendar", keywords: b.keywords) { [weak self] in
                guard let self else { return }
                b.run(self, b.match.first ?? "")
            }
        })
        return calendarOpen ? calendarCommands + shared + extra : shared + extra + calendarCommands
    }

    /// ⌘K rows for the calendar from the typed line (spec "Command menu and search"): a date to go to, an event to
    /// make, that day's free time, and the events found.
    func paletteLookup(_ text: String, now: Date = Date()) -> (top: [Command], bottom: [Command]) {
        guard let l = owner.calendarLookup(text, now: now) else { return ([], []) }
        var top: [Command] = [], bottom: [Command] = []
        let fmt = { (d: Date) in d.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) }
        if let d = l.day {
            let name = fmt(d)
            top.append(Command("cal.go", name, keys: "↩", icon: "calendar", section: "Go to", detail: l.daySummary) { [weak self] in
                self?.openCalendar()
                self?.calendar.goTo(d)
            })
            let agendaEnd = Calendar.current.date(byAdding: .day, value: 14, to: Calendar.current.startOfDay(for: now))!
            if !calendarOpen, d < agendaEnd, d >= Calendar.current.startOfDay(for: now) {
                top.append(Command("cal.panel", "Show \(name) beside the mail", icon: "sidebar.right", section: "Go to") { [weak self] in
                    self?.model.sidePanel = nil
                    self?.owner.dayPanel = true
                    self?.owner.agendaFocus = d
                    self?.owner.dayPanelAsked += 1
                })
            }
            let week = CalendarSpan.showing(d, days: 7, calendar: .current)
            top.append(Command("cal.week", "Week of \(week.start.formatted(.dateTime.month(.abbreviated).day())) – \(Calendar.current.date(byAdding: .day, value: 6, to: week.start)!.formatted(.dateTime.day()))",
                               icon: "calendar.day.timeline.left", section: "Go to") { [weak self] in
                self?.openCalendar()
                self?.calendar.showWeek(d)
            })
            let words = EmailTimes.phrase(d).components(separatedBy: " ").prefix(2).joined(separator: " ")
            let begin: @MainActor () -> Void = { [weak self] in self?.calendar.openQuickAdd(words + " ") }
            top.append(Command("cal.new.day", "New event on \(name)", icon: "plus", section: "Create", detail: "keep typing a title and time",
                               tab: begin, run: begin))
            if !l.free.isEmpty {
                let f = DateIntervalFormatter()
                f.dateStyle = .none
                f.timeStyle = .short
                for (i, g) in l.free.enumerated() {
                    top.append(Command("cal.free.\(i)", f.string(from: g.start, to: g.end), icon: "circle", section: "Free on \(name)", detail: g.note) { [weak self] in
                        self?.calendar.openQuickAdd(EmailTimes.phrase(g.start) + " ")
                    })
                }
            }
        }
        if let r = l.create, let start = r.start {
            let when = start.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            let line = text
            let open: @MainActor () -> Void = { [weak self] in self?.calendar.openQuickAdd(line) }
            top.append(Command("cal.new.line", "New event: \(r.title), \(when)", keys: "↩", icon: "plus", section: "Create", tab: open) { [weak self] in
                guard let self else { return }
                // A name that matches more than one person asks first, in quick add.
                if r.guests.contains(where: \.isAmbiguous) { return open() }
                guard let f = EventFields(r), let target = owner.quickAddCalendar(named: r.calendar) else { return open() }
                Task { [owner = self.owner] in _ = await owner.addEvent(f, calendar: target.href) }
            })
        }
        for (i, e) in l.events.enumerated() {
            let when = e.allDay ? fmt(e.start) : fmt(e.start) + " · " + e.start.formatted(date: .omitted, time: .shortened)
            bottom.append(Command("cal.event.\(i)", e.shownTitle, icon: "calendar", section: "Events", detail: when) { [weak self] in
                guard let self else { return }
                openCalendar()
                calendar.goTo(e.start)
                calendar.selected = e.id
            })
        }
        return (top, bottom)
    }

    /// Mailboxes that are labels: no role, so not Inbox, Sent and the like.
    var userMailboxes: [MailboxInfo] { model.mailboxes.filter { $0.role == nil } }
}
