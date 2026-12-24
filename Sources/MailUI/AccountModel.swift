import Foundation
import CryptoKit
import MailCore
import Observation

/// Device-local preference for `HOLDFOR` delayed send (Undo Send window in seconds).
public enum SendDelaySettings {
    public static let key = "courier.undoSendSeconds"
    public static let choices = [0, 5, 10, 20, 30]

    public static var current: Int {
        get {
            guard UserDefaults.standard.object(forKey: key) != nil else { return 10 }
            let value = UserDefaults.standard.integer(forKey: key)
            return choices.contains(value) ? value : 10
        }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    public static func label(_ seconds: Int) -> String {
        seconds == 0 ? "Off" : "\(seconds)s"
    }
}

/// The view state of one account. It reads only the local store; the account's context changes the
/// store and names what changed, and this model patches exactly those rows (design.md "Architecture").
@MainActor @Observable
public final class AccountModel: Identifiable {
    public nonisolated let id: String
    public internal(set) var record: AccountRecord
    public private(set) var access: MailboxAccess
    public internal(set) var splitRevision = 0
    public private(set) var activity: [SharedActivity] = []
    public private(set) var collaboration: [String: CollaborationThread] = [:]
    public private(set) var collaborationMembers: [String] = []
    private var collaborationTask: Task<Void, Never>?
    public let context: AccountContext

    public private(set) var status: SyncStatus = .idle
    /// Since when the server has been out of reach: set by a sync that could not reach it, cleared by one that did.
    /// The retries in between keep it, so the account doesn't look back online while it is not.
    public private(set) var unreachableSince: Date?
    /// When a sync last brought the account up to date, this launch or an earlier one.
    public private(set) var lastUpdated: Date?
    /// Messages of the open thread whose text could not be downloaded: the server was out of reach.
    public private(set) var unfetched: Set<String> = []
    public private(set) var mailboxes: [MailboxInfo] = []
    public var selectedMailbox: MailboxSelector = .role("inbox") { didSet { reloadList() } }
    public internal(set) var rows: [ThreadSummary] = [] {
        didSet {
            rowsVersion &+= 1
            reloadCollaboration()
        }
    }
    /// Bumped on every change to `rows`, a star or a new message in a thread included, for views that recount.
    public private(set) var rowsVersion = 0
    public var selection: String? {
        didSet {
            if selection != pinned { pinned = nil }
            openSelection()
        }
    }
    /// A thread opened from outside the list, such as from an alert: it stays selected while the list doesn't show
    /// it (it can come before the sync that brings it, or be in another lane) until something else is selected.
    public private(set) var pinned: String?
    /// Counts alerts opened, including again for the same thread, so a window can open each in its reader.
    public private(set) var alertOpens = 0
    /// The thread an alert opened, until a window takes it: one not on screen yet takes it as it appears.
    public private(set) var pendingAlert: String?
    public func takeAlert() -> String? {
        defer { pendingAlert = nil }
        return pendingAlert
    }
    public private(set) var messages: [MessageSummary] = []
    /// Bodies of the open thread only, decoded off the main actor. Replaced when another thread opens.
    public private(set) var bodies: [String: MessageBody] = [:]
    /// False once the list holds the mailbox's oldest thread.
    public internal(set) var hasMore = false
    /// A short confirmation, such as a send the server accepted. Cleared after a few seconds.
    public private(set) var notice: String?
    /// Drafts the user can open: not discarded, and not waiting to send or out for sending.
    public private(set) var drafts: [Draft] = []
    /// Server draft email ids that are already discarded locally or out for sending, so the UI won't reopen them.
    public private(set) var unavailableServerDraftIds: Set<String> = []
    public private(set) var sends: [SendIntent] = []
    /// Keep a draft out of the editor during upload, before the store has a submission for it.
    private var submitting: Set<String> = []
    /// Only the latest Send press owns the toast, even if an older server response arrives later.
    private var latestSend: String?
    public private(set) var undoSend: PendingUndoSend?
    public var sendingFromComposer: Bool { latestSend.map(submitting.contains) == true && undoSend == nil }
    var sendProblem: String?
    var sendIssues: [SendIntent] {
        sends.filter { $0.state != .sending && $0.state != .submitted && !submitting.contains($0.draftId) }
    }
    func isSending(_ id: String) -> Bool {
        submitting.contains(id) || sends.contains { $0.draftId == id && $0.state != .failed }
    }
    /// The subject of every draft in `work.sqlite`, including those out for sending, by draft id.
    public private(set) var draftSubjects: [String: String] = [:]
    /// Sends held for review after a restore (`SendState.held`) that the user has not resolved yet.
    public var heldAfterRestore: Int { sends.count(where: { $0.state == .held }) }
    public var lastError: String?
    /// A delayed (`HOLDFOR`) send that can still be canceled before the server releases it.
    public struct PendingUndoSend: Identifiable, Equatable, Sendable {
        public let id: String
        public let submissionId: String
        public let emailId: String
        public let draft: Draft
    }

    /// The server learns from corrections (Move to a lane, sender suggestions): it advertises triage.
    public internal(set) var learnsTriage = false
    /// Latest daily MarketingDigest from the server, shown at the top of the Marketing split.
    public internal(set) var marketingDigest: MarketingDigest?
    /// True while `MarketingDigest/generate` is running.
    public internal(set) var loadingDigest = false
    /// Configured rollup collections for the currently selected split (e.g. GitHub CI runs, GitHub Comments,
    /// or custom rollups on Commerce / any other split).
    public private(set) var rollups: [RollupGroup] = []
    /// Order membership never follows the generic rollups' "Show in List" or disclosure settings.
    public private(set) var orders: [OrderRollup] = [] { didSet { ordersVersion &+= 1 } }
    public private(set) var ordersVersion = 0
    public var ordersExpanded = true
    private var orderLane: String?
    private var excludingOrders = false
    /// Split IDs where the user toggled "Show in list" to display rolled-up threads inline in the main list.
    public var expandedRollupLanes: Set<String> = [] { didSet { if case .lane = selectedMailbox { reloadList() } } }
    /// Whether the currently selected split is showing its rolled-up threads inline in the main list.
    public var showRolledUpInCurrentLane: Bool {
        get { if case .lane(let id) = selectedMailbox { return expandedRollupLanes.contains(id) }; return false }
        set {
            guard case .lane(let id) = selectedMailbox else { return }
            if newValue { expandedRollupLanes.insert(id) } else { expandedRollupLanes.remove(id) }
        }
    }
    public var devRollups: [DevRollupGroup] { rollups }
    public var showRolledUpDev: Bool {
        get { expandedRollupLanes.contains("dev") }
        set { if newValue { expandedRollupLanes.insert("dev") } else { expandedRollupLanes.remove("dev") } }
    }
    /// Delay in seconds requested on interactive sends when the server supports `FUTURERELEASE` (`HOLDFOR`).
    public var undoSendSeconds = SendDelaySettings.current
    /// Expanded rollup group IDs kept on the model so periodic sync ticks do not collapse user disclosures.
    public var expandedRollupGroups: Set<String> = []
    /// Snoozed threads and follow-up reminders for this account, ordered by wake time.
    public private(set) var snoozedThreads: [SnoozedThread] = []
    /// Count of active snoozed threads and reminders.
    public private(set) var snoozeCount = 0
    /// Active snooze or follow-up reminder by thread id.
    public private(set) var snoozeByThread: [String: SnoozedThread] = [:]
    /// Pending scheduled sends (`HOLDUNTIL`) for this account, ordered by send time.
    public private(set) var scheduledSends: [ScheduledSubmission] = []
    /// Whether the server advertises personal `ThreadNote` support.
    public private(set) var supportsThreadNotes = false
    /// Personal notes attached to the currently selected thread.
    public private(set) var threadNotes: [ThreadNoteDTO] = []
    public private(set) var loadingThreadNotes = false
    private var threadNotesTask: Task<Void, Never>?
    /// Per-sender and per-domain push alert overrides (`alerts.senderOverrides`).
    public private(set) var senderAlertOverrides: [String: SenderAlertMode] = [:]
    /// Sent thread IDs that have at least one tracked open event, for Sent-list read receipts.
    public private(set) var openedThreadIds: Set<String> = []
    /// Cached `cid:` data URIs for inline images of the open thread (`emailId -> [lowercasedCid: dataURI]`).
    public private(set) var inlineImagesByEmail: [String: [String: String]] = [:]
    /// Recent searches for this account (persisted locally, MRU order).
    public private(set) var recentSearches: [String] = []
    /// Calendar hrefs hidden by the user on this device (shared across calendar grid, day panel, menu bar, agenda, and invites).
    public static let hiddenCalendarsKey = "calendar.hidden"
    public var hiddenCalendars: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "calendar.hidden") ?? []) {
        didSet {
            guard hiddenCalendars != oldValue else { return }
            UserDefaults.standard.set(Array(hiddenCalendars).sorted(), forKey: Self.hiddenCalendarsKey)
            reloadInvitations()
        }
    }
    /// The last triage action, shown as a toast with Undo for 8 s; `Z` takes back the newest of `undoStack`.
    public private(set) var toast: UndoRecord?
    /// The lanes with their counts, for tabs and stacks. Read again after every change, debounced.
    public private(set) var lanes: [LaneSummary] = []
    public private(set) var splitConflict = false
    /// Messages whose remote images the user loaded (⇧L), for this launch only. A message that arrives in
    /// the conversation afterwards stays blocked. Nothing is ever loaded on its own (design.md "Reading").
    public private(set) var imagesShown: Set<String> = []
    private var lanesTask: Task<Void, Never>?
    private var lanesLoad = 0
    /// Messages of the open thread whose HTML has remote images, found off the main actor as bodies decode.
    private var remoteImages: Set<String> = []
    private var undoStack: [UndoRecord] = []
    private var toastTask: Task<Void, Never>?

    var listMailboxId: String?
    /// The mailbox the rows shown were read from, for an action that must leave exactly that one.
    public var shownMailboxId: String? { listMailboxId }
    /// The last row of the last page read from the store. Everything at or above it is loaded; the next
    /// page starts below it. Kept apart from `rows`, which live updates reorder.
    var frontier: ListKey?
    private var eventTask: Task<Void, Never>?
    private var threadLoad = 0
    private var noticeTask: Task<Void, Never>?
    static let pageSize = 200

    /// What the shown search found and where it looked (design.md "Search"). The rows are `rows`.
    public internal(set) var searchStatus = SearchStatus()
    /// The words and phrases of the shown search, which rows mark. Empty outside a search.
    public internal(set) var searchTerms: [String] = []
    var searchGeneration = 0
    var searchReads = 0
    var searchTask: Task<Void, Never>?
    /// Every thread the local search found, and every thread the server found, newest first.
    var localHits: [SearchHit] = []
    var serverFound: [SearchHit] = []

    public init(record: AccountRecord, context: AccountContext) {
        self.id = record.id
        self.record = record
        self.context = context
        self.access = context.mailboxAccess()
        if record.isShared { activity = (try? context.sharedActivity()) ?? [] }
        self.identities = Self.readIdentities(context)
        let updated = UserDefaults.standard.double(forKey: Self.updatedKey(record.id))
        if updated > 0 { lastUpdated = Date(timeIntervalSince1970: updated) }
        imageSenders = Set(UserDefaults.standard.stringArray(forKey: "imageSenders.\(record.id)") ?? [])
        recentSearches = RecentSearches.load(accountId: record.id)
        tracksOpens = (try? context.mail.read { try $0.tracksOpens() }) ?? false
        calendarSettings = context.calendarSettings()
        reloadFeeds()
    }

    private static func updatedKey(_ id: String) -> String { "courier.lastUpdated.\(id)" }

    /// A removed account's settings on this device.
    static func forgetDefaults(_ id: String) {
        UserDefaults.standard.removeObject(forKey: updatedKey(id))
        UserDefaults.standard.removeObject(forKey: "imageSenders.\(id)")
        RecentSearches.clear(accountId: id)
    }

    public func recordRecentSearch(_ query: String) {
        recentSearches = RecentSearches.record(query, accountId: id)
    }

    public func removeRecentSearch(_ query: String) {
        recentSearches = RecentSearches.remove(query, accountId: id)
    }

    public func clearRecentSearches() {
        RecentSearches.clear(accountId: id)
        recentSearches = []
    }

    /// Re-reads hidden calendar preferences from UserDefaults (e.g. when toggled from another window).
    public func syncHiddenCalendarsFromDefaults() {
        let stored = Set(UserDefaults.standard.stringArray(forKey: Self.hiddenCalendarsKey) ?? [])
        if stored != hiddenCalendars { hiddenCalendars = stored }
    }

    /// Sends that wait for the server, oldest first.
    public var waiting: [SendIntent] { sends.filter { $0.state == .queued } }

    /// `synced`: the status comes from a sync run; the one read at start does not mean mail came in.
    private func statusChanged(_ s: SyncStatus, synced: Bool = true) {
        status = s
        switch s {
        case .idle where !synced:
            break
        case .idle:
            unreachableSince = nil
            let now = Date()
            lastUpdated = now
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.updatedKey(id))
            AlertCenter.shared.synced(self)
            // Back in reach: the open thread's missing text comes now, not at the next open.
            if !unfetched.isEmpty, selection != nil { reloadThread() }
        case .offline:
            if unreachableSince == nil { unreachableSince = Date() }
        case .signedOut, .failed:
            unreachableSince = nil
        case .syncing:
            break
        }
    }

    public func start() {
        guard eventTask == nil else { return }
        let stream = context.events()
        eventTask = Task { [weak self] in
            for await e in stream { self?.handle(e) }
        }
        reloadMailboxes()
        identities = Self.readIdentities(context)
        reloadList()
        reloadLanes()
        reloadSnoozed()
        reloadWork()
        reloadQuickActions()
        reloadAgenda()
        reloadBeacon()
        reloadOpenedThreads()
        watchBeacon()
        let ctx = context
        Task.detached(priority: .utility) { try? await ctx.purgeFiles() }
        startIndexing()
        guard !context.isSample else { return }
        Task {
            // An account opened signed out (restored onto this device) says so before anything syncs.
            statusChanged(await context.status, synced: false)
            await context.start()
            // The primary send-as address orders the identities, so new mail goes from it: Identity/get doesn't say
            // which it is, the server's settings do. Best effort, once a launch.
            if await context.status != .signedOut {
                _ = try? await context.serverSettings()
                await context.syncLanesFromServer()
                await context.syncCalendarSettingsFromServer()
                await context.syncQuickActionsFromServer()
                await checkLearnsTriage()
                await checkServerParityCapabilities()
                await refreshMarketingDigest()
            }
        }
    }

    // MARK: Events

    func handle(_ e: AccountEvent) {
        switch e {
        case .threadsChanged(let ids):
            rollupCache.removeAll()
            if case .lane = selectedMailbox, rollupLane != nil {
                pendingRollupChanges.formUnion(ids)
                reloadRollups()
            } else {
                patch(ids)
            }
            scheduleLanes()
            reloadSnoozed()
            reloadScheduledSends()
            reloadBeacon()
        case .lanesChanged:
            splitRevision &+= 1
            rollupLane = nil
            rollupCache.removeAll()
            reloadLanes()
            if case .lane = selectedMailbox { reloadList() }
        case .accessChanged:
            access = context.mailboxAccess()
            identities = Self.readIdentities(context)
            reloadCollaboration()
        case .collaborationChanged: reloadCollaboration()
        case .activityChanged: activity = (try? context.sharedActivity()) ?? []
        case .identitiesChanged: identities = Self.readIdentities(context)
        case .mailboxesChanged:
            reloadMailboxes()
            // A role list follows its role to another mailbox, so the rows and their actions name the same one.
            // A role that left its mailbox with no new one (nil) is a change too; a failed read changes nothing.
            let resolved: Result<String?, Error> = Result { try context.mail.read { try $0.resolve(selectedMailbox) } }
            if case let .success(id) = resolved, listMailboxId == nil || id != listMailboxId { reloadList() }
            else if listMailboxId == nil { reloadList() }
        case .draftsChanged, .sendsChanged: reloadWork()
        case .opensChanged:
            reloadReadStatus()
            if recentOpensLoaded { reloadRecentOpens() }
        case .quickActionsChanged: reloadQuickActions()
        case .calendarChanged:
            reloadAgenda()
            if !invitations.isEmpty { reloadInvitations() }
            if let r = calendarRange { showCalendar(r) }
        case .calendarChangeUndone(let text): show(notice: text)
        case .calendarSettingsChanged: calendarSettings = context.calendarSettings()
        case .calendarFeedsChanged:
            reloadFeeds()
            reloadAgenda()
        case .pushDevicesChanged: Task { await AlertCenter.shared.devicesChanged(self) }
        case .marketingDigestChanged: Task { await refreshMarketingDigest() }
        case .status(let s): statusChanged(s)
        }
    }

    /// The next 14 days of the calendar, from the start of today (design.md "What it shows" under Calendar).
    public private(set) var agenda: [CalendarItem] = []
    /// True once this account has a calendar: the day panel and the agenda show only then.
    public private(set) var hasCalendar = false
    /// The Mac's day panel (`G B`).
    public var dayPanel = false { didSet { if !dayPanel { agendaFocus = nil } } }
    /// The day the panel starts at, from "Show X beside the mail" in the command menu; nil starts at today.
    public var agendaFocus: Date?
    /// Consumed once by the full calendar, including after a switch to the chosen account.
    public var importedEventDay: Date?
    /// Bumped when the day panel is asked for (an event alert, the palette): the Mac leaves a thread to show it.
    public var dayPanelAsked = 0

    private var agendaLoad = 0

    /// Read off the main actor; a result overtaken by a later read is dropped.
    public func reloadAgenda(now: Date = Date()) {
        let start = Calendar.current.startOfDay(for: now)
        let end = Calendar.current.date(byAdding: .day, value: 14, to: start)!
        let mail = context.mail
        agendaLoad += 1
        let generation = agendaLoad
        Task.detached(priority: .userInitiated) {
            let (items, calendars) = (try? mail.read { db in (try db.occurrences(from: start, to: end), try db.calendars()) }) ?? ([], [])
            await MainActor.run {
                guard generation == self.agendaLoad else { return }
                self.agenda = items
                self.calendars = calendars
                self.hasCalendar = !self.record.isMailOnly && !calendars.isEmpty
            }
        }
    }

    /// The last calendar change, shown with Undo for 5 s (`undoCalendar`).
    public private(set) var calendarToast: String?
    private var calendarToastTask: Task<Void, Never>?

    /// How long the calendar toast's Undo lasts: 15 s for a delete, 5 s for the rest.
    private(set) var calendarUndoWindow: TimeInterval = 5

    func showCalendarToast(_ text: String, seconds: TimeInterval = 5) {
        calendarToast = text
        calendarUndoWindow = seconds
        calendarToastTask?.cancel()
        calendarToastTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { calendarToast = nil }
        }
    }

    func hideCalendarToast() {
        calendarToastTask?.cancel()
        calendarToast = nil
    }

    /// The account's calendars, in the server's order (the sidebar's).
    public private(set) var calendars: [CalendarInfo] = []
    /// Working hours, lengths, the video link and the second zone, from the local copy.
    public internal(set) var calendarSettings: CalendarSettings = .standard
    /// Why the last calendar settings or outside calendar change didn't save, and how to try it again.
    public internal(set) var calendarSettingsProblem: (text: String, retry: () -> Void)?
    /// Outside calendars the server subscribes to, while it offers them (`feedLimits`).
    public internal(set) var calendarFeeds: [CalendarFeed] = []
    public internal(set) var feedLimits: FeedLimits?
    /// The full calendar's events: every occurrence overlapping `calendarRange`.
    public private(set) var calendarItems: [CalendarItem] = []
    /// The range the full calendar shows; a calendar change reads it again.
    public private(set) var calendarRange: DateInterval?
    private var rangeLoad = 0

    /// Reads the occurrences of `range` off the main actor; a result overtaken by a later read is dropped.
    public func showCalendar(_ range: DateInterval) {
        calendarRange = range
        rangeLoad += 1
        let generation = rangeLoad
        let mail = context.mail
        Task.detached(priority: .userInitiated) {
            let items = (try? mail.read { try $0.occurrences(from: range.start, to: range.end) }) ?? []
            await MainActor.run {
                guard generation == self.rangeLoad else { return }
                self.calendarItems = items
            }
        }
    }

    /// Lane counts join every lane against the thread rows, so they are read off the main actor. A result
    /// overtaken by a later read is dropped.
    private func reloadLanes() {
        lanesLoad += 1
        let generation = lanesLoad
        let ctx = context
        Task.detached(priority: .userInitiated) {
            let lanes = (try? ctx.mail.read { try $0.laneSummaries() }) ?? []
            let conflict = (try? await ctx.hasSplitConflict()) == true
            await self.showLanes(generation, lanes, conflict: conflict)
        }
    }

    private func showLanes(_ generation: Int, _ lanes: [LaneSummary], conflict: Bool) {
        guard generation == lanesLoad else { return }
        self.lanes = lanes
        if case let .lane(id) = selectedMailbox, !lanes.isEmpty, !lanes.contains(where: { $0.id == id }) {
            selectedMailbox = Commands.inbox(self)
        }
        splitConflict = conflict
        AlertCenter.shared.refreshBadge()
    }

    /// Counts follow changes within 300 ms, at most once per burst of sync.
    private func scheduleLanes() {
        guard lanesTask == nil else { return }
        lanesTask = Task {
            // Stopped (the account is being removed): nothing reads the store it is closing.
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            lanesTask = nil
            reloadLanes()
        }
    }

    /// Delete is for bulk splits: an explicit category lane. Important, Reply, and Other (uncategorized mail) are
    /// never cleared at once (design.md "Clearing a lane").
    public func clears(_ list: MailboxSelector? = nil) -> Bool {
        guard access.writable, case let .lane(id) = list ?? selectedMailbox, id != Lane.other.id else { return false }
        // Read from the store, not the loaded summaries, so a lane list still loading can't refuse or allow it.
        let all = (try? context.mail.read { try $0.lanes() }) ?? []
        // Never a split whose rule doesn't read: it holds nothing it was meant to.
        guard let lane = all.first(where: { $0.id == id }), lane.kind == .category else { return false }
        // Nor one naming a mailbox this account doesn't have, negating a person or mailbox, or before first sync ends.
        return (try? context.mail.read { try $0.clearable(lane: lane) }) == true
    }

    /// Delete (design.md "Clearing a lane"): every thread in the list when the action runs goes to Trash, except a
    /// starred one, as one command with Undo. Mail that arrives afterwards is not touched.
    /// `list`: the list to clear, when it may differ from the one selected (an iPhone stack names its own lane).
    /// How many conversations `clearList` would delete now, for its button ("Delete 14").
    public func clearCount(_ list: MailboxSelector? = nil) -> Int {
        guard clears(list) else { return 0 }
        let target: String?
        if let list, list != selectedMailbox { target = try? context.mail.read { try $0.resolve(list) } } else { target = listMailboxId }
        guard let target else { return 0 }
        return (try? context.mail.read { try $0.clearTargets(inList: target).0.count }) ?? 0
    }

    /// What the Mac's Marketing card offers to delete, kept by `refreshMarketingClearCount`.
    public private(set) var marketingClearCount = 0

    /// Counts the Marketing split's Delete again, off the main actor.
    public func refreshMarketingClearCount() async {
        marketingClearGeneration += 1
        let generation = marketingClearGeneration
        let n = await clearCountInBackground(.lane("marketing"))
        // A later count wins, whichever read finishes first.
        guard generation == marketingClearGeneration, marketingClearCount != n else { return }
        marketingClearCount = n
    }
    @ObservationIgnored private var marketingClearGeneration = 0

    /// `clearCount` for a lane, read off the main actor in one pass (the Mac's Marketing card redraws often).
    public func clearCountInBackground(_ list: MailboxSelector) async -> Int {
        guard case let .lane(id) = list, id != Lane.other.id else { return 0 }
        let mail = context.mail
        return await Task.detached(priority: .utility) {
            (try? mail.read { db -> Int in
                guard let lane = try db.lanes().first(where: { $0.id == id }), lane.kind == .category,
                      try db.clearable(lane: lane), let target = try db.resolve(list) else { return 0 }
                return try db.clearTargets(inList: target).threads.count
            }) ?? 0
        }.value
    }

    public func clearList(_ list: MailboxSelector? = nil) {
        guard clears(list) else { return }
        let target: String?
        if let list, list != selectedMailbox { target = try? context.mail.read { try $0.resolve(list) } } else { target = listMailboxId }
        // The list's threads and their messages in one read, so a sync between them can't add a message from a
        // thread that has just left the list.
        // The split's rule is checked again in that same read: a sync renaming a mailbox it names between the two
        // would have placed threads it excludes.
        guard let target, case let .lane(laneId) = list ?? selectedMailbox, laneId != Lane.other.id,
              let (ids, emails) = try? context.mail.read({ db -> ([String], Set<String>)? in
                  guard let lane = (try db.lanes()).first(where: { $0.id == laneId }), lane.kind == .category,
                        try db.clearable(lane: lane) else { return nil }
                  return try db.clearTargets(inList: target)
              }), !ids.isEmpty
        else { return }
        selection = nil
        // The messages too, as they are now: a reply that arrives before the command runs stays in the inbox.
        let protectOrders = (list == nil || list == selectedMailbox) && excludingOrders
        perform { self.done(try await self.context.move(threadIds: ids, toRole: "trash", only: emails, excludingOrders: protectOrders)) }
    }

    private func reloadMailboxes() {
        mailboxes = (try? context.mail.read { try $0.mailboxList() }) ?? []
    }

    /// How many rows each list had loaded, so coming back to a list, such as the iPhone inbox after a stack, loads
    /// as far as it was scrolled and keeps its place.
    private var loadedDepth: [MailboxSelector: Int] = [:]
    /// Bumped whenever the rows change here, so a deeper read finishing off the main actor applies only to the rows
    /// it was started for.
    private var rowsEpoch = 0

    /// The first page is read here; the rest of a list that was scrolled deeper is read off the main actor and
    /// added only if nothing changed the rows meanwhile.
    private func reloadList(refreshGroups: Bool = true) {
        rowsEpoch += 1
        let selector = selectedMailbox
        if refreshGroups { reloadRollups() }
        if case .search(let text) = selector { return search(text) }
        endSearch()
        if selector == .role("snoozed") {
            listMailboxId = nil
            let snoozed = (try? context.snoozedThreads(includeReminders: true)) ?? []
            snoozedThreads = snoozed
            snoozeCount = snoozed.count
            snoozeByThread = Dictionary(snoozed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            rows = markDrafts(snoozed.map(\.thread), fresh: true)
            frontier = nil
            hasMore = false
            if let s = selection, s != pinned, !rows.contains(where: { $0.id == s }) { selection = nil }
            return
        }
        if refreshGroups, let lane = rollupLane, rollupCache[lane] == nil {
            // A cold switch has no safe rows until the collapsed membership is known.
            if listMailboxId != Lane.listId(lane) {
                listMailboxId = Lane.listId(lane)
                rows = []
                frontier = nil
                hasMore = false
            }
            needsRollupPage = true
            return
        }
        let pages = max(1, ((loadedDepth[selector] ?? 0) + Self.pageSize - 1) / Self.pageSize)
        let limit = Self.pageSize
        let excludingOrders = self.excludingOrders
        let result = try? context.mail.read { db -> (String?, [ThreadSummary]) in
            guard let id = try db.resolve(selector) else { return (nil, []) }
            return (id, try db.threads(in: id, limit: limit, excludingOrders: excludingOrders))
        }
        listMailboxId = result?.0
        var loaded = result?.1 ?? []
        let hidden = hiddenRollupIds
        loaded.removeAll { hidden.contains($0.id) }
        rows = markDrafts(loaded, fresh: true)
        frontier = result?.1.last?.listKey
        hasMore = (result?.1.count ?? 0) == limit
        // An open thread further down than the first page stays open until the rest is read.
        let deeper = pages > 1 && hasMore
        if !deeper, let s = selection, s != pinned, !rows.contains(where: { $0.id == s }) { selection = nil }
        guard deeper, let id = listMailboxId, let from = frontier else { return }
        let epoch = rowsEpoch, mail = context.mail, more = (pages - 1) * Self.pageSize
        Task.detached(priority: .userInitiated) {
            guard let page = try? mail.read({ try $0.threads(in: id, after: from, limit: more, excludingOrders: excludingOrders) }) else { return }
            await self.restoreDepth(epoch, id, page, more)
        }
    }

    /// Thread ids currently hidden from `rows` because they belong to a collapsed rollup in the active split.
    private var hiddenRollupIds: Set<String> {
        guard case .lane(let laneId) = selectedMailbox,
              !expandedRollupLanes.contains(laneId),
              !rollups.isEmpty else { return [] }
        return Set(rollups.flatMap(\.threadIds))
    }

    private func restoreDepth(_ epoch: Int, _ id: String, _ page: [ThreadSummary], _ limit: Int) {
        guard epoch == rowsEpoch, listMailboxId == id else { return }
        rowsEpoch += 1
        let hidden = hiddenRollupIds
        rows += markDrafts(hidden.isEmpty ? page : page.filter { !hidden.contains($0.id) }, fresh: true)
        if let last = page.last { frontier = last.listKey }
        hasMore = page.count == limit
        if let s = selection, s != pinned, !rows.contains(where: { $0.id == s }) { selection = nil }
    }

    /// Appends the next page of older threads. Called when the last row appears, and after triage
    /// leaves the list shorter than a page.
    /// The page starts below the frontier, not below the last row shown.
    public func loadMore() {
        if case .search = selectedMailbox { return moreSearchRows() }
        guard hasMore, let mailboxId = listMailboxId else { return }
        guard let from = frontier else { return reloadList() }
        let limit = Self.pageSize
        guard let page = try? context.mail.read({ try $0.threads(in: mailboxId, after: from, limit: limit, excludingOrders: excludingOrders) }) else { return }
        rowsEpoch += 1
        // Every shown row sorts at or above the frontier (patch keeps it so) and every page row below it,
        // so the page appends as it is: no rescan or sort of the rows already shown.
        let hidden = hiddenRollupIds
        rows += markDrafts(hidden.isEmpty ? page : page.filter { !hidden.contains($0.id) }, fresh: true)
        if let last = page.last { frontier = last.listKey }
        hasMore = page.count == limit
        loadedDepth[selectedMailbox] = rows.count
    }

    /// Re-reads only the named threads and splices them into the list.
    /// More changed threads than this and the list is read again from the top instead.
    static let patchLimit = 1000

    private func patch(_ ids: Set<String>) {
        if selectedMailbox.isSearch {
            refreshSearch()
            if let s = selection, ids.contains(s) { reloadThread() }
            return
        }
        if selectedMailbox == .role("snoozed") {
            reloadList()
            if let s = selection, ids.contains(s) { reloadThread() }
            return
        }
        guard let mailboxId = listMailboxId, ids.count <= Self.patchLimit else {
            reloadList()
            if let s = selection, ids.contains(s) { reloadThread() }
            return
        }
        guard let fresh = try? context.mail.read({ try $0.threads(ids: Array(ids), in: mailboxId, excludingOrders: excludingOrders) }) else { return }
        let hidden = hiddenRollupIds
        // Only rows at or above the frontier belong to the loaded part of the list. A row that moved
        // below it leaves and comes back with the page that covers it, so no unloaded row is skipped.
        func loaded(_ r: ThreadSummary) -> Bool {
            (!hasMore || frontier.map { r.listKey >= $0 } ?? true) && !hidden.contains(r.id)
        }
        var next = rows.filter { !ids.contains($0.id) && !hidden.contains($0.id) }
        next += fresh.filter(loaded)
        next.sort { $0.listKey > $1.listKey }
        // No more rows than were loaded: a list that started short, such as during first sync, doesn't grow to the
        // whole mailbox. What is cut comes back a page at a time.
        let budget = max(Self.pageSize, loadedDepth[selectedMailbox] ?? 0)
        if next.count > budget {
            next.removeLast(next.count - budget)
            frontier = next.last?.listKey
            hasMore = true
        }
        rowsEpoch += 1
        // Kept rows carry this device's marks; changed ones come from the store.
        next = markDrafts(next)
        if next != rows { rows = next }
        if rows.count < Self.pageSize / 2 && hasMore { loadMore() }
        if let s = selection, ids.contains(s) { reloadThread() }
        if let s = selection, s != pinned, !rows.contains(where: { $0.id == s }) { selection = nil }
    }

    private func reloadWork() {
        let stored = (try? context.work.drafts()) ?? []
        let all = stored.filter { !$0.isDiscarded }
        sends = (try? context.work.intents()) ?? []
        // Only a failed send's draft opens to edit. One that may have been sent waits for the user's choice: Keep as
        // Draft gives it back as a new draft, so an edit never touches the Email that may be in Sent.
        let out = submitting.union(sends.filter { $0.state != .failed }.map(\.draftId))
        drafts = all.filter { !out.contains($0.id) }
        remarkDrafts()
        draftSubjects = Dictionary(all.map { ($0.id, $0.subject) }, uniquingKeysWith: { a, _ in a })
        var unavailable = Set(stored.flatMap(\.staleEmailIds))
        for d in stored where d.isDiscarded || out.contains(d.id) {
            if let id = d.serverEmailId { unavailable.insert(id) }
        }
        unavailableServerDraftIds = unavailable
        reloadScheduledSends()
    }

    // MARK: Snoozed, Scheduled Sends & Server Parity

    public func activeSnooze(for threadId: String) -> SnoozedThread? {
        snoozeByThread[threadId]
    }

    private var snoozedLoad = 0

    public func reloadSnoozed() {
        snoozedLoad += 1
        let generation = snoozedLoad
        let ctx = context
        Task.detached(priority: .utility) {
            let list = (try? ctx.snoozedThreads(includeReminders: true)) ?? []
            await MainActor.run {
                guard generation == self.snoozedLoad else { return }
                self.snoozedThreads = list
                self.snoozeCount = list.count
                self.snoozeByThread = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                if self.selectedMailbox == .role("snoozed") {
                    let next = self.markDrafts(list.map(\.thread), fresh: true)
                    if next != self.rows { self.rows = next }
                    if let s = self.selection, s != self.pinned, !self.rows.contains(where: { $0.id == s }) {
                        self.selection = nil
                    }
                }
            }
        }
    }

    public func unsnooze(_ threadIds: [String]) {
        guard !threadIds.isEmpty else { return }
        if selectedMailbox == .role("snoozed") {
            advanceSelectionPast(Set(threadIds))
        }
        let ctx = context
        perform {
            try await ctx.unsnooze(threadIds: threadIds)
            self.reloadSnoozed()
            self.show(notice: threadIds.count == 1 ? "Unsnoozed" : "Unsnoozed \(threadIds.count) conversations")
        }
    }

    private var scheduledLoad = 0

    public func reloadScheduledSends() {
        scheduledLoad += 1
        let generation = scheduledLoad
        let ctx = context
        Task.detached(priority: .utility) {
            let list = (try? ctx.scheduledSubmissions()) ?? []
            await MainActor.run {
                guard generation == self.scheduledLoad else { return }
                if self.scheduledSends != list { self.scheduledSends = list }
            }
        }
    }

    public func cancelScheduledSend(_ submissionId: String) {
        let ctx = context
        Task {
            do {
                let canceled = try await ctx.cancelScheduledSend(submissionId: submissionId)
                reloadScheduledSends()
                reloadWork()
                show(notice: canceled ? "Scheduled send canceled" : "Already sent")
            } catch {
                lastError = Self.describe(error)
            }
        }
    }

    public func signature(for identityId: String) -> (text: String, html: String) {
        context.signature(for: identityId)
    }

    public func updateSignature(identityId: String, text: String, html: String) async throws {
        try await context.updateSignature(identityId: identityId, text: text, html: html)
        identities = Self.readIdentities(context)
    }

    public func checkServerParityCapabilities() async {
        guard !AppState.isSample(id) else { return }
        let notesSupported = await context.supportsThreadNotes()
        if notesSupported != supportsThreadNotes {
            supportsThreadNotes = notesSupported
            if notesSupported, selection != nil { reloadThreadNotes() }
        }
        await reloadSenderAlertOverrides()
    }

    public func reloadThreadNotes() {
        threadNotesTask?.cancel()
        guard supportsThreadNotes, !record.isShared, let threadId = selection else {
            threadNotes = []
            loadingThreadNotes = false
            return
        }
        loadingThreadNotes = true
        let ctx = context
        threadNotesTask = Task { [weak self] in
            let fetched = try? await ctx.threadNotes(threadId: threadId)
            guard let self, !Task.isCancelled, self.selection == threadId else { return }
            self.loadingThreadNotes = false
            if let fetched { self.threadNotes = fetched }
        }
    }

    public func createThreadNote(body: String) async throws {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let threadId = selection else { return }
        let note = try await context.createThreadNote(threadId: threadId, body: trimmed)
        if selection == threadId {
            threadNotes.insert(note, at: 0)
        }
    }

    public func updateThreadNote(id: String, body: String) async throws {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let updated = try await context.updateThreadNote(id: id, body: trimmed)
        if let i = threadNotes.firstIndex(where: { $0.id == id }) {
            threadNotes[i].body = trimmed
            if let updated { threadNotes[i].updated = updated }
        }
    }

    public func deleteThreadNote(id: String) async throws {
        try await context.deleteThreadNote(id: id)
        threadNotes.removeAll { $0.id == id }
    }

    public func reloadSenderAlertOverrides() async {
        guard !context.isSample else { return }
        if let map = try? await context.senderAlertOverrides() {
            senderAlertOverrides = map
        }
    }

    public func setSenderAlertOverride(address: String, mode: SenderAlertMode?) async throws {
        let updated = try await context.setSenderAlertOverride(address: address, mode: mode)
        senderAlertOverrides = updated
    }

    public func senderAlertMode(for email: String) -> SenderAlertMode? {
        let lower = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = senderAlertOverrides[lower] { return exact }
        if let at = lower.lastIndex(of: "@") {
            let domain = String(lower[at...])
            if let dom = senderAlertOverrides[domain] { return dom }
        }
        return nil
    }

    /// Number of threads in `threadIds` eligible for rollup deletion (excluding starred threads).
    public func clearableRollupCount(for threadIds: [String]) -> Int {
        let unique = Array(Set(threadIds))
        guard !unique.isEmpty else { return 0 }
        return (try? context.mail.read { db -> Int in
            var count = 0
            for tid in unique {
                let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM email WHERE thread_id = ?", arguments: [tid]) ?? 0
                let flagged = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM email WHERE thread_id = ? AND flagged = 1", arguments: [tid]) ?? 0
                if total > 0 && flagged == 0 { count += 1 }
            }
            return count
        }) ?? 0
    }

    /// Whether a sent thread has at least one tracked open event.
    public func isSentThreadOpened(_ threadId: String) -> Bool {
        openedThreadIds.contains(threadId)
    }

    private var openedThreadsLoad = 0

    private func reloadOpenedThreads() {
        guard tracksOpens else {
            if !openedThreadIds.isEmpty { openedThreadIds = [] }
            return
        }
        openedThreadsLoad += 1
        let generation = openedThreadsLoad
        let mail = context.mail
        Task.detached(priority: .utility) {
            let ids: Set<String> = (try? mail.read { db in
                let rows = try String.fetchAll(db, sql: """
                    SELECT DISTINCT e.thread_id FROM email e
                    JOIN tracked_send t ON t.sent_email_id = e.id OR t.email_id = e.id
                    JOIN tracking_event ev ON ev.submission_id = t.submission_id AND ev.source IN ('client', 'proxy')
                    """)
                return Set(rows)
            }) ?? []
            await MainActor.run {
                guard generation == self.openedThreadsLoad else { return }
                if self.openedThreadIds != ids { self.openedThreadIds = ids }
            }
        }
    }

    /// Replaces `cid:` image references in `html` with cached base64 `data:` URIs for `emailId`.
    public func resolvedInlineHTML(_ html: String, emailId: String) -> String {
        guard let map = inlineImagesByEmail[emailId], !map.isEmpty else { return html }
        return Self.replaceCIDs(in: html, with: map)
    }

    /// Pure `cid:` replacement helper, usable from tests and reading views.
    public nonisolated static func replaceCIDs(in html: String, with map: [String: String]) -> String {
        guard !map.isEmpty, html.range(of: "cid:", options: .caseInsensitive) != nil else { return html }
        var out = html
        for (cid, dataURI) in map {
            // Replace cid:<value> case-insensitively without escaping issues.
            let needle = "cid:\(cid)"
            var searchStart = out.startIndex
            while let range = out.range(of: needle, options: .caseInsensitive, range: searchStart..<out.endIndex) {
                out.replaceSubrange(range, with: dataURI)
                searchStart = out.index(range.lowerBound, offsetBy: dataURI.count)
            }
        }
        return out
    }

    /// Appends a plain-text signature to a new draft or reply body. Returns `body` unchanged when `signature` is blank.
    public nonisolated static func appendingSignature(_ signature: String, to body: String, isReply: Bool) -> String {
        let trimmed = signature.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return body }
        let marker = "-- \n\(trimmed)"
        guard !body.contains(marker) else { return body }
        let block = "\n\n\(marker)"
        if isReply {
            // Insert before the quoted attribution line (`\n\nOn ... wrote:`) so the cursor starts above the signature.
            return block + body
        }
        return body.isEmpty ? block : body + block
    }

    // MARK: Reading

    private func reloadCollaboration() {
        guard record.isShared else { return }
        collaborationTask?.cancel()
        guard access.collaborationMemberId != nil else {
            collaboration = [:]
            collaborationMembers = []
            return
        }
        collaborationTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            var ids = Set(rows.map(\.id))
            if let selection { ids.insert(selection) }
            guard let snapshot = try? await context.collaborationSnapshot(threadIds: ids),
                  !Task.isCancelled else { return }
            collaboration = snapshot.threads
            collaborationMembers = snapshot.members
        }
    }

    public func postNote(threadId: String, body: String, mentions: [String]) async throws {
        try await context.postNote(threadId: threadId, body: body, mentions: mentions)
    }

    public func retryNote(_ note: CollaborationNote) async throws { try await context.retryNote(note) }
    public func discardNote(_ note: CollaborationNote) async throws { try await context.discardNote(note) }
    public func loadOlderNotes(threadId: String) async throws {
        try await context.loadOlderNotes(threadId: threadId)
    }

    private func openSelection() {
        reloadCollaboration()
        noteUnreadAtOpen()
        reloadThread()
        reloadThreadNotes()
        if readsOnSelect { markSelectionRead() }
    }

    /// Messages of the open thread that were unread when it was selected. They stay open while it is read
    /// (design.md "Reading"), though opening it marks them read.
    public private(set) var unreadAtOpen: Set<String> = []
    private var unreadAtOpenThread: String?

    /// Read before anything marks the thread read: a later read of the thread would find them seen.
    private func noteUnreadAtOpen() {
        guard selection != unreadAtOpenThread else { return }
        unreadAtOpenThread = selection
        unreadAtOpen = selection.flatMap { id in try? context.mail.read { try $0.unreadIds(inThread: id) } } ?? []
    }

    /// False on the Mac, where selecting a row only moves the focus bar: the thread is marked read when it opens
    /// (`markSelectionRead`). The iPhone opens a thread by selecting it.
    public var readsOnSelect = true

    /// Opens a thread an alert names, keeping it selected while the list doesn't show it (`pinned`).
    public func showAlertThread(_ id: String) {
        alertOpens += 1
        pendingAlert = id
        pinned = id
        if selection == id { reloadThread() } else { selection = id }
    }

    /// The selected thread's row: from the list, or for a thread an alert opened outside it, from the store.
    public var selectedRow: ThreadSummary? {
        guard let id = selection else { return nil }
        if let row = rows.first(where: { $0.id == id }) { return row }
        return id == pinned ? (try? context.mail.read { try $0.thread(id) }) ?? nil : nil
    }

    public func markSelectionRead() {
        guard access.mayMarkRead else { return }
        guard let id = selection, selectedRow?.unreadCount ?? 0 > 0 else { return }
        perform { [selectionExcludesOrders] in
            try await self.context.setSeen(threadId: id, true, excludingOrders: selectionExcludesOrders)
        }
    }

    /// The open thread's user labels: its messages' mailboxes that have no role (design.md "Navigation").
    public var threadLabels: [String] {
        let ids = Set(messages.flatMap(\.mailboxIds))
        return mailboxes.filter { $0.role == nil && ids.contains($0.id) }.map(\.name)
    }

    /// What the open thread's own bar offers. A thread an alert opened outside the list goes by where its messages
    /// are, not by the list behind it; one in the list goes by the list, as its row's actions do.
    public func offersOpen(_ action: RowAction) -> Bool {
        if action == .remind { return selection.map { offers(.remind, for: $0) } ?? false }
        guard permits(action) else { return false }
        guard let id = selection, id == pinned, !rows.contains(where: { $0.id == id }), messages.first?.threadId == id else {
            return offers(action)
        }
        let ids = Set(messages.filter { !$0.isDraft }.flatMap(\.mailboxIds))
        let roles = Set(ids.compactMap { m in mailboxes.first { $0.id == m }?.role })
        // By mailbox, not role: a thread only in label mailboxes (no role) can still go to Trash or Spam.
        func only(_ role: String) -> Bool { !ids.isEmpty && ids.allSatisfy { m in mailboxes.first { $0.id == m }?.role == role } }
        switch action {
        case .done: return roles.contains("inbox")
        case .inbox: return !roles.contains("inbox") && roles.contains("archive")
        case .trash: return !ids.isEmpty && !only("trash")
        case .spam: return hasJunk && !ids.isEmpty && !only("junk")
        case .notSpam: return roles.contains("junk")
        default: return offers(action)
        }
    }

    // MARK: Beacons

    /// The one time-sensitive item at the top of the inbox (design.md "Beacons"), or nil.
    public private(set) var beacon: Beacon?
    private var dismissedBeacons: Set<String> = []
    private var beaconTask: Task<Void, Never>?

    public func dismissBeacon() {
        guard let b = beacon else { return }
        dismissedBeacons.insert(b.emailId)
        reloadBeacon()
    }

    /// Tells the server the user copied a login code or opened a login link so it drops out of Important immediately.
    public func markCodeUsed(_ emailId: String) {
        let context = context
        Task { await context.reportCodeUsed(emailId: emailId) }
    }

    private var beaconLoad = 0

    /// Read off the main actor, since it runs after every change to the threads. A newer read wins.
    func reloadBeacon() {
        beaconLoad += 1
        let generation = beaconLoad, mail = context.mail, dismissed = dismissedBeacons
        Task.detached(priority: .utility) {
            let next = try? mail.read { try $0.beacon(dismissed: dismissed) }
            await self.showBeacon(generation, next)
        }
    }

    private func showBeacon(_ generation: Int, _ next: Beacon?) {
        guard generation == beaconLoad, next != beacon else { return }
        beacon = next
    }

    /// Reads the beacon again every 30 s, so a code goes away when its 10 minutes are up.
    private func watchBeacon() {
        beaconTask?.cancel()
        beaconTask = Task { [weak self] in
            // Ends when cancelled or when the model is gone.
            while (try? await Task.sleep(for: .seconds(30))) != nil {
                guard let self else { return }
                self.reloadBeacon()
            }
        }
    }

    private var threadTask: Task<Void, Never>?

    // MARK: Opens (design.md "Send and open tracking")

    /// What the right panel (Mac) or a sheet (iPhone) shows besides the day panel.
    public enum SidePanel: Hashable, Sendable, Identifiable {
        case opens
        case contact(EmailAddress)
        public var id: Self { self }
    }
    public var sidePanel: SidePanel? {
        didSet { if sidePanel == .opens { reloadRecentOpens() } }
    }

    /// The header's panel button: closes whatever the right panel shows, or opens the day panel.
    public func togglePanel() {
        if dayPanel || sidePanel != nil { dayPanel = false; sidePanel = nil } else { dayPanel = true }
    }

    /// The server tracks opens: tracking events have synced here.
    public private(set) var tracksOpens = false

    /// Opens a thread from outside the list shown (Recent opens, the contact view).
    public func openThread(_ id: String) { showAlertThread(id) }

    /// The open thread's opened messages, by id.
    public private(set) var readStatus: [String: ReadStatus] = [:]
    /// The open thread's invitations, by email id (design.md "Invitations").
    public private(set) var invitations: [String: Invitation] = [:]

    /// The one card a thread shows: its newest invitation, since an update supersedes the request before it.
    public var shownInvitation: Invitation? {
        messages.last { invitations[$0.id]?.item != nil }.flatMap { invitations[$0.id] }
    }

    /// Yes, Maybe or No to the open thread's invitation (`⌥Y`, `⌥M`, `⌥N`). Nothing when there is none to answer.
    public func answerInvitation(_ partstat: String) {
        guard let i = shownInvitation, let item = i.item, i.answerable else { return }
        Task { await respond(item, partstat: partstat) }
    }

    /// This account's addresses, lowercased: who "you" is in an invitation.
    var myAddresses: Set<String> { Set(identities.map { $0.email.lowercased() }) }

    /// Reads the open thread's invitations again, after a calendar change.
    func reloadInvitations() {
        let ids = messages.map(\.id), me = myAddresses, hidden = hiddenCalendars, mail = context.mail, thread = selection
        guard !ids.isEmpty else { invitations = [:]; return }
        Task {
            let found = await Task.detached { (try? mail.read { try $0.invitations(ids, me: me, hidden: hidden) }) ?? [:] }.value
            if self.selection == thread { self.invitations = found }
        }
    }
    /// Opens of this account's sends, newest first, once something has shown them.
    public private(set) var recentOpens: [RecentOpen] = []
    /// Tracked sends with their open counts, for the Mac's Recent opens panel; read with `recentOpens`.
    public private(set) var recentSends: [TrackedSendSummary] = []
    private var recentOpensLoaded = false

    /// The open thread's sends still tracked: email id to submission id.
    public private(set) var trackedSends: [String: String] = [:]
    /// The server takes "remind me if no reply".
    public private(set) var remindsIfNoReply = false

    /// The newest message in the open thread whose opens are still recorded: what Stop Tracking acts on.
    public var newestTrackedSend: String? { messages.last { trackedSends[$0.id] != nil }?.id }

    /// The open thread ends with this account's own message, and the server can remind.
    public var canRemindIfNoReply: Bool {
        remindsIfNoReply && canReply && messages.last.map { $0.from.contains { a in identities.contains { $0.email.lowercased() == a.email.lowercased() } } } == true
    }

    public func stopTracking(_ emailId: String) {
        guard let submission = trackedSends.removeValue(forKey: emailId) else { return }
        let context = context
        Task { try? await context.stopTracking(submissionId: submission) }
    }

    /// The server can snooze (its `snooze` capability, also what reminders use).
    public var canSnooze: Bool {
        access.writable && !context.isSample && (try? context.mail.read { try $0.remindsIfNoReply() }) == true
    }

    /// Keep the original account and threads while the time picker is open, even if sync changes the list.
    public struct ReminderRequest: Identifiable {
        public let id = UUID()
        public let threadIds: [String]
        public let selectedCount: Int
        fileprivate let targets: [String: Set<String>]
        fileprivate let scheduled: @MainActor () -> Void
    }
    public var pendingReminder: ReminderRequest?

    public func requestReminder(_ ids: [String], scheduled: @escaping @MainActor () -> Void = {}) {
        guard canSnooze, !ids.isEmpty else { return }
        let targets = context.snoozeTargets(ids)
        guard !targets.isEmpty else { return }
        pendingReminder = ReminderRequest(threadIds: ids.filter { targets[$0] != nil }, selectedCount: ids.count,
                                          targets: targets, scheduled: scheduled)
    }

    public func scheduleReminder(_ request: ReminderRequest, until: Date) {
        guard pendingReminder?.id == request.id, until > Date() else { return }
        pendingReminder = nil
        let changed = "Inbox changed. Choose the conversations again."
        guard canSnooze, context.snoozeTargets(request.threadIds) == request.targets else {
            show(notice: changed)
            return
        }
        let context = context
        leaving(request.threadIds) { [weak self] in
            let record = try await context.snooze(threadIds: request.threadIds, until: until, matching: request.targets)
            if record == nil { self?.show(notice: changed) }
            self?.reloadSnoozed()
            return record
        }
        request.scheduled()
    }

    /// The threads among `ids` that snooze can take: those with mail in the Inbox.
    public func snoozable(_ ids: [String]) -> [String] {
        context.snoozable(threadIds: ids)
    }

    /// `H`: the threads leave the Inbox until `until`, or until a reply arrives.
    public func snooze(_ ids: [String], until: Date) {
        guard !ids.isEmpty, canSnooze else { return }
        let context = context
        leaving(ids) { [weak self] in
            let record = try await context.snooze(threadIds: ids, until: until)
            self?.reloadSnoozed()
            return record
        }
    }

    public func remindIfNoReply(_ when: ReminderTime, now: Date = Date()) {
        guard canRemindIfNoReply, let thread = selection else { return }
        let context = context, until = when.date(after: now)
        Task {
            do {
                try await context.remindIfNoReply(threadId: thread, until: until)
                reloadSnoozed()
                show(notice: "Will remind if no reply")
            } catch {
                show(notice: "Couldn’t set reminder")
            }
        }
    }

    private func reloadFollowUps() {
        let ids = messages.map(\.id)
        let mail = context.mail
        let thread = selection
        Task {
            let (tracked, reminds) = await Task.detached {
                (try? mail.read { db in (try db.trackedSends(ids), try db.remindsIfNoReply()) }) ?? ([:], false)
            }.value
            self.remindsIfNoReply = reminds
            if self.selection == thread { self.trackedSends = tracked }
        }
    }

    private func reloadReadStatus() {
        tracksOpens = (try? context.mail.read { try $0.tracksOpens() }) ?? false
        reloadFollowUps()
        reloadOpenedThreads()
        let ids = messages.map(\.id)
        guard !ids.isEmpty else { readStatus = [:]; return }
        let mail = context.mail
        let thread = selection
        Task {
            let status = await Task.detached { (try? mail.read { try $0.readStatus(ids) }) ?? [:] }.value
            if self.selection == thread { self.readStatus = status }
        }
    }

    /// Reads Recent opens, and keeps them current from then on.
    @ObservationIgnored private var recentOpensGeneration = 0

    public func reloadRecentOpens() {
        recentOpensLoaded = true
        recentOpensGeneration += 1
        let mail = context.mail, generation = recentOpensGeneration
        Task {
            let (opens, sends) = await Task.detached {
                (try? mail.read { db in (try db.recentOpens(), try db.recentTrackedSends()) }) ?? ([], [])
            }.value
            // A later reload's answer wins, whichever finishes first.
            guard generation == self.recentOpensGeneration else { return }
            self.recentOpens = opens
            self.recentSends = sends
        }
    }

    /// The contact card for an address, read off the main actor.
    public func contactCard(_ email: String) async -> ContactCard? {
        let mail = context.mail
        return await Task.detached { try? mail.read { try $0.contactCard(email) } }.value
    }

    /// Stops the model's own work (events, timers, loads) before its account is removed.
    public func stop() {
        pendingReminder = nil
        collaborationTask?.cancel()
        threadNotesTask?.cancel()
        for t in [eventTask, beaconTask, threadTask, lanesTask, searchTask, toastTask, noticeTask] { t?.cancel() }
        rollupRead?.cancel()
        eventTask = nil
        beaconTask = nil
        threadTask = nil
    }

    /// Reads the open thread and decodes its stored bodies off the main actor, then fetches bodies not
    /// stored yet. A result for a thread that is no longer open is dropped.
    private func reloadThread() {
        threadLoad += 1
        let generation = threadLoad
        guard let id = selection else {
            messages = []
            bodies = [:]
            remoteImages = []
            readStatus = [:]
            invitations = [:]
            inlineImagesByEmail = [:]
            return
        }
        // Another thread's messages must never stand in for this one's while it loads (Reply reads them).
        if messages.first?.threadId != id {
            messages = []
            bodies = [:]
            remoteImages = []
            inlineImagesByEmail = [:]
        }
        let mail = context.mail
        let context = context
        // A reload of the open thread (a read flag changed) keeps the bodies already decoded.
        let decoded = bodies
        let me = myAddresses
        let hidden = hiddenCalendars
        let filesDir = context.files
        let metered = AttachmentPolicy.metered
        let hideOrders = selectionExcludesOrders
        // One load at a time: a newer one cancels the bodies an older one would still fetch.
        threadTask?.cancel()
        threadTask = Task.detached(priority: .userInitiated) {
            struct InlineRow: Sendable {
                let attachment: Attachment
                let cid: String
            }
            var known = decoded
            let read: ([MessageSummary], [String: StoredBody], [String: ReadStatus], [String: Invitation])? = try? mail.read { db in
                var messages = try db.messages(inThread: id)
                var skip = Set(known.keys)
                if hideOrders {
                    skip.formUnion(messages.filter { $0.orderId != nil }.map(\.id))
                    messages.removeAll { $0.orderId != nil }
                }
                let emailIds = messages.map(\.id)
                return (messages, try db.storedBodies(inThread: id, except: skip), try db.readStatus(emailIds),
                        try db.invitations(emailIds, me: me, hidden: hidden))
            }
            let (messages, stored, status, invites) = read ?? ([], [:], [:], [:])
            var stale = Set<String>()
            for (emailId, body) in stored {
                known[emailId] = body.decode()
                if !body.isCurrent { stale.insert(emailId) }
            }
            let ids = Set(messages.map(\.id))
            let texts = known.filter { ids.contains($0.key) }
            let inlineAtts = texts.values.flatMap(\.inlineImages)
            var inlines: [InlineRow] = []
            if !inlineAtts.isEmpty {
                let resolved: [InlineRow] = (try? mail.read { db in
                    var rows: [InlineRow] = []
                    for att in inlineAtts {
                        if let cid = try String.fetchOne(db, sql: "SELECT cid FROM attachment WHERE email_id = ? AND idx = ?",
                                                         arguments: [att.emailId, att.index]),
                           !cid.isEmpty {
                            rows.append(InlineRow(attachment: att, cid: cid.lowercased()))
                        }
                    }
                    return rows
                }) ?? []
                inlines = resolved
            }
            let maxInlineBytes = 5 * 1024 * 1024
            var inlineMap: [String: [String: String]] = [:]
            var toFetchInline: [InlineRow] = []
            for row in inlines {
                if let rel = row.attachment.file {
                    let url = filesDir.appending(path: rel)
                    if let data = try? Data(contentsOf: url), data.count <= maxInlineBytes {
                        inlineMap[row.attachment.emailId, default: [:]][row.cid] = "data:\(row.attachment.type);base64,\(data.base64EncodedString())"
                        continue
                    }
                }
                if !metered, row.attachment.size <= maxInlineBytes {
                    toFetchInline.append(row)
                }
            }
            let missing = messages.map(\.id).filter { texts[$0] == nil || stale.contains($0) }
            let remote = Set(texts.filter { $0.value.html.map(RemoteContent.hasRemoteImages) == true }.keys)
            await self.showThread(generation, messages: messages, bodies: texts, remoteImages: remote,
                                  readStatus: status, invitations: invites, inlineImages: inlineMap)
            for emailId in missing {
                if Task.isCancelled { return }
                do {
                    try await context.fetchBody(emailId)
                    if let b = try mail.read({ try $0.body(emailId) })?.decode() {
                        await self.showBody(generation, emailId, b, remote: b.html.map(RemoteContent.hasRemoteImages) == true)
                    }
                } catch let error as JMAPError {
                    // Out of reach: the preview stands in, with a note, until the account is back in reach.
                    if error.isOffline { await self.markUnfetched(generation, emailId) }
                } catch {}
            }
            for row in toFetchInline {
                if Task.isCancelled { return }
                if let url = try? await context.open(row.attachment),
                   let data = try? Data(contentsOf: url), data.count <= maxInlineBytes {
                    let uri = "data:\(row.attachment.type);base64,\(data.base64EncodedString())"
                    await self.showInlineImage(generation, emailId: row.attachment.emailId, cid: row.cid, dataURI: uri)
                }
            }
        }
    }

    private func showThread(_ generation: Int, messages: [MessageSummary], bodies: [String: MessageBody], remoteImages: Set<String>,
                            readStatus: [String: ReadStatus], invitations: [String: Invitation], inlineImages: [String: [String: String]]) {
        guard generation == threadLoad else { return }
        self.messages = messages
        self.readStatus = readStatus
        self.invitations = invitations
        self.inlineImagesByEmail = inlineImages
        reloadFollowUps()
        self.bodies = bodies
        self.remoteImages = remoteImages
        unfetched = unfetched.intersection(messages.map(\.id)).subtracting(bodies.keys)
    }

    private func showInlineImage(_ generation: Int, emailId: String, cid: String, dataURI: String) {
        guard generation == threadLoad else { return }
        inlineImagesByEmail[emailId, default: [:]][cid] = dataURI
    }

    private func markUnfetched(_ generation: Int, _ emailId: String) {
        guard generation == threadLoad else { return }
        unfetched.insert(emailId)
    }

    private func showBody(_ generation: Int, _ emailId: String, _ body: MessageBody, remote: Bool) {
        guard generation == threadLoad else { return }
        bodies[emailId] = body
        unfetched.remove(emailId)
        if remote { remoteImages.insert(emailId) } else { remoteImages.remove(emailId) }
    }

    public func show(notice text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { notice = nil }
        }
    }

    // MARK: Triage

    public func moveSelection(_ delta: Int) {
        guard !rows.isEmpty else { return }
        let i = selection.flatMap { s in rows.firstIndex { $0.id == s } } ?? (delta > 0 ? -1 : rows.count)
        selection = rows[max(0, min(rows.count - 1, i + delta))].id
    }

    /// A pinned alert may open a full thread outside the list. Capture this before leave advances selection.
    private var selectionExcludesOrders: Bool { excludingOrders && selection != pinned }

    public func archiveSelection() {
        leave { [selectionExcludesOrders] id in
            try await self.context.archive(threadIds: [id], excludingOrders: selectionExcludesOrders)
        }
    }

    public func notDoneSelection() { leave { try await self.context.moveToInbox(threadIds: [$0]) } }

    /// Whether an action belongs in the list shown: Done in the inbox and its lanes, Move to Inbox in Done (it moves
    /// archived mail back), and no move to the mailbox the list already is. A quick action applies anywhere it is complete.
    private func permits(_ action: RowAction) -> Bool {
        if action == .read { return access.mayMarkRead }
        if action == .done || action == .inbox || action == .star { return access.canDismiss }
        guard access.writable else { return false }
        if case .quick = action { return access.canSend }
        return true
    }

    public var doneLabel: String { record.isShared ? "Dismiss for me" : "Done" }
    public var sendDoneLabel: String { record.isShared ? "Send and dismiss for me" : "Send and Done" }

    /// A menu or swipe can belong to a search hit or a thread opened from an alert.
    public func offers(_ action: RowAction, for threadId: String) -> Bool {
        offers(action) && (action != .remind || !snoozable([threadId]).isEmpty)
    }

    public func offers(_ action: RowAction) -> Bool {
        guard permits(action) else { return false }
        return switch action {
        case .done: offersDone
        case .inbox: selectedMailbox == .role("archive")
        case .trash: selectedMailbox != .role("trash")
        case .spam: hasJunk && selectedMailbox != .role("junk")
        case .notSpam: selectedMailbox == .role("junk")
        case .read, .star: true
        case .remind: canSnooze
        case .quick(let id): quickActions.contains { $0.id == id && $0.isRunnable }
        }
    }

    /// Whether Read and Star mark or clear for these threads: any unread one makes Read mark all read, any
    /// unstarred one makes Star star them all.
    public func marks(_ action: RowAction, _ ids: [String]) -> Bool {
        let wanted = Set(ids)
        let shown = rows.filter { wanted.contains($0.id) }
        switch action {
        case .read: return shown.isEmpty || shown.contains { $0.unreadCount > 0 }
        case .star: return shown.isEmpty || shown.contains { !$0.flagged }
        default: return true
        }
    }

    /// Runs a built-in action on threads of the list, such as a swiped row or the selected rows, as one command with
    /// Undo. A quick action needs the composer: `AppState.perform` runs those.
    /// `shown`: the mailbox the list showed when the user chose it (⌘K captures it as it opens); a Move to Inbox or
    /// Not Spam whose role has moved to another mailbox since changes nothing.
    public func run(_ action: RowAction, on ids: [String], shown given: String? = nil) {
        guard !ids.isEmpty else { return }
        let context = context, excludingOrders = excludingOrders
        let shown = given ?? listMailboxId
        switch action {
        case .done: leaving(ids) { try await context.archive(threadIds: ids, excludingOrders: excludingOrders) }
        case .trash: leaving(ids) { try await context.move(threadIds: ids, toRole: "trash", excludingOrders: excludingOrders) }
        case .spam: leaving(ids) { try await context.move(threadIds: ids, toRole: "junk", excludingOrders: excludingOrders) }
        case .notSpam: leaving(ids) { try await context.notSpam(threadIds: ids, from: shown) }
        case .inbox: leaving(ids) { try await context.moveToInbox(threadIds: ids, from: shown) }
        case .read:
            let seen = marks(.read, ids)
            perform { self.done(try await context.setSeen(threadIds: ids, seen, excludingOrders: excludingOrders)) }
        case .star:
            let on = marks(.star, ids)
            perform { self.done(try await context.setFlagged(threadIds: ids, on, excludingOrders: excludingOrders)) }
        case .remind: requestReminder(ids)
        case .quick: break
        }
    }

    /// Moves selection to the next remaining row when `removed` contains the current selection.
    func advanceSelectionPast(_ removed: Set<String>) {
        guard let s = selection, removed.contains(s) else { return }
        guard let i = rows.firstIndex(where: { $0.id == s }) else {
            if s == pinned { selection = nil }
            return
        }
        if let after = rows[(i + 1)...].first(where: { !removed.contains($0.id) }) {
            selection = after.id
        } else if let before = rows[..<i].last(where: { !removed.contains($0.id) }) {
            selection = before.id
        } else {
            selection = nil
        }
    }

    /// An action that takes threads out of the list. Advances selection cleanly for single and bulk actions.
    private func leaving(_ ids: [String], _ op: @escaping @MainActor () async throws -> UndoRecord?) {
        if ids.count == 1, ids.first == selection {
            leave { _ in try await op() }
        } else {
            if let s = selection, ids.contains(s) { advanceSelectionPast(Set(ids)) }
            perform { self.done(try await op()) }
        }
    }
    /// `L`: adds the threads to a label (a mailbox), or takes them out of it. The threads stay in the list.
    public func label(_ ids: [String], mailboxId: String, on: Bool) {
        guard !ids.isEmpty else { return }
        let context = context, excludingOrders = excludingOrders
        perform {
            self.done(try await context.setLabel(threadIds: ids, mailboxId: mailboxId, on: on, excludingOrders: excludingOrders))
        }
    }

    /// `V`: moves the threads out of the list shown (the inbox, or the mailbox open) into a mailbox.
    /// `from` is the list the move was asked for in (the one shown when the picker opened); a mailbox that has gone
    /// since cancels the move rather than moving out of the inbox instead.
    public func move(_ ids: [String], to mailboxId: String, from list: MailboxSelector? = nil) {
        guard !ids.isEmpty else { return }
        let context = context
        // A real mailbox open (a label, Done, Spam) is the source; a lane, Starred or a search moves out of the inbox.
        let source: String?
        switch list ?? selectedMailbox {
        case .id(let m):
            guard mailboxes.contains(where: { $0.id == m }) else { return }
            source = m
        case .role(let r):
            guard let m = mailboxes.first(where: { $0.role == r })?.id else { return }
            source = m
        default: source = nil
        }
        let protectOrders = (list == nil || list == selectedMailbox) && excludingOrders
        leaving(ids) { try await context.move(threadIds: ids, toMailbox: mailboxId, from: source, excludingOrders: protectOrders) }
    }

    /// The labels (mailboxes) every message of the threads is in, for the label picker's marks.
    public func labels(of threadIds: [String]) async -> Set<String> {
        let context = context
        return (try? await context.labels(ofThreads: threadIds, excludingOrders: excludingOrders)) ?? []
    }

    public func trashSelection() {
        leave { [selectionExcludesOrders] id in
            try await self.context.move(threadIds: [id], toRole: "trash", excludingOrders: selectionExcludesOrders)
        }
    }
    public func spamSelection() {
        leave { [selectionExcludesOrders] id in
            try await self.context.move(threadIds: [id], toRole: "junk", excludingOrders: selectionExcludesOrders)
        }
    }
    public func notSpamSelection() {
        // A thread an alert opened outside the list isn't in the list's mailbox: from wherever it is.
        let outside = selection.map { s in s == pinned && !rows.contains { $0.id == s } } ?? false
        let shown = outside ? nil : listMailboxId
        leave { try await self.context.notSpam(threadIds: [$0], from: shown) }
    }

    /// The account's server has a Junk mailbox, without which Spam has nowhere to go.
    public var hasJunk: Bool { mailboxes.contains { $0.role == "junk" } }

    /// A swipe's action in this list: Spam becomes Not Spam in Spam itself.
    public func swiped(_ action: RowAction) -> RowAction {
        action == .spam && selectedMailbox == .role("junk") ? .notSpam : action
    }

    /// Attachments being downloaded, by id.
    public private(set) var opening: Set<String> = []
    /// Files downloaded since launch, by attachment id.
    public private(set) var localFiles: [String: URL] = [:]
    /// The file Quick Look shows.
    public var preview: URL?
    /// A download waiting for the user's yes, and what happens to the file after it.
    public struct PendingDownload {
        public let attachment: Attachment
        let then: @MainActor (URL) -> Void
    }

    /// A large download on a metered network, waiting for the user's yes.
    public var confirmDownload: PendingDownload?

    /// The file is here now: a purge may have taken one this model or the message's row still names.
    public func isLocal(_ a: Attachment) -> Bool {
        if let url = localFiles[a.id], FileManager.default.fileExists(atPath: url.path) { return true }
        guard a.isLocal, let rel = a.file else { return false }
        return FileManager.default.fileExists(atPath: context.files.appending(path: rel).path)
    }

    /// Opens an attachment in Quick Look, downloading it first. Never runs or opens it in another app.
    public func open(_ a: Attachment, confirmed: Bool = false) {
        download(a, confirmed: confirmed) { [weak self] url in self?.preview = url }
    }

    /// Every way to get an attachment's file (Quick Look, Show in Finder, Save to Downloads) comes here: one
    /// download at a time per attachment, and a large one on a metered network asks first.
    public func download(_ a: Attachment, confirmed: Bool = false, then: @escaping @MainActor (URL) -> Void) {
        guard !opening.contains(a.id) else { return }
        if !confirmed, !isLocal(a), AttachmentPolicy.asks(a) {
            confirmDownload = PendingDownload(attachment: a, then: then)
            return
        }
        fetch(a, then: then)
    }

    public func confirm(_ p: PendingDownload) {
        confirmDownload = nil
        download(p.attachment, confirmed: true, then: p.then)
    }

    private func fetch(_ a: Attachment, then: @escaping @MainActor (URL) -> Void) {
        opening.insert(a.id)
        let context = context
        Task {
            defer { opening.remove(a.id) }
            do {
                let url = try await context.open(a)
                localFiles[a.id] = url
                then(url)
            } catch {
                lastError = "\(a.name) could not be downloaded: \(Self.describe(error))"
            }
        }
    }

    /// Swipe-to-Done belongs to the inbox and its lanes; elsewhere (Sent, Trash, Starred) it would surprise.
    public var offersDone: Bool {
        guard access.canDismiss else { return false }
        return switch selectedMailbox {
        case .lane: true
        case .role(let r): r == "inbox"
        // Done on a search result takes its inbox messages out of the inbox (design.md "Navigation").
        case .search: true
        default: false
        }
    }

    /// True when the open conversation has a message with remote images that are still blocked.
    public var canLoadImages: Bool {
        messages.contains { blocksImages($0.id) }
    }

    /// The message has remote images that are not shown.
    public func blocksImages(_ id: String) -> Bool { remoteImages.contains(id) && !showsImages(id) }

    /// The user loaded the message's images, or always loads its sender's (the contact view's switch).
    public func showsImages(_ id: String) -> Bool {
        if imagesShown.contains(id) { return true }
        guard let message = messages.first(where: { $0.id == id }) else { return false }
        return Self.permitsRemoteImages(message, trusted: imageSenders, mailboxes: mailboxes)
    }

    nonisolated static func permitsRemoteImages(_ message: MessageSummary, trusted: Set<String>, mailboxes: [MailboxInfo]) -> Bool {
        guard message.dmarc?.lowercased() == "pass", message.from.count == 1,
              trusted.contains(message.from[0].email.lowercased()), !message.mailboxIds.isEmpty else { return false }
        return message.mailboxIds.allSatisfy { id in mailboxes.contains { $0.id == id && $0.role != "junk" } }
    }

    /// Senders whose remote images load without asking, on this device.
    public private(set) var imageSenders: Set<String> = []
    private var imageSendersKey: String { "imageSenders.\(id)" }

    public func setAlwaysLoadImages(_ email: String, _ on: Bool) {
        if on { imageSenders.insert(email.lowercased()) } else { imageSenders.remove(email.lowercased()) }
        UserDefaults.standard.set(imageSenders.sorted(), forKey: imageSendersKey)
    }

    public func alwaysLoadsImages(_ email: String) -> Bool { imageSenders.contains(email.lowercased()) }

    public func loadImages() {
        imagesShown.formUnion(messages.map(\.id).filter(remoteImages.contains))
    }

    /// The open thread's messages that hold back remote images now, for a command that loads them later.
    public var imageBlockedIds: [String] { messages.map(\.id).filter(blocksImages) }

    /// Loads remote images in these messages only, so a thread opened meanwhile isn't authorized with them.
    public func loadImages(_ ids: [String]) {
        imagesShown.formUnion(ids.filter(remoteImages.contains))
    }

    public func toggleStar() {
        guard let id = selection, let row = selectedRow else { return }
        let on = !row.flagged
        perform { [selectionExcludesOrders] in
            self.done(try await self.context.setFlagged(threadId: id, on, excludingOrders: selectionExcludesOrders))
        }
    }

    /// Runs an action that takes the selected thread out of the list, and selects the next one at once.
    private func leave(_ op: @escaping @MainActor (String) async throws -> UndoRecord?) {
        guard let id = selection else { return }
        guard let i = rows.firstIndex(where: { $0.id == id }) else {
            // A thread an alert opened outside the list: act on it and close it.
            guard id == pinned else { return }
            perform { self.done(try await op(id)) }
            selection = nil
            return
        }
        let next = rows.indices.contains(i + 1) ? rows[i + 1].id : (i > 0 ? rows[i - 1].id : nil)
        perform { self.done(try await op(id)) }
        selection = next
    }

    /// Done on one thread, such as a swiped row, without moving the selection unless it is that thread.
    public func archive(_ threadId: String) {
        if threadId == selection { return archiveSelection() }
        perform { [excludingOrders] in
            self.done(try await self.context.archive(threadIds: [threadId], excludingOrders: excludingOrders))
        }
    }

    public func toggleUnread() {
        guard let id = selection, let row = selectedRow else { return }
        let seen = row.unreadCount > 0
        perform { [selectionExcludesOrders] in
            self.done(try await self.context.setSeen(threadId: id, seen, excludingOrders: selectionExcludesOrders))
        }
    }

    /// `Z`: takes back the newest action still on the stack. An undone Done selects its thread again.
    /// `record`: the action a toast or a named command shows, taken back only while it is still on the stack.
    public func undo(_ shown: UndoRecord? = nil) {
        // Taken from the stack in turn with the actions before it, so an action still being written is the one undone.
        perform {
            let record: UndoRecord
            if let shown {
                guard let i = self.undoStack.lastIndex(where: { $0.id == shown.id }) else { return }
                record = self.undoStack.remove(at: i)
            } else {
                guard let last = self.undoStack.popLast() else { return }
                record = last
            }
            if self.toast.map({ $0.threadIds == record.threadIds && $0.label == record.label }) == true { self.hideToast() }
            try await self.context.undo(record)
            guard record.leavesList, let first = record.threadIds.first else { return }
            // The undo is stored: the rows take it now, ahead of its event, and the thread is selected again only if
            // it is back in the list on screen.
            self.patch(Set(record.threadIds))
            // Only where selecting is just a focus bar (the Mac): on the iPhone selecting opens the thread and reads it.
            if !self.readsOnSelect, self.rows.contains(where: { $0.id == first }) { self.selection = first }
        }
    }

    private func done(_ record: UndoRecord?) {
        guard let record else { return }
        undoStack.append(record)
        if undoStack.count > 50 { undoStack.removeFirst() }
        toast = record
        toastTask?.cancel()
        // More than one conversation leaving the list is longer to take in: 15 s to undo it.
        let seconds = record.leavesList && record.threadIds.count > 1 ? 15 : 8
        toastTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { toast = nil }
        }
    }

    public func hideToast() {
        toastTask?.cancel()
        toast = nil
    }

    public func syncNow() {
        Task { await context.reconnect() }
    }

    /// True while a refresh the user asked for runs, and for at least 0.6 s, so the header's spinner reads as an
    /// answer to the key even when the sync is quick.
    public private(set) var refreshing = false
    private var refreshRun = 0

    /// A hard refresh (⇧⌘R): a sync of mail and, due or not, the calendars; the server's splits, calendar settings
    /// and digest, as at launch; then every view read again from the local store.
    public func refresh() {
        if context.isSample { reloadAll(); return }
        refreshRun += 1
        let run = refreshRun
        refreshing = true
        Task {
            let shown = Task { try? await Task.sleep(for: .milliseconds(600)) }
            await context.refresh()
            await context.waitForSync()
            if await context.status != .signedOut {
                await context.syncLanesFromServer()
                await context.syncCalendarSettingsFromServer()
                await context.syncQuickActionsFromServer()
                await refreshMarketingDigest()
            }
            reloadAll()
            await shown.value
            if run == refreshRun { refreshing = false }
        }
    }

    /// Reads everything on screen again from the local store, as each change event would.
    private func reloadAll() {
        identities = Self.readIdentities(context)
        reloadMailboxes()
        reloadLanes()
        reloadSnoozed()
        reloadList()
        reloadWork()
        reloadThread()
        reloadThreadNotes()
        reloadRollups()
        reloadBeacon()
        reloadQuickActions()
        reloadReadStatus()
        reloadOpenedThreads()
        if recentOpensLoaded { reloadRecentOpens() }
        calendarSettings = context.calendarSettings()
        reloadFeeds()
        reloadAgenda()
        reloadInvitations()
        if let r = calendarRange { showCalendar(r) }
    }

    /// Retry on an error: what failed to reach the server waits in the outbox, and goes again with the next sync.
    public func retry() {
        lastError = nil
        syncNow()
    }

    /// Numbers suspends and resumes in the order the app made them, so the context can tell a stale one.
    private var lifecycleStep = 0

    /// Numbers a suspend when the app goes to the background, before any of its work runs, so a resume that comes
    /// after it always has a later step.
    public func beginSuspend() -> Int {
        lifecycleStep += 1
        return lifecycleStep
    }

    /// Saves still queued here reach the context first, then it finishes its work for suspension. A resume
    /// meanwhile wins: this suspend then stops nothing it started. `step`: from `beginSuspend()`.
    public func suspend(step given: Int? = nil) async {
        let step = given ?? beginSuspend()
        await settle()
        guard step == lifecycleStep else { return }
        await context.suspend(step: step)
    }

    /// Back in the foreground: push and the poll start again, and a sync runs.
    public func resume() {
        lifecycleStep += 1
        let step = lifecycleStep
        Task { await context.resume(step: step) }
    }

    /// Out of background time: what the suspend still has out is cancelled. `step`: the suspend's, from
    /// `beginSuspend()`; once a resume came after it, nothing is cancelled.
    public func outOfBackgroundTime(step: Int? = nil) async {
        let step = step ?? lifecycleStep
        guard step == lifecycleStep else { return }
        await context.outOfBackgroundTime(step: step)
    }

    // MARK: Composing and sending

    /// The account's saved actions (design.md "Quick actions").
    public private(set) var quickActions: [QuickAction] = []

    private func reloadQuickActions() {
        quickActions = (try? context.mail.read { try $0.quickActions() }) ?? []
    }

    public func setQuickActions(_ actions: [QuickAction]) {
        quickActions = actions
        perform { try await self.context.setQuickActions(actions) }
    }

    /// Read once and again only when the server's identities change: the composer reads this on every keystroke.
    public private(set) var identities: [IdentityDTO] = []

    nonisolated static func readIdentities(_ context: AccountContext) -> [IdentityDTO] {
        (try? context.mail.read { try $0.identities() }) ?? []
    }

    /// A new message with what it starts with, such as a mailto: link's fields. Not stored: the composer writes it
    /// once something is typed (`ComposerSession.changed`).
    public func newDraft(to: [EmailAddress] = [], cc: [EmailAddress] = [], subject: String = "", body: String = "") -> Draft {
        let identityId = identities.first?.id
        let sig = identityId.map { signature(for: $0).text } ?? ""
        let initialBody = body.isEmpty ? Self.appendingSignature(sig, to: "", isReply: false) : body
        return Draft(identityId: identityId, to: to, cc: cc, subject: subject, body: initialBody)
    }

    /// The last draft deleted, while its Undo shows.
    public private(set) var discardedDraft: Draft?
    private var discardedTask: Task<Void, Never>?

    /// Offers Undo for a draft just deleted, for 8 s.
    public func offerUndoDiscard(_ d: Draft) {
        discardedDraft = d
        discardedTask?.cancel()
        discardedTask = Task {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { discardedDraft = nil }
        }
    }

    /// Brings back the draft deleted last, as a new draft with its content (the deleted one's server copies are
    /// already on their way out). Nil when its Undo has gone.
    @discardableResult public func restoreDiscardedDraft() -> Draft? {
        guard let old = discardedDraft else { return nil }
        discardedTask?.cancel()
        discardedDraft = nil
        var d = Draft(identityId: old.identityId, to: old.to, cc: old.cc, subject: old.subject, body: old.body,
                      inReplyTo: old.inReplyTo, references: old.references)
        d.bcc = old.bcc
        d.attachments = old.attachments
        d.forwardOf = old.forwardOf
        d.format = old.format
        d.links = old.links
        d.replyOf = old.replyOf
        d.replyAll = old.replyAll
        d.track = old.track
        if let t = repliedThread(old) { replyThreads[d.id] = t }
        save(d)
        pushDraft(d.id)
        return d
    }

    /// Deletes a draft from a list, with Undo.
    public func deleteDraft(_ d: Draft) {
        discard(d.id)
        offerUndoDiscard(d)
    }

    /// Deletes a draft message of the server, such as one in a thread, with Undo.
    public func deleteServerDraft(_ message: MessageSummary) {
        if let d = drafts.first(where: { $0.serverEmailId == message.id }) { return deleteDraft(d) }
        Task {
            guard let d = await editServerDraft(message) else { return }
            deleteDraft(d)
        }
    }

    /// Drafts kept on this device that have no copy on the server yet, such as ones written offline. Drafts with a
    /// server copy are listed with the Drafts mailbox's own rows.
    public var localDrafts: [Draft] { drafts.filter { $0.serverEmailId == nil } }

    /// Threads with a reply started on this device, marked Draft in the list before its server copy is there.
    public var draftThreadIds: Set<String> { Set(drafts.compactMap(repliedThread)) }

    /// Rows this device marked Draft for a local reply, which the store doesn't know of.
    @ObservationIgnored private var draftMarked: Set<String> = []

    /// Marks rows whose thread has a reply started here. `fresh`: read from the store just now, so their own mark
    /// stands as read.
    func markDrafts(_ list: [ThreadSummary], fresh: Bool = false) -> [ThreadSummary] {
        if fresh { draftMarked.subtract(list.map(\.id)) }
        let ids = draftThreadIds
        var out = list
        for i in out.indices {
            let id = out[i].id
            if ids.contains(id) {
                if !out[i].hasDraft { out[i].hasDraft = true; draftMarked.insert(id) }
            } else if draftMarked.remove(id) != nil {
                out[i].hasDraft = false
            }
        }
        return out
    }

    private func remarkDrafts() {
        let next = markDrafts(rows)
        if next != rows { rows = next }
    }

    /// The selected thread has loaded, so Reply answers it and not the thread open before.
    public var canReply: Bool { access.canDraft && selection != nil && messages.first?.threadId == selection }

    /// A message's text for a quote or a forward. A body not fetched (offline: the preview stands in) or cut short
    /// ends with `[…]`, so the copy doesn't pass for the whole message.
    private func fullText(_ m: MessageSummary, _ body: MessageBody?) -> String {
        guard let body else { return m.preview + "\n[…]" }
        // CRLF is one Character in Swift: lines are split on `\n` only once it is normalized.
        let text = body.text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return body.truncated ? text + "\n[…]" : text
    }

    /// This account sent the message: it is in Sent, or this device recorded its submission (it may since have been
    /// filed elsewhere).
    public func isOwnSent(_ m: MessageSummary) -> Bool { sentHere(m) }

    private func sentHere(_ m: MessageSummary) -> Bool {
        if let sent = mailboxes.first(where: { $0.role == "sent" })?.id, m.mailboxIds.contains(sent) { return true }
        return (try? context.mail.read { try $0.sentHere(m.id) }) ?? false
    }

    /// One spelling for a mailbox, for comparing addresses: the domain lowercased, and a quoted local part unquoted with
    /// its quoted pairs decoded, so `"me"@x`, `"m\e"@x` and `me@X` match, as do `"ops team"@x` and `"ops\ team"@x`.
    /// `foldCase`: also the local part lowercased, as most providers treat it; RFC 5321 lets a server tell `Ops@x` from
    /// `ops@x`. Never sent: delivery keeps the address as written.
    nonisolated static func addressKey(_ email: String, foldCase: Bool = true) -> String {
        let e: String
        if foldCase { e = email.lowercased() } else if let at = email.lastIndex(of: "@") {
            e = email[..<at] + email[at...].lowercased()
        } else { e = email }
        guard e.hasPrefix("\""), let at = e.range(of: "\"@", options: .backwards) else { return e }
        var local = "", escaped = false
        for ch in e[e.index(after: e.startIndex)..<at.lowerBound] {
            if !escaped, ch == "\\" { escaped = true; continue }
            escaped = false
            local.append(ch)
        }
        // Kept apart from any plain spelling only by the quote, which no unquoted address can start with.
        return local + "@" + e[at.upperBound...]
    }

    /// `addressKey` keeping the local part's case and its exact code points: Swift equates canonically equivalent
    /// strings, which a server may treat as different mailboxes.
    nonisolated static func exactKey(_ email: String) -> String {
        addressKey(email, foldCase: false).unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: ".")
    }

    /// The identity an answer goes out from: for this account's own sent message, the one it was sent from; else the
    /// one the message was addressed to; else the primary.
    private func identity(for m: MessageSummary) -> String? {
        // Spelled exactly as an identity first: `Ops@x` and `ops@x` may both be identities. A case-folded match counts
        // only when it is the one identity it could be.
        func match(_ list: [EmailAddress]) -> IdentityDTO? {
            if let exact = identities.first(where: { id in list.contains { Self.exactKey($0.email) == Self.exactKey(id.email) } }) {
                return exact
            }
            let folded = identities.filter { id in list.contains { Self.addressKey($0.email) == Self.addressKey(id.email) } }
            return folded.count == 1 ? folded[0] : nil
        }
        if sentHere(m), let mine = match(m.from) { return mine.id }
        // An identity the message was sent To comes before one only in Cc.
        return (match(m.to) ?? match(m.cc))?.id ?? identities.first?.id
    }

    /// The identity a server draft goes out from: the one its own From names, else the primary.
    private func draftIdentity(for m: MessageSummary) -> String? {
        if let exact = identities.first(where: { id in m.from.contains { Self.exactKey($0.email) == Self.exactKey(id.email) } }) {
            return exact.id
        }
        let folded = identities.filter { id in m.from.contains { Self.addressKey($0.email) == Self.addressKey(id.email) } }
        return (folded.count == 1 ? folded[0] : identities.first)?.id
    }

    /// Whether a server draft message is editable (not already discarded locally or out for sending).
    public func isServerDraftEditable(_ m: MessageSummary) -> Bool {
        m.isDraft && !unavailableServerDraftIds.contains(m.id)
    }

    /// An editable local draft belonging to the currently selected thread, if any.
    public func activeThreadDraft() -> Draft? {
        guard let thread = selection else { return nil }
        if let local = drafts.first(where: { repliedThread($0) == thread }) { return local }
        guard messages.first?.threadId == thread else { return nil }
        let serverDraftIds = Set(messages.filter { isServerDraftEditable($0) }.map(\.id))
        guard !serverDraftIds.isEmpty else { return nil }
        return drafts.first { d in d.serverEmailId.map { serverDraftIds.contains($0) } == true }
    }

    /// The newest editable server draft message in the currently selected thread, if any.
    public func serverDraftMessage() -> MessageSummary? {
        guard let thread = selection, messages.first?.threadId == thread else { return nil }
        return messages.last { isServerDraftEditable($0) }
    }

    /// True when the open thread already has an editable draft (local or synced from the server).
    public var hasThreadDraft: Bool {
        activeThreadDraft() != nil || serverDraftMessage() != nil
    }

    /// Opens an existing server-synced draft for editing, reusing its local `work.sqlite` draft if one already tracks
    /// `message.id`, or adopting it into `work.sqlite` with `serverEmailId = message.id` and `syncedRevision = 0`.
    /// Downloads the full body first if not already cached so editing never truncates the draft to its preview.
    public func editServerDraft(_ message: MessageSummary) async -> Draft? {
        guard access.canDraft, message.isDraft else { return nil }
        await lastOperation?.value
        let storedDrafts = (try? context.work.drafts()) ?? []
        let threadHasNonDraft = (messages.first?.threadId == message.threadId && messages.contains { !$0.isDraft })
            || ((try? context.mail.read { try $0.messages(inThread: message.threadId).contains { !$0.isDraft } }) ?? false)
        let isThreadReply = message.inReplyTo != nil || !message.references.isEmpty || threadHasNonDraft
        if let existing = storedDrafts.first(where: { !$0.isDiscarded && $0.serverEmailId == message.id }) {
            guard !isSending(existing.id) else { return nil }
            if isThreadReply { replyThreads[existing.id] = message.threadId }
            return existing
        }
        if storedDrafts.contains(where: { $0.staleEmailIds.contains(message.id) || ($0.isDiscarded && $0.serverEmailId == message.id) }) {
            return nil
        }
        guard let body = await body(of: message, requireCurrent: true), !message.hasAttachment || !body.attachments.isEmpty else {
            lastError = "This draft couldn't be downloaded. Try again online."
            return nil
        }
        guard !body.truncated else {
            lastError = "Only part of this draft downloaded. Open the full draft before editing."
            return nil
        }
        var d = Draft(identityId: draftIdentity(for: message), to: message.to, cc: message.cc, subject: message.subject,
                      inReplyTo: message.inReplyTo ?? message.references.last, references: message.references)
        if let html = body.html {
            let content = await Task.detached { MessageParts.recoverDraft(html: html) }.value
            guard let content, body.inlineImages.isEmpty else {
                lastError = "Courier can’t preserve this draft’s formatting. Edit it in the original app."
                return nil
            }
            (d.body, d.format, d.links) = content
        } else {
            d.body = body.text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        }
        guard access.canDraft, isServerDraftEditable(message) else { return nil }
        if let existing = drafts.first(where: { $0.serverEmailId == message.id }) { return existing }
        d.bcc = message.bcc.isEmpty ? nil : message.bcc
        let files = body.attachments.sorted { $0.index < $1.index }
            .map { DraftAttachment(blobId: $0.blobId, name: $0.name, type: $0.type, size: $0.size) }
        d.attachments = files.isEmpty ? nil : files
        d.serverEmailId = message.id
        if record.isShared {
            // A Courier revision carries its family across devices. Other drafts inherit one from
            // their immutable original Email ID, even when two people edit them independently.
            if let match = message.messageId?.wholeMatch(of: /courier\.([a-f0-9]{32})\.[a-f0-9]{12}\.[0-9]+@[^@]+/) {
                d.sharedDraftKey = String(match.1)
            } else {
                d.sharedDraftKey = SHA256.hash(data: Data(message.id.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
            }
        }
        d.revision = 0
        d.syncedRevision = 0
        if isThreadReply { replyThreads[d.id] = message.threadId }
        save(d)
        return d
    }

    /// A reply to the newest message of the selected thread, or to `messageId` of it. `all` also answers everyone
    /// else the message went to, in Cc. Nil until that thread has loaded.
    public func replyDraft(all: Bool = false, messageId: String? = nil) -> Draft? {
        guard let id = selection, let last = replyTarget(messageId) else { return nil }
        return reply(to: last, body: bodies[last.id], thread: id, all: all)
    }

    /// The message of the open thread a reply or forward answers: `messageId` (the Mac's selected message) while it
    /// is still there, else the newest. Nil until the thread has loaded, or when `messageId` has gone.
    public func replyTarget(_ messageId: String? = nil) -> MessageSummary? {
        guard let id = selection, messages.first?.threadId == id else { return nil }
        if let messageId { return messages.first { $0.id == messageId && !$0.isDraft } }
        return messages.last { !$0.isDraft }
    }

    /// Whether a started reply is the one to bring back for a Reply (or Reply All, `all`) to `message`: made on this
    /// device for that email and mode. A draft without that record starts a new one, and stays in Drafts.
    public func reuses(_ d: Draft, for message: MessageSummary, all: Bool) -> Bool {
        guard let source = d.replyOf else { return false }
        return source == message.id && (d.replyAll ?? false) == all
    }

    /// A reply to the newest message of any thread of the account, such as a row held in the list.
    /// `draftId`: the draft's id, when the caller names it (an alert's reply).
    public func replyDraft(threadId: String, all: Bool = false, messageId: String? = nil, draftId: String? = nil) async -> Draft? {
        guard let found = await newestMessage(threadId, messageId: messageId) else { return nil }
        return reply(to: found.0, body: found.1, thread: threadId, all: all, draftId: draftId)
    }

    private func reply(to last: MessageSummary, body: MessageBody?, thread: String, all: Bool = false, draftId: String? = nil) -> Draft {
        func key(_ email: String) -> String { Self.addressKey(email) }
        let current = Set(identities.map { key($0.email) })
        var me = current
        var to = last.replyTo.isEmpty ? last.from : last.replyTo
        func others(_ list: [EmailAddress]) -> [EmailAddress] { list.filter { !me.contains(key($0.email)) } }
        // A reply to this account's own message goes to whom it went to, then to whom it copied, and to oneself only
        // when there is no one else (a note to self). Incoming mail is answered where its Reply-To says, even here.
        // Only a message this account sent counts as its own: one from a shared address that arrived from someone
        // else is answered like any incoming mail.
        // Sent mail is one's own even from an address since removed from the account: it goes to the original
        // recipients, not back to the retired alias.
        let mine = sentHere(last)
        if mine {
            // A single From is this account's even if since removed: never answered as someone else. Coauthors on a
            // From of several stay recipients.
            if last.from.count == 1 { me.formUnion(last.from.map { key($0.email) }) }
            // Its own recipients, never its Reply-To: that is for answers to it, not a follow-up from here. One is
            // left out as this account only when spelled exactly as its address: `Ops@x` may be someone other than
            // `ops@x`, and a follow-up to a variant of one's own address beats one that skips To for a Cc.
            func exact(_ e: String) -> String { Self.exactKey(e) }
            let mineExact = Set(identities.map { exact($0.email) } + (last.from.count == 1 ? last.from.map { exact($0.email) } : []))
            func othersExact(_ list: [EmailAddress]) -> [EmailAddress] { list.filter { !mineExact.contains(exact($0.email)) } }
            to = othersExact(last.to)
            if to.isEmpty { to = othersExact(last.cc) }
            // A note to self goes to an address the account still has, never a retired one; with none, it has no
            // recipient and nothing goes until one is added.
            let currentExact = Set(identities.map { exact($0.email) })
            if to.isEmpty { to = Array((last.to + last.cc).filter { currentExact.contains(exact($0.email)) }.prefix(1)) }
        }
        if !mine, !others(to).isEmpty { to = others(to) }
        var cc: [EmailAddress] = []
        if all {
            // Everyone else on the message, once each, and never this account's own addresses.
            // On this account's own message, by exact local part, as its recipients were chosen above.
            // Others are told apart by exact spelling (`Ann@x` and `ann@x` may be two people); this account's own
            // addresses on incoming mail are left out however they are spelled, and so is a variant of someone the
            // reply already goes to: a sender listed again in another case is not copied a second time.
            let k: (String) -> String = { Self.exactKey($0) }
            let toFolded = Set(to.map { key($0.email) })
            var seen = Set(to.map { k($0.email) }).union(mine ? Set(identities.map { k($0.email) } + (last.from.count == 1 ? last.from.map { k($0.email) } : [])) : [])
            for a in last.to + last.cc where (mine || !me.contains(key(a.email))) && (mine || !toFolded.contains(key(a.email)))
                && seen.insert(k(a.email)).inserted { cc.append(a) }
        }
        let subject = last.subject.lowercased().hasPrefix("re:") ? last.subject : "Re: \(last.subject)"
        let quoted = fullText(last, body).split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> \($0)" }.joined(separator: "\n")
        let who = last.from.first?.displayName ?? "someone"
        let date = last.receivedAt.formatted(date: .abbreviated, time: .shortened)
        let chosenIdentity = identity(for: last)
        let sig = chosenIdentity.map { signature(for: $0).text } ?? ""
        let quotedBody = "\n\nOn \(date), \(who) wrote:\n\(quoted)\n"
        var d = Draft(identityId: chosenIdentity, to: to, cc: cc, subject: subject,
                      body: Self.appendingSignature(sig, to: quotedBody, isReply: true), inReplyTo: last.messageId,
                      references: last.references + [last.messageId].compactMap { $0 })
        d.replyOf = last.id
        d.replyAll = all
        if let draftId { d.id = draftId }
        replyThreads[d.id] = thread
        return d
    }

    /// The line a forward's copy of the message starts with. What the user writes goes above it.
    public nonisolated static let forwardHeader = "---------- Forwarded message ---------"

    /// A forward of the newest message of the selected thread: its text under a "Forwarded message" header, and its
    /// files sent again by reference to their blobs, so nothing is downloaded. Nil until that thread has loaded.
    public func forwardDraft(messageId: String? = nil) -> Draft? {
        // A message whose files aren't known yet is forwarded once its body is fetched (`forwardDraft(threadId:)`).
        guard let last = replyTarget(messageId), bodies[last.id] != nil || !last.hasAttachment else { return nil }
        return forward(last, body: bodies[last.id])
    }

    /// A forward of the newest message of any thread of the account.
    public func forwardDraft(threadId: String, messageId: String? = nil) async -> Draft? {
        guard let found = await newestMessage(threadId, messageId: messageId) else { return nil }
        return forward(found.0, body: found.1)
    }

    private func forward(_ last: MessageSummary, body: MessageBody?) -> Draft {
        let subject = last.subject.lowercased().hasPrefix("fwd:") ? last.subject : "Fwd: \(last.subject)"
        func people(_ list: [EmailAddress]) -> String {
            list.map { a in a.name.map { "\($0) <\(a.email)>" } ?? a.email }.joined(separator: ", ")
        }
        var header = [Self.forwardHeader, "From: \(people(last.from))",
                      "Date: \(last.receivedAt.formatted(date: .complete, time: .shortened))", "Subject: \(last.subject)",
                      "To: \(people(last.to))"]
        if !last.cc.isEmpty { header.append("Cc: \(people(last.cc))") }
        // Files that couldn't be fetched (offline) are named as missing rather than dropped without a word.
        let missing = body == nil && last.hasAttachment ? "\n[Attachments not included: the message couldn't be downloaded.]" : ""
        var d = Draft(identityId: identity(for: last), subject: subject,
                      body: "\n\n" + header.joined(separator: "\n") + "\n\n" + fullText(last, body) + missing + "\n")
        // The forward's copy is text, so images its HTML placed inline (`cid:`) go as files, or they would be lost.
        let files = (body?.attachments ?? []).sorted { $0.index < $1.index }
            .map { DraftAttachment(blobId: $0.blobId, name: $0.name, type: $0.type, size: $0.size) }
        d.attachments = files.isEmpty ? nil : files
        d.forwardOf = last.id
        return d
    }

    /// The newest message each thread's reply answers, all in one read.
    /// The message a quick action would answer in each thread now, by thread id, for `send(_:on:expected:)`.
    public func newestSourceIds(_ threadIds: [String]) -> [String: String] {
        Dictionary(newestSources(threadIds).map { ($0.0, $0.1.id) }, uniquingKeysWith: { first, _ in first })
    }

    /// The message a quick action would answer in each thread as it is shown: the open thread's newest loaded
    /// message while the reader shows it (`reading`), else the newest the list row shows. A thread with neither on
    /// screen gets no id, so `send(_:on:expected:)` skips it rather than answer a message never shown.
    public func shownSourceIds(_ threadIds: [String], reading: Bool) -> [String: String] {
        var out: [String: String] = [:]
        for t in threadIds {
            if reading, t == selection {
                // A reader still loading shows nothing to answer.
                out[t] = messages.first?.threadId == t ? messages.last { !$0.isDraft }?.id ?? "" : ""
            } else {
                out[t] = rows.first { $0.id == t }?.shownId ?? ""
            }
        }
        return out
    }

    private static func changedSince(_ q: QuickAction) -> String {
        "\(q.name): the conversation's newest message isn't the one shown, so nothing was sent. Open it and run it again."
    }

    private func newestSources(_ threadIds: [String]) -> [(String, MessageSummary)] { newestSourcesAndInbox(threadIds).0 }

    /// The newest answerable message of each thread and the threads' inbox messages, in one read: Mark Done after a
    /// bulk send archives only these, never a reply that arrives while the batch is sending.
    private func newestSourcesAndInbox(_ threadIds: [String]) -> ([(String, MessageSummary)], Set<String>) {
        (try? context.mail.read { db in
            let hideOrders = excludingOrders && !(threadIds.count == 1 && threadIds.first == pinned)
            let sources = try threadIds.compactMap { t in
                let messages = try db.messages(inThread: t)
                return messages.last { !$0.isDraft && (!hideOrders || $0.orderId == nil) }.map { (t, $0) }
            }
            return (sources, try db.inboxEmailIds(inThreads: threadIds, excludingOrders: hideOrders))
        }) ?? ([], [])
    }

    /// A message's body, downloaded first when the stored one isn't current. The open thread's is used only when the
    /// stored body is current, not an older one still shown while the whole message is fetched.
    private func body(of last: MessageSummary, requireCurrent: Bool = false) async -> MessageBody? {
        let mail = context.mail
        let stored = (try? mail.read { try $0.body(last.id) }) ?? nil
        if !requireCurrent, stored?.isCurrent == true, let b = bodies[last.id] { return b }
        if stored?.isCurrent != true { try? await context.fetchBody(last.id) }
        return await Task.detached { () -> MessageBody? in
            guard let body = try? mail.read({ try $0.body(last.id) }), !requireCurrent || body.isCurrent else { return nil }
            return body.decode()
        }.value
    }

    /// The newest message of a thread that is not a draft, and its text. The open thread's are loaded already;
    /// another's come from the store, with a body not stored yet, or stored by an older build without its file list,
    /// fetched first (offline, the preview or the older body stands in).
    /// `messageId`: that message of the thread (the one a row shows, say) rather than its newest.
    private func newestMessage(_ threadId: String, messageId: String? = nil) async -> (MessageSummary, MessageBody?)? {
        let mail = context.mail
        func pick(_ list: [MessageSummary]) -> MessageSummary? {
            if let messageId { return list.first { $0.id == messageId && !$0.isDraft } }
            return list.last { !$0.isDraft && (!excludingOrders || threadId == pinned || $0.orderId == nil) }
        }
        // The open thread's body, unless it is an older one still shown while the whole message is fetched.
        if messages.first?.threadId == threadId, let last = pick(messages), bodies[last.id] != nil,
           (try? mail.read({ try $0.body(last.id) }))??.isCurrent == true {
            return (last, bodies[last.id])
        }
        guard let last = pick((try? mail.read({ try $0.messages(inThread: threadId) })) ?? []) else { return nil }
        let stored = (try? mail.read { try $0.body(last.id) }) ?? nil
        if stored?.isCurrent != true { try? await context.fetchBody(last.id) }
        let body = await Task.detached { (try? mail.read { try $0.body(last.id) })??.decode() }.value
        return (last, body)
    }

    /// The message a quick action sends for a thread, saved as a draft: a forward to its recipients or a reply
    /// with its text, from its identity. Nil when the thread has no message to answer.
    /// With `expected`, the message the user chose it on: a newer one arrived since leaves nothing made.
    public func draft(for q: QuickAction, threadId: String, expected: String? = nil) async -> Draft? {
        guard let found = await newestMessage(threadId) else { return nil }
        if let expected, found.0.id != expected {
            lastError = Self.changedSince(q)
            return nil
        }
        var d = quickDraft(q, found.0, found.1, threadId: threadId)
        // A From the action names and the account no longer has is kept, so the composer says it was removed and
        // nothing is sent from another address in its place.
        if let id = q.identityId { d.identityId = id }
        save(d)
        return d
    }

    private func quickDraft(_ q: QuickAction, _ last: MessageSummary, _ body: MessageBody?, threadId: String) -> Draft {
        var d: Draft
        switch q.kind {
        case .forward:
            d = forward(last, body: body)
            d.to = q.to
        case .reply:
            d = reply(to: last, body: body, thread: threadId)
        }
        let text = q.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { d.body = text + d.body }
        return d
    }

    /// Runs a quick action that sends on its own on each thread, then marks the sent ones done if it says so. Nobody
    /// reviews what goes, so a forward goes only with the whole message and its files, and only from the identity the
    /// action names: otherwise nothing is saved or sent for that thread, and the error says why.
    /// With `expected` (thread id to the message shown when the user chose it, as `newestSourceIds` gives), a thread
    /// whose newest message has changed since is skipped, so nobody gets an answer the user never saw a cause for.
    public func send(_ q: QuickAction, on ids: [String], expected: [String: String]? = nil) async {
        if let id = q.identityId, !identities.contains(where: { $0.id == id }) {
            lastError = "\(q.name): its From address is no longer on this account. Pick another in the quick action."
            return
        }
        let mail = context.mail
        var sent: [String] = []
        var sendsByThread: [String: SendIntent] = [:]
        // Every answered message is fixed in one read before any await, so mail arriving meanwhile never changes who
        // gets one.
        let (sources, inbox) = newestSourcesAndInbox(ids)
        for (id, last) in sources {
            if let expected, expected[id] != last.id {
                lastError = Self.changedSince(q)
                continue
            }
            var body = await body(of: last)
            if q.kind == .forward {
                // Checked and composed from one read of the store, so a body stored meanwhile can't change what goes.
                let stored = await Task.detached { (try? mail.read { try $0.body(last.id) }) ?? nil }.value
                guard let stored, stored.isCurrent, case let whole = stored.decode(), !whole.truncated else {
                    lastError = "\(q.name): the whole message could not be downloaded, so nothing was sent. Try again online."
                    continue
                }
                body = whole
            }
            var d = quickDraft(q, last, body, threadId: id)
            if let identity = q.identityId { d.identityId = identity }
            // One that can't go is not saved: nothing is left behind in Drafts.
            guard d.hasRecipients else {
                lastError = "\(q.name): \(Self.describe(SendError.noRecipients))"
                continue
            }
            guard d.identityId != nil else {
                lastError = "\(q.name): \(Self.describe(SendError.noIdentity))"
                continue
            }
            if let intent = await submit(d, label: q.name), intent.state == .submitted || intent.state == .queued {
                sent.append(id)
                sendsByThread[id] = intent
            }
        }
        if q.thenDone, !sent.isEmpty {
            let context = context
            leaving(sent) { try await context.archive(threadIds: sent, only: inbox, afterSending: sendsByThread) }
        }
    }

    /// The thread each reply opened here answers, by draft id.
    private var replyThreads: [String: String] = [:]

    /// The thread a reply answers, for bringing it back and for Send and Done: only one opened here or that records
    /// its email, never a match by Message-ID, which another thread can share. A draft with neither only sends.
    public func repliedThread(_ d: Draft) -> String? {
        if let t = replyThreads[d.id] { return t }
        if let source = d.replyOf { return threadContaining(source) }
        // An adopted server draft that replies to a thread remembers its thread via its server email id across relaunches.
        guard let serverId = d.serverEmailId, d.inReplyTo != nil || !d.references.isEmpty else { return nil }
        return threadContaining(serverId)
    }

    /// A forward can finish its source conversation, but Reply must never resume a forward as a reply.
    func sourceThread(_ d: Draft) -> String? {
        if let source = d.forwardOf { return threadContaining(source) }
        return repliedThread(d)
    }

    private func threadContaining(_ id: String) -> String? {
        if let t = messages.first(where: { $0.id == id })?.threadId { return t }
        if let t = replyOfThreads[id] { return t }
        let t = (try? context.mail.read { try String.fetchOne($0, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [id]) }) ?? nil
        if let t { replyOfThreads[id] = t }
        return t
    }

    /// The thread of each email a draft answers, as read from the store.
    @ObservationIgnored private var replyOfThreads: [String: String] = [:]

    public func save(_ d: Draft) {
        // Here at once, before the store's write comes back: a composer reopened meanwhile starts from this text.
        if !isSending(d.id) {
            if let i = drafts.firstIndex(where: { $0.id == d.id }) { drafts[i] = d } else { drafts.insert(d, at: 0); remarkDrafts() }
        }
        draftSubjects[d.id] = d.subject
        perform { try await self.context.saveDraftLocally(d) }
    }

    /// Saves to the server once the saves asked for so far are stored, so it never uploads an older text.
    public func pushDraft(_ id: String) {
        let saved = lastOperation
        Task {
            await saved?.value
            _ = try? await context.syncDraft(id)
        }
    }

    /// Marks the draft discarded in turn with the other operations; removing its server copies runs after, outside
    /// that queue, so a slow server holds up nothing else (offline, the next sync does it).
    public func discard(_ id: String) {
        if let removed = drafts.first(where: { $0.id == id }) {
            if let emailId = removed.serverEmailId { unavailableServerDraftIds.insert(emailId) }
            unavailableServerDraftIds.formUnion(removed.staleEmailIds)
        }
        drafts.removeAll { $0.id == id }
        remarkDrafts()
        draftSubjects[id] = nil
        perform { try await self.context.discardDraftLocally(id) }
        let marked = lastOperation
        Task {
            await marked?.value
            _ = try? await context.syncDraft(id)
        }
    }

    /// Saves the latest text, then sends once. `label` names what was sent in the notice, such as a quick action.
    /// True when the composer closes: the server took it, it waits to go, or it may have gone (the decision is the
    /// user's, in `SendIssuesView`). A send the server refused leaves the composer open with the reason.
    public func send(_ d: Draft, label: String? = nil) async -> Bool {
        guard let state = await submit(d, label: label)?.state else { return false }
        return state != .failed
    }

    private var rollupLane: String?
    private var rollupRead: Task<Void, Never>?
    private var rollupCache: [String: [RollupGroup]] = [:]
    private var pendingRollupChanges: Set<String> = []
    private var needsRollupPage = false

    /// Coalesce sync bursts and never evaluate rules from the UI actor.
    public func reloadRollups() {
        rollupRead?.cancel()
        let laneId: String? = if case .lane(let id) = selectedMailbox { id } else { nil }
        if laneId != rollupLane || rollupLane == nil {
            let split = laneId.flatMap { id in try? context.mail.read { try $0.lanes().first { $0.id == id } } }
            orderLane = split?.showsOrders == true ? laneId : nil
            if let orderLane {
                // There is no cached order snapshot on a cold switch. Wait for the paired groups.
                rollupCache[orderLane] = nil
            } else {
                if !orders.isEmpty { orders = [] }
                excludingOrders = false
            }
            if orderLane == nil && split?.rollups.contains(where: { $0.enabled }) != true {
                rollupLane = nil
            } else if laneId != rollupLane {
                rollupLane = laneId
                rollups = laneId.flatMap { rollupCache[$0] } ?? []
                pendingRollupChanges.removeAll()
                needsRollupPage = false
            }
        }
        guard let lane = rollupLane else {
            rollups = []
            pendingRollupChanges.removeAll()
            needsRollupPage = false
            return
        }
        let ctx = context, withOrders = orderLane == lane
        rollupRead = Task { [weak self] in
            await Task.yield()
            guard !Task.isCancelled else { return }
            let (orders, groups) = await Task.detached(priority: .userInitiated) {
                // If the order projection fails, leave normal mail visible.
                let orders = withOrders ? try? ctx.orderRollups() : nil
                return (orders, ctx.rollupGroups(inLane: lane, excludingOrders: orders != nil))
            }.value
            guard !Task.isCancelled, let self, self.selectedMailbox == .lane(lane) else { return }
            let old = self.hiddenRollupIds, ids = self.pendingRollupChanges
            let visibilityChanged = self.excludingOrders != (orders != nil)
            self.excludingOrders = orders != nil
            if self.orders != (orders ?? []) { self.orders = orders ?? [] }
            self.pendingRollupChanges.removeAll()
            self.rollupCache[lane] = groups
            if self.rollups != groups { self.rollups = groups }
            if self.needsRollupPage || visibilityChanged || old != self.hiddenRollupIds {
                self.needsRollupPage = false
                self.reloadList(refreshGroups: false)
                if let s = self.selection, ids.contains(s) { self.reloadThread() }
            } else if !ids.isEmpty {
                self.patch(ids)
            }
        }
    }

    func settleRollups() async { await rollupRead?.value }

    public func archiveOrder(_ order: OrderRollup) {
        guard access.canDismiss, order.active else { return }
        perform { self.done(try await self.context.archiveOrder(order)) }
    }

    public func restoreOrder(_ order: OrderRollup) {
        guard access.canDismiss, order.canRestore else { return }
        perform { self.done(try await self.context.restoreOrder(order)) }
    }

    public func markOrderRead(_ order: OrderRollup) {
        guard access.mayMarkRead, order.unread else { return }
        perform { self.done(try await self.context.markOrderRead(order)) }
    }

    func setOrderMessage(_ message: PurchaseOrder.Message, read: Bool, automatic: Bool = false) {
        guard access.mayMarkRead else { return }
        perform {
            let change = try await self.context.setSeen(threadIds: [message.threadId], read, only: [message.emailId])
            if !automatic { self.done(change) }
        }
    }

    public func nameOrder(_ order: OrderRollup, name: String?) {
        perform {
            try await self.context.nameOrder(order.id, name: name)
            self.reloadRollups()
        }
    }

    public func reloadDevRollups() { reloadRollups() }

    public func clearRollup(threadIds: [String]) {
        guard case .lane(let lane) = selectedMailbox, !threadIds.isEmpty else { return }
        let ctx = context, displayed = rollups
        perform {
            let undo = try await ctx.move(threadIds: threadIds, toRole: "trash", rollup: (displayed, lane))
            self.done(undo)
            self.reloadRollups()
        }
    }

    public func clearDevRollup(threadIds: [String]) { clearRollup(threadIds: threadIds) }

    /// Cancels an active `HOLDFOR` delayed send and reopens its draft in the composer.
    public func undoPendingSend(reopen: @escaping (Draft) -> Void) {
        guard let pending = undoSend else { return }
        undoSend = nil
        let ctx = context
        Task {
            do {
                if let restored = try await ctx.cancelAndReopen(submissionId: pending.submissionId, emailId: pending.emailId,
                                                                draft: pending.draft) {
                    reloadWork()
                    show(notice: restored.serverEmailId == nil ? "Send canceled. The copy in Sent couldn't be moved." : "Send canceled")
                    reopen(restored)
                } else {
                    show(notice: "Already sent")
                }
            } catch {
                lastError = Self.describe(error)
            }
        }
    }

    /// How the send ended, nil when it never started (no recipients, say: `lastError` says why).
    private func submit(_ d: Draft, label: String?, sendAt: Date? = nil, remindIfNoReply: Date? = nil,
                        onSaved: (() -> Void)? = nil,
                        markingDone: (thread: String, inbox: Set<String>)? = nil) async -> SendIntent? {
        await lastOperation?.value
        guard !isSending(d.id) else { lastError = Self.describe(SendError.alreadySending); return nil }
        if label == nil { submitting.insert(d.id) }
        var handedOff = false
        var previewed: String?
        var outcome: SendIntent?
        defer {
            if let thread = previewed {
                // Finish in order with any manual move. A late response must never navigate again.
                perform { [outcome] in
                    defer { self.patch([thread]) }
                    self.done(try await self.context.finishDone(draftId: d.id, thread: thread, intent: outcome))
                }
            }
            submitting.remove(d.id)
            reloadWork()
        }
        do {
            guard try await context.saveDraftLocally(d) else { throw SendError.noDraft }
            if let (thread, inbox) = markingDone {
                try await context.previewDone(draftId: d.id, thread: thread, inbox: inbox)
                previewed = thread
                // The store event may still be queued when the composer closes.
                patch([thread])
            }
            if label == nil {
                latestSend = d.id
                undoSend = nil
            }
            if let onSaved {
                reloadWork()
                handedOff = true
                onSaved()
            }
            let delay = (label == nil && sendAt == nil && undoSendSeconds > 0) ? undoSendSeconds : nil
            let intent = try await context.send(draftId: d.id, holdFor: delay, sendAt: sendAt, remindIfNoReply: remindIfNoReply)
            outcome = intent
            switch intent.state {
            case .queued:
                // Nothing has gone out: it waits here and goes once the server is in reach.
                replyThreads[d.id] = nil
                show(notice: label.map { "\($0): will send when you're online" } ?? "Will send when you're online")
            case .submitted:
                replyThreads[d.id] = nil
                if let sendAt {
                    reloadScheduledSends()
                    if remindIfNoReply != nil { reloadSnoozed() }
                    show(notice: "Scheduled for \(RowDate.when(sendAt))")
                } else if let delay, let subId = intent.submissionId, await context.maxDelayedSend() >= delay {
                    if remindIfNoReply != nil { reloadSnoozed() }
                    guard latestSend == d.id else { break }
                    let pending = PendingUndoSend(id: intent.id, submissionId: subId, emailId: intent.emailId, draft: d)
                    undoSend = pending
                    Task { [weak self, id = intent.id] in
                        try? await Task.sleep(for: .seconds(delay))
                        if self?.undoSend?.id == id { self?.undoSend = nil }
                    }
                } else {
                    if remindIfNoReply != nil { reloadSnoozed() }
                    // With the outbound extension the server reports the outcome later (`SendIssuesView`).
                    let pending = (try? context.work.intents().contains { $0.id == intent.id }) == true
                    show(notice: label.map { "\($0): \(pending ? "sending…" : "sent")" } ?? (pending ? "Sending…" : "Sent"))
                }
            case .failed:
                let reason = (label.map { "\($0): " } ?? "") + "Not sent: \(intent.error ?? "the server refused it")"
                if handedOff { show(notice: reason) } else { lastError = reason }
            case .unknown, .sending, .held:
                replyThreads[d.id] = nil
            }
            return intent
        } catch {
            if handedOff { sendProblem = "Check Drafts and Sent. \(Self.describe(error))" }
            else { lastError = Self.describe(error) }
            return nil
        }
    }

    /// Show the source in Done as soon as the reply is saved. A new message only sends.
    public func sendAndDone(_ d: Draft) async -> Bool {
        await sendComposed(d, done: true, onSaved: nil)
    }

    func sendComposed(_ d: Draft, done: Bool, sendAt: Date? = nil, remindIfNoReply: Date? = nil, onSaved: (() -> Void)?) async -> Bool {
        // Capture before the first await. New mail in this conversation stays in the inbox.
        var target: (thread: String, inbox: Set<String>)?
        if done, access.canDismiss, let thread = sourceThread(d),
           let inbox = try? context.inboxEmailIds(threadIds: [thread], excludingOrders: excludingOrders && thread != pinned), !inbox.isEmpty {
            target = (thread, inbox)
        }
        guard let intent = await submit(d, label: nil, sendAt: sendAt, remindIfNoReply: remindIfNoReply,
                                        onSaved: onSaved, markingDone: target) else { return false }
        return intent.state != .failed
    }

    /// Send Again. A new submission goes out, so it runs outside the queue of local operations.
    public func resend(_ intent: SendIntent) {
        let previous = lastOperation
        Task {
            await previous?.value
            do { _ = try await context.resend(intentId: intent.id) } catch { lastError = Self.describe(error) }
        }
    }

    public func dismiss(_ intent: SendIntent) {
        perform { try await self.context.dismiss(intentId: intent.id) }
    }

    /// Takes a waiting send back and returns its draft to edit. Nil when it has already started going out.
    public func withdraw(_ intent: SendIntent) async -> Draft? {
        await lastOperation?.value
        guard (try? await context.withdraw(intentId: intent.id)) == true else {
            show(notice: "Already sending")
            return nil
        }
        reloadWork()
        return try? context.work.draft(intent.draftId)
    }

    /// Runs account operations one after another, in the order they were asked for: a save and then a
    /// discard of the same draft must reach the context in that order.
    private var lastOperation: Task<Void, Never>?

    private func perform(_ op: @escaping @MainActor () async throws -> Void) {
        let previous = lastOperation
        lastOperation = Task {
            await previous?.value
            do { try await op() } catch { lastError = Self.describe(error) }
        }
    }

    /// Waits until every operation asked for so far has run. For tests.
    func settle() async { await lastOperation?.value }

    static func describe(_ error: Error) -> String {
        switch error {
        case SendError.alreadySending: return "This message is already being sent."
        case SendError.noRecipients: return "Add a recipient."
        case SendError.noDraft: return "This draft is no longer available. Copy your edits to a new message."
        case SendError.permissionDenied: return "This account no longer allows this action."
        case SendError.noIdentity: return "This account has no sending identity."
        case SendError.fromRemoved: return "The From address is no longer on this account. Pick another."
        case SendError.draftNotSaved(let why): return "The draft could not be saved to the server: \(why)"
        case let e as JMAPError where e.isOffline: return "You're offline."
        case JMAPError.unauthorized: return "Sign-in expired."
        default: return error.localizedDescription
        }
    }
}
