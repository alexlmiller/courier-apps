import Foundation
import Synchronization

/// What an account tells its views. Views then read the store again for exactly what changed.
public enum AccountEvent: Sendable, Equatable {
    case threadsChanged(Set<String>)
    case mailboxesChanged
    case identitiesChanged
    /// The lane definitions, or what they depend on (mailbox names, identities), changed: every lane list.
    case lanesChanged
    case draftsChanged
    case sendsChanged
    /// Tracked sends or their opens changed (design.md "Send and open tracking").
    case opensChanged
    case quickActionsChanged
    case calendarChanged
    /// The calendar's settings (`CalendarSettings`) changed here or on another device.
    case calendarSettingsChanged
    case calendarFeedsChanged
    /// A calendar change was refused or lost to an edit elsewhere, and was taken back: the text says which.
    case calendarChangeUndone(String)
    /// The server's `PushDevice` records changed: this device's registration may be gone and need making again.
    case pushDevicesChanged
    case accessChanged
    case activityChanged
    case collaborationChanged
    /// The server's `MarketingDigest` changed (new daily recap or dismissed on another device).
    case marketingDigestChanged
    case status(SyncStatus)
}

public enum SyncStatus: Sendable, Equatable {
    case idle
    case syncing(String)
    case offline(String)
    case signedOut
    case failed(String)
}

/// Fans events out to every subscriber. Unbounded: a dropped `threadsChanged` would leave a row stale
/// for good, and a large change set is one event that makes the list reload.
final class EventHub: Sendable {
    private let subscribers = Mutex<[UUID: AsyncStream<AccountEvent>.Continuation]>([:])

    func stream() -> AsyncStream<AccountEvent> {
        let (stream, continuation) = AsyncStream<AccountEvent>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        subscribers.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in self?.subscribers.withLock { _ = $0.removeValue(forKey: id) } }
        return stream
    }

    func send(_ event: AccountEvent) {
        for c in subscribers.withLock({ Array($0.values) }) { c.yield(event) }
    }

    /// Ends every stream, so subscribers' loops finish when the account closes.
    func finish() {
        for c in subscribers.withLock({ Array($0.values) }) { c.finish() }
    }
}

/// One account's sealed context: its stores, sync and outbox. It is the only writer of its
/// databases (design.md "Architecture", rule 2). A login owns its credential and socket.
public actor AccountContext {
    public nonisolated let id: String
    public nonisolated let mail: MailStore
    public nonisolated let work: WorkStore
    /// Downloaded attachments: inside `cache/`, so never backed up.
    public nonisolated let files: URL
    nonisolated let client: JMAPClient
    public nonisolated var isShared: Bool { client.sharedAccountId != nil }
    public nonisolated var usesAppPassword: Bool { client.usesAppPassword }
    public nonisolated var isMailOnly: Bool { client.mailOnly }
    public nonisolated var loginSessions: AsyncStream<JMAPSession> { client.loginSessions }
    let hub = EventHub()
    public private(set) var status: SyncStatus = .idle

    var syncTask: Task<Void, Never>?
    var syncAgain = false
    var reviewFlushing = false
    var reviewGeneration = 0
    var collaborationThreads = Set<String>()
    var loadingNoteHistory = Set<String>()
    var retryDelay: Duration = .seconds(2)
    var push: PushConnection?
    var pollTask: Task<Void, Never>?
    var backfillTask: Task<Void, Never>?
    var draftSyncs: [String: Task<Draft?, Error>] = [:]
    var closed = false
    /// The newest app suspend or resume seen (`suspend(step:)`).
    var lifecycleStep = 0
    /// The newest suspend step iOS ran out of background time for (`outOfBackgroundTime`): it starts nothing more.
    var expiredStep = 0
    /// Between `suspend(step:)` and `resume(step:)`: a sync that fails meanwhile schedules no retry.
    var suspended = false
    var sendsInFlight = Set<String>()
    /// Sends the user asked for (`send(draftId:)`, `resend`), cancelled and waited for when the account's removal starts.
    var directSends: [UUID: Task<SendIntent, Error>] = [:]
    /// The newest outbox command each running `flushOutbox` read: commands up to it may be on their way to the server.
    var outboxFlushingThrough: [Int64] = []
    /// Attachment downloads in flight, cancelled on close.
    var downloads: [UUID: Task<URL, Error>] = [:]
    /// When downloaded files were last purged: at most daily, after a sync, so a long-running app purges too.
    var filesPurgedAt: Date?
    var retryTask: Task<Void, Never>?
    /// The earliest a sync may start again, from the server's `Retry-After`: no trigger (a poll, a push, coming to the
    /// foreground) syncs sooner. A sync asked for meanwhile runs then (`deferredSync`).
    var notBefore: ContinuousClock.Instant?
    var deferredSync: Task<Void, Never>?
    var dav: CalDAVClient?
    /// When the calendar last synced, and whether a change signal asked for another run.
    var calendarSyncedAt: Date?
    var calendarDirty = true
    /// When the calendar feeds were last read (`syncCalendarFeeds`).
    var feedsSyncedAt: Date?
    /// The server has no CalDAV: the calendar stays hidden and is not asked again this launch.
    public internal(set) var calendarUnsupported = false
    /// A `flushCalendarChanges` is running, and the change it has on the wire (design.md "Calendar writes").
    var calendarFlushing = false
    var calendarInFlight: Int64?
    /// The last calendar change made here, for Undo (`undoCalendarChange`).
    var lastCalendarUndo: CalendarUndo?
    /// Wakes a sync when a change waiting out a refusal of the moment may go again.
    var calendarRetryTask: Task<Void, Never>?
    /// Sends held at launch because this device was restored from a backup.
    public private(set) var heldAfterRestore = 0
    /// Opened with no grant on this device: nothing reaches the server until `signedInAgain`.
    var awaitingSignIn = false

    /// iPhone files are readable after the first unlock, so background refresh can write while the phone is
    /// locked (design.md "Protection"). A folder's class is inherited by the files SQLite creates in it.
    static var protection: [FileAttributeKey: Any] {
        #if os(iOS)
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        [:]
        #endif
    }

    /// Opens (or creates) the account's stores in `directory`. `signedOut`: this device has no grant for the
    /// account (a backup restored onto a new device, whose Keychain item stayed behind). The account opens with
    /// its local mail and unsent work, shows as signed out, and sends nothing until it is signed in again.
    public init(id: String, directory: URL, client: JMAPClient, signedOut: Bool = false) throws {
        self.id = id
        self.client = client
        calendarUnsupported = client.mailOnly
        awaitingSignIn = signedOut
        if signedOut { status = .signedOut }
        // Owner-only folders: `cache/` holds mail.sqlite and its WAL files and is excluded from backups as a
        // folder, so a WAL file SQLite recreates is excluded too; `work/` holds work.sqlite and is backed up.
        let fm = FileManager.default
        let cache = directory.appending(path: "cache", directoryHint: .isDirectory)
        let workDir = directory.appending(path: "work", directoryHint: .isDirectory)
        let filesDir = cache.appending(path: "files", directoryHint: .isDirectory)
        files = filesDir
        for dir in [directory, cache, workDir, filesDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes(Self.protection.merging([.posixPermissions: 0o700]) { $1 }, ofItemAtPath: dir.path)
        }
        try Self.moveFlatFiles(from: directory, cache: cache, work: workDir)
        var excluded = cache
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        let mailURL = cache.appending(path: "mail.sqlite")
        var mailExisted = fm.fileExists(atPath: mailURL.path)
        work = try WorkStore(path: workDir.appending(path: "work.sqlite").path)
        var opened = try MailStore(path: mailURL.path)
        // A mail cache that mirrors another server account than the restored work (a backup restored over this
        // device's cache) holds that account's mail and unsent triage, which must never reach this one: it is set
        // aside whole, kept for recovery, and the cache starts empty.
        if let workAccount = try work.serverAccountId(),
           let cacheAccount = try opened.read({ try $0.meta(MetaKey.serverAccountId) }), cacheAccount != workAccount {
            opened = try Self.setAsideCache(opened, cache: cache, files: filesDir, account: cacheAccount)
            mailExisted = false
        }
        mail = opened
        if client.sharedAccountId != nil {
            // No optimistic mutation before this login has proved its current role, even with
            // a writable snapshot left by a previous launch.
            let initial = MailboxAccess.initial(shared: true)
            try mail.write { try $0.setMeta("mail.access", String(decoding: JSONEncoder.jmap.encode(initial), as: UTF8.self)) }
        }
        for file in ["mail.sqlite", "mail.sqlite-wal", "mail.sqlite-shm"] {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cache.appending(path: file).path)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: workDir.appending(path: "work.sqlite").path)

        // mail.sqlite is never backed up and work.sqlite is. If work.sqlite carries an install id that
        // mail.sqlite does not, this device was restored: hold every open send for review.
        let workInstall = try work.installId()
        let mailInstall = try mail.read { try $0.meta("install_id") }
        let restored = workInstall != nil && (workInstall != mailInstall || !mailExisted)
        heldAfterRestore = try work.recover(restored: restored)
        let install = mailInstall ?? workInstall ?? UUID().uuidString
        try mail.write { try $0.setMeta("install_id", install) }
        try work.setInstallId(install)
        // The server account is recorded in both stores: work.sqlite carries it through a restore, so restored work
        // is never replayed against another account. Work's wins, since it is what must not reach the wrong one.
        let mailAccount = try mail.read { try $0.meta(MetaKey.serverAccountId) }
        let workAccount = try work.serverAccountId()
        if let account = workAccount ?? mailAccount {
            guard client.pinnedAccountId == nil || client.pinnedAccountId == account else {
                throw JMAPError.badResponse("this store belongs to a different server account")
            }
            if mailAccount != account { try mail.write { try $0.setMeta(MetaKey.serverAccountId, account) } }
            if workAccount == nil { try work.setServerAccountId(account) }
            client.pin(accountId: account)
        }
    }

    /// Moves a mail cache for `account` and its files to `aside-<account>-<time>/` in `cache`, then opens a new one.
    private static func setAsideCache(_ store: MailStore, cache: URL, files: URL, account: String) throws -> MailStore {
        try store.close()
        let fm = FileManager.default
        let safe = String(account.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" })
        let aside = cache.appending(path: "aside-\(safe)-\(Int(Date().timeIntervalSince1970))", directoryHint: .isDirectory)
        try fm.createDirectory(at: aside, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for name in ["mail.sqlite", "mail.sqlite-wal", "mail.sqlite-shm", "files"] {
            let from = cache.appending(path: name)
            if fm.fileExists(atPath: from.path) { try fm.moveItem(at: from, to: aside.appending(path: name)) }
        }
        try fm.createDirectory(at: files, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return try MailStore(path: cache.appending(path: "mail.sqlite").path)
    }

    /// The server's primary mail account id this store mirrors, recorded when the account first reads its session;
    /// nil until then. Readable offline.
    public nonisolated func storedServerAccountId() throws -> String? {
        try mail.read { try $0.meta(MetaKey.serverAccountId) }
    }

    /// Records the server account the session names, the first time; a session naming another is refused
    /// (`JMAPClient.pin(accountId:)`).
    func recordServerAccount() async throws {
        let account = try await client.accountId()
        guard try storedServerAccountId() == nil else { return }
        try work.setServerAccountId(account)
        try mail.write { try $0.setMeta(MetaKey.serverAccountId, account) }
    }

    public nonisolated func events() -> AsyncStream<AccountEvent> { hub.stream() }

    func emit(_ e: AccountEvent) { hub.send(e) }

    func setStatus(_ s: SyncStatus) {
        guard s != status else { return }
        status = s
        emit(.status(s))
    }

    /// Starts syncing, push and the safety-net poll. Safe to call more than once; does nothing once closed.
    public func start() {
        guard !isSample, !closed, !awaitingSignIn else { return }
        requestSync()
        if push == nil, !isMailOnly {
            let p = PushConnection(
                client: client,
                onPushDevice: { [weak self] in await self?.emit(.pushDevicesChanged) },
                onSetting: { [weak self] in await self?.syncSyncedSettings() },
                onMarketingDigest: { [weak self] in await self?.emit(.marketingDigestChanged) }
            ) { [weak self] calendar in
                if calendar { await self?.calendarChanged() }
                await self?.requestSyncIfAwake()
            }
            push = p
            Task { await p.start() }
        }
        if pollTask == nil {
            client.listenForChanges { [weak self] in await self?.shareChanged() }
            pollTask = Task { [weak self] in
                // A cancelled sleep ends the poll: it doesn't sync once more on the way out.
                while (try? await Task.sleep(for: .seconds(60))) != nil {
                    await self?.pollTick()
                }
            }
        }
    }

    private func shareChanged() {
        guard pollTask != nil, status != .signedOut, !Task.isCancelled else { return }
        requestSyncIfAwake()
    }

    /// The safety-net poll. Signed out, it stops asking: a new sign-in or `reconnect()` starts again.
    private func pollTick() async {
        guard status != .signedOut, !closed, !suspended else { return }
        // Membership changes need not change a mail object's state. The login polls for all its shares.
        if !isShared { await client.invalidateSession(republish: false) }
        requestSyncIfAwake()
    }

    /// Stops push and the poll. A `start()` while the old push is closing starts new ones, which this leaves be.
    public func stop() async {
        client.listenForChanges(nil)
        pollTask?.cancel()
        pollTask = nil
        backfillTask?.cancel()
        backfillTask = nil
        let p = push
        push = nil
        await p?.stop()
    }

    /// The app is about to be suspended (iPhone): the poll, push and retries stop, a sync run already going
    /// finishes, queued commands and draft saves go out once (no delta sync), and the WAL is checkpointed, so no
    /// request or file lock is open while suspended. `resume(step:)` undoes it.
    ///
    /// `step` numbers the app's suspends and resumes in the order they happened: one older than a step already
    /// seen is dropped, and a suspend overtaken by a resume stops where it is. Without one, it follows the last.
    public func suspend(step: Int? = nil) async {
        let mine = step ?? lifecycleStep + 1
        guard mine > lifecycleStep else { return }
        lifecycleStep = mine
        suspended = true
        func current() -> Bool { isLifecycleStep(mine) }
        retryTask?.cancel()
        retryTask = nil
        await stop()
        guard current() else { return }
        syncAgain = false
        await waitForSync()
        guard current() else { return }
        // A server that asked to be left alone (`Retry-After`) gets nothing before then, this flush included: the
        // commands and drafts are on this device, and the resume sends them.
        let waitingForServer = notBefore.map { ContinuousClock.now < $0 } ?? false
        if !isSample, syncTask == nil, !waitingForServer {
            // In the sync slot, so a sync asked for meanwhile waits for it instead of flushing alongside.
            let flush = Task { () -> Void in
                await self.suspendFlush(mine)
                // A sync asked for outright while the flush held the slot (a notification's Done or Mark Read, or a
                // resume that overtook this suspend) runs now, in the slot, so whoever waits for it sees it.
                if self.syncAgain, !self.closed, !Task.isCancelled { await self.syncLoop() }
            }
            syncTask = flush
            await flush.value
            if syncTask == flush { syncTask = nil }
            // A resume that overtook this suspend asked for a sync while the flush held the slot: it runs now. A later
            // suspend that overtook it too leaves it to its own resume.
            if syncAgain, !current(), !suspended {
                syncAgain = false
                requestSync()
            }
        }
        for t in draftSyncs.values { _ = try? await t.value }
        guard current() else { return }
        try? mail.checkpointNow()
    }

    /// A suspend's one pass: queued commands, then draft saves. A server that asks to wait (`Retry-After`), on either,
    /// is recorded like a sync's, and nothing more goes out this pass.
    private func suspendFlush(_ step: Int) async {
        if isShared {
            do { try await refreshAccountAccess() } catch { return }
        }
        do {
            try await flushOutbox()
            if isShared, isLifecycleStep(step) { try await flushCollaborationNotes() }
        } catch let JMAPError.busy(retryAfter) {
            waitForServer(retryAfter)
            return
        } catch {}
        guard isLifecycleStep(step) else { return }
        do {
            try await reconcileDrafts()
        } catch let JMAPError.busy(retryAfter) {
            waitForServer(retryAfter)
        } catch {}
    }

    /// Back in the foreground after `suspend(step:)`: push and the poll start again, and a sync runs. A step
    /// older than one already seen is dropped.
    public func resume(step: Int? = nil) async {
        let mine = step ?? lifecycleStep + 1
        guard mine > lifecycleStep else { return }
        lifecycleStep = mine
        suspended = false
        start()
        await reconnect()
    }

    /// iOS is out of background time: what a suspend still has out is cancelled, then the WAL is checkpointed. `step`:
    /// the suspend that ran out; a resume since leaves what it started alone.
    public func outOfBackgroundTime(step: Int? = nil) {
        if let step { guard step >= lifecycleStep else { return } }
        expiredStep = max(expiredStep, step ?? lifecycleStep)
        syncTask?.cancel()
        for t in draftSyncs.values { t.cancel() }
        try? mail.checkpointNow()
    }

    /// The account is being removed: sync, push, the poll, retries and draft saves stop, and nothing starts
    /// again. A composer still open saves and sends nothing more (`saveDraftLocally`, `syncDraft`). The credential still works, so this device's grant can be revoked before `close()`.
    public func stopWork() async {
        closed = true
        await stop()
        syncAgain = false
        retryTask?.cancel()
        retryTask = nil
        deferredSync?.cancel()
        deferredSync = nil
        syncTask?.cancel()
        for t in draftSyncs.values { t.cancel() }
        for t in downloads.values { t.cancel() }
        await drainSends()
        await waitForSync()
    }

    /// Stops all work and closes both databases, before the account's files are deleted.
    public func close() async throws {
        // Closed first: a sign-in finishing meanwhile neither stores its credential nor starts anything.
        closed = true
        await client.endSession()
        if !isShared { await client.credentials.close() }
        await stop()
        syncAgain = false
        retryTask?.cancel()
        retryTask = nil
        deferredSync?.cancel()
        deferredSync = nil
        syncTask?.cancel()
        for t in draftSyncs.values { t.cancel() }
        for t in downloads.values { t.cancel() }
        await drainSends()
        await waitForSync()
        for t in draftSyncs.values { _ = try? await t.value }
        hub.finish()
        (client.transport as? URLSessionTransport)?.invalidate()
        try mail.close()
        try work.pool.close()
    }

    /// A new sign-in for this account after it was signed out: the credential is stored and used, and sync,
    /// push and the poll start again.
    public func signedInAgain(with credential: Credential) async throws {
        guard !closed, !isShared else { throw CancellationError() }
        let superseded = await client.credentials.current.clientId
        try await client.credentials.replace(with: credential)
        await client.invalidateSession()
        // The grant this one replaces, if the server still has it, goes too: one grant per device.
        if let superseded, superseded != credential.clientId {
            let client = client
            Task {
                await client.signOutThisDevice(clientId: superseded)
                // The old grant may still have owned the same push token when sign-in finished.
                await client.publishLoginSession()
            }
        }
        guard !closed else { throw CancellationError() }
        awaitingSignIn = false
        setStatus(.idle)
        start()
        await reconnect()
    }

    /// The login has confirmed membership with a valid credential, including after signing in again.
    public func membershipConfirmed() {
        guard isShared, !closed else { return }
        if status == .signedOut { setStatus(.idle) }
        requestSyncIfAwake()
    }

    /// Pulls client-synced settings (`courier.lanes`, `courier.calendar.settings`, `courier.quickActions`)
    /// from the server (or pushes pending local edits). Called on Setting push, launch, refresh, and reconnect.
    public func syncSyncedSettings() async {
        guard !isMailOnly, !closed, !suspended, !awaitingSignIn, status != .signedOut else { return }
        await syncLanesFromServer()
        await syncCalendarSettingsFromServer()
        await syncQuickActionsFromServer()
    }

    /// Called when the network comes back or the app becomes active. Suspended, it does nothing: the resume reconnects.
    public func reconnect() async {
        guard !isSample, !suspended else { return }
        retryDelay = .seconds(2)
        await push?.reconnectNow()
        requestSyncIfAwake()
        if status != .signedOut {
            Task { await self.syncSyncedSettings() }
        }
    }

    /// A refresh the user asked for (⇧⌘R): a reconnect whose sync also runs the calendars, due or not.
    public func refresh() async {
        guard !isSample else { return }
        await client.invalidateSession()
        calendarChanged()
        await reconnect()
    }

    /// A sync from a trigger of its own (push, the poll, a retry, the network coming back), which waits while the app
    /// is suspended: its resume syncs. A sync asked for outright (`requestSync`), such as a notification action's, runs.
    func requestSyncIfAwake() {
        guard !suspended else { return }
        requestSync()
    }

    /// Runs flush and delta sync once, coalescing requests that arrive meanwhile.
    public func requestSync() {
        guard !isSample, !closed, !awaitingSignIn else { return }
        if let notBefore, ContinuousClock.now < notBefore {
            // The server asked to be left alone until then: the sync waits for it.
            if deferredSync == nil {
                deferredSync = Task { [weak self] in
                    try? await Task.sleep(until: notBefore, clock: .continuous)
                    guard !Task.isCancelled else { return }
                    await self?.runDeferredSync()
                }
            }
            return
        }
        if syncTask != nil {
            syncAgain = true
            return
        }
        syncTask = Task { await self.syncLoop() }
    }

    private func runDeferredSync() {
        deferredSync = nil
        // Suspended: the resume syncs.
        guard !suspended else { return }
        requestSync()
    }

    /// Automatic draft uploads (a composer's idle timer) wait: suspended, closing, or the server asked to be left alone
    /// (`Retry-After`). The draft is saved on this device; the resume or the next sync uploads it.
    public var holdsAutomaticUploads: Bool {
        isSample || suspended || closed || (notBefore.map { ContinuousClock.now < $0 } ?? false)
    }

    /// The suspend or resume `step` is still the newest, the account is open, and iOS has not run out of background
    /// time for it.
    func isLifecycleStep(_ step: Int) -> Bool { !closed && lifecycleStep == step && expiredStep < step }

    /// Records a `Retry-After` the server answered with (at most 5 minutes).
    func waitForServer(_ retryAfter: Int?) {
        let wait = Duration.seconds(min(max(retryAfter ?? 0, 0), 300))
        if wait > .zero { notBefore = .now + wait }
    }

    /// Waits for the current sync run, if any. For tests and drills.
    public func waitForSync() async {
        // A finished task still in the slot is cleared here: its owner may not have run yet to clear it, and awaiting a
        // finished task doesn't give up the actor, so waiting on it again would never let the owner run.
        while let t = syncTask {
            await t.value
            if syncTask == t { syncTask = nil }
        }
    }

    private func syncLoop() async {
        repeat {
            syncAgain = false
            // Stopped (the account closing, or out of background time): it ends here, with no new status or retry.
            if closed || Task.isCancelled { break }
            do {
                setStatus(.syncing("Syncing"))
                try await recordServerAccount()
                try await refreshAccountAccess()
                try await recordFollowUpCapabilities()
                try await flushOutbox()
                if try mail.read({ try $0.meta(MetaKey.emailState) }) == nil {
                    try await firstSync()
                }
                try await deltaSync()
                try await settleSends()
                try await flushOutbox()
                try await reconcileDrafts()
                try await sendQueued()
                // A calendar refusal never fails mail sync; the changes wait for the next run.
                do { try await flushCalendarChanges() } catch is CalDAVClient.Failure { calendarDirty = true }
                // A feed failure, like a calendar one, never fails mail sync.
                do { try await syncCalendarFeeds() } catch JMAPError.unauthorized { throw JMAPError.unauthorized } catch {}
                try await syncCalendarsIfDue()
                // Give drafts, outgoing mail and calendar work priority over a batch of offline answers.
                try? await flushReviewAnswers()
                try? await refreshLegacyOrders()
                purgeFilesIfDue()
                try? await refreshSharedActivity()
                if isShared {
                    try await flushCollaborationNotes()
                    try await refreshCollaboration()
                }
                setStatus(.idle)
                retryDelay = .seconds(2)
                notBefore = nil
                scheduleBodyBackfill()
            } catch _ where closed || Task.isCancelled {
                // What failed was the stop cutting it off: the account isn't offline, and nothing is retried.
                break
            } catch JMAPError.unauthorized {
                setStatus(.signedOut)
                break
            } catch let JMAPError.busy(retryAfter) {
                // Rate limited or overloaded: wait as long as the server asks (at most 5 minutes), not less.
                setStatus(.syncing("Waiting for the server"))
                waitForServer(retryAfter)
                scheduleRetry(atLeast: .seconds(min(max(retryAfter ?? 0, 0), 300)))
                break
            } catch JMAPError.transport(let message), JMAPError.noConnection(let message) {
                setStatus(.offline(message))
                scheduleRetry()
                break
            } catch {
                setStatus(.failed(String(describing: error)))
                scheduleRetry()
                break
            }
        } while syncAgain
        syncTask = nil
    }

    func scheduleRetry(atLeast floor: Duration = .zero) {
        // Suspended: nothing runs until the resume, which syncs anyway. Closed: nothing runs again.
        guard !suspended, !closed else { return }
        let delay = max(retryDelay, floor)
        retryDelay = min(retryDelay * 2, .seconds(60))
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { await self?.requestSyncIfAwake() }
        }
    }

    /// Schedules a low-priority background body backfill for recent Inbox mail on live started accounts.
    private func scheduleBodyBackfill() {
        guard !closed, !suspended, pollTask != nil, backfillTask == nil else { return }
        backfillTask = Task(priority: .utility) { [weak self] in
            if (try? await Task.sleep(for: .seconds(2))) != nil, !Task.isCancelled {
                _ = await self?.backfillRecentInboxBodies()
            }
            await self?.clearBackfillTask()
        }
    }

    private func clearBackfillTask() {
        backfillTask = nil
    }

    /// Uploads a local file to the server's JMAP upload endpoint and returns a `DraftAttachment` ready for a draft.
    public func uploadAttachment(data: Data, name: String, contentType: String) async throws -> DraftAttachment {
        guard !isSample, mailboxAccess().canDraft else { throw SendError.permissionDenied }
        let up = try await client.upload(data: data, contentType: contentType)
        return DraftAttachment(blobId: up.blobId, name: name, type: up.type.isEmpty ? contentType : up.type, size: up.size)
    }

    /// Suggests matching recipient addresses from the local cache (`known_address` + recent emails).
    public nonisolated func suggestRecipients(matching query: String, excluding: Set<String> = [], limit: Int = 6) -> [EmailAddress] {
        (try? mail.read { try $0.suggestRecipients(matching: query, excluding: excluding, limit: limit) }) ?? []
    }

    /// Routine low-priority Dev notifications grouped by sender + kind for the collapsible Dev rollup card.
    /// Configured rollup collections for `laneId`, evaluated from the lane's synced `RollupRule`s.
    public nonisolated func rollupGroups(inLane laneId: String, excludingOrders: Bool = false) -> [RollupGroup] {
        (try? mail.read { try $0.rollupGroups(inLane: laneId, excludingOrders: excludingOrders) }) ?? []
    }

    public nonisolated func devRollupGroups() -> [DevRollupGroup] {
        rollupGroups(inLane: "dev")
    }

    /// Files from before the cache/ and work/ split move into place once. A database's WAL and shared-memory files
    /// go first and its main file last, so while the main file is still in the old place nothing has opened the
    /// new one: a move that fails throws, the account doesn't open, and the next open finishes the move. A store
    /// is never opened empty, or without the WAL that holds its newest transactions.
    private static func moveFlatFiles(from dir: URL, cache: URL, work: URL) throws {
        let fm = FileManager.default
        for (name, to) in [("mail.sqlite", cache), ("work.sqlite", work)] {
            guard fm.fileExists(atPath: dir.appending(path: name).path), !fm.fileExists(atPath: to.appending(path: name).path)
            else { continue }
            for suffix in ["-wal", "-shm", ""] {
                let old = dir.appending(path: name + suffix), new = to.appending(path: name + suffix)
                guard fm.fileExists(atPath: old.path) else { continue }
                // No main file there yet: a leftover beside it belongs to no database.
                if fm.fileExists(atPath: new.path) { try fm.removeItem(at: new) }
                try fm.moveItem(at: old, to: new)
            }
        }
    }
}

enum MetaKey {
    static let emailState = "state.Email"
    static func state(_ type: String) -> String { "state.\(type)" }
    static let firstSyncCursor = "firstsync.cursor"
    static func firstSyncState(_ type: String) -> String { "firstsync.state.\(type)" }
    /// The rowid of the last message the search backfill indexed; absent once it is done.
    static let searchBackfill = "search.backfill"
    /// The server's primary mail account id the store mirrors (`AccountContext.storedServerAccountId`).
    static let serverAccountId = "server.accountId"
}
