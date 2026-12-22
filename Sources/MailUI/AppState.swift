import MailCore
import Network
import PushCrypto
import SwiftUI

/// App-wide state shared by the Mac and iPhone apps: the account list and one model per account
/// (design.md "Accounts"). Each app shows `composer` its own way.
@MainActor @Observable
public final class AppState {
    public let registry: AccountRegistry
    public let incoming = IncomingItems()
    public internal(set) var models: [AccountModel] = []
    @ObservationIgnored var stackPreferences = SharedStackPreferences()
    @ObservationIgnored var pendingStack: String?
    public var currentId: String? {
        willSet { if newValue != currentId { current?.pendingReminder = nil } }
        didSet { if oldValue != currentId { pendingStack = nil } }
    }
    /// The Mac's row height, kept per device (design.md "Density").
    public var density = Density.current { didSet { Density.current = density } }
    /// The draft open in a composer: one at a time, a floating card in the Mac window or a sheet on the iPhone.
    public var composer: OpenDraft? {
        didSet {
            if composer?.id != oldValue?.id {
                composerOpens += 1
                composerMinimized = false
            }
            if composer == nil { composerMinimized = false }
        }
    }
    /// Minimizes the floating Mac composer to a compact pill so the user can switch accounts or use Calendar.
    public var composerMinimized = false
    /// Incremented right before `AppState.send` closes a thread reader so windows know the close was intentional.
    public private(set) var sendClosures = 0
    /// Counts every change of composer, even back to one open before, so work started under one can tell it moved on.
    public private(set) var composerOpens = 0
    /// Between `beginSuspend` and `resumeAll`: an account that opens meanwhile is suspended too.
    public private(set) var inBackground = false
    /// Counts requests for a composer (Reply, Forward, a reviewed quick action, a draft reopened), so one that must
    /// wait for mail to load opens only if no later request came meanwhile.
    public private(set) var composerRequests = 0
    /// Starts a request for a composer that may finish later: compare the result with `composerRequests` then.
    public func requestComposer() -> Int { composerRequests += 1; return composerRequests }
    /// Switches the current account, unless an expanded composer is up: its card would close and reopen from the last
    /// saved copy, not what is typed. A minimized composer flushes first and stays docked.
    @discardableResult public func switchAccount(to id: String) -> Bool {
        guard composer == nil || composerMinimized else { return false }
        if composer != nil { composerSession?.flush() }
        currentId = id
        return true
    }
    /// Updates the device Undo Send delay preference and applies it to every open account model.
    public func setUndoSendSeconds(_ seconds: Int) {
        SendDelaySettings.current = seconds
        for m in models { m.undoSendSeconds = seconds }
    }
    /// Bumped to bring the open composer back into focus, such as `R` on the thread it already answers.
    public private(set) var composerFocus = 0
    /// The composer on screen, for the Send commands in the menu bar.
    public var composerSession: ComposerSession?
    public var loadError: String?
    /// Accounts listed here that couldn't be opened, with why: Settings shows each with Retry.
    public private(set) var unopened: [(record: AccountRecord, reason: String)] = []
    /// ⌘K, or `?` for the key list.
    public var paletteOpen = false
    private let monitor = NWPathMonitor()
    private var online = true
    /// The device has had no network for a moment: not set for the blink of a handover between networks.
    public private(set) var networkDown = false
    private var downTask: Task<Void, Never>?

    public var current: AccountModel? { models.first { $0.id == currentId } ?? models.first }
    /// False until the saved accounts have been opened at launch: until then no account doesn't mean signed out.
    public private(set) var loaded = false
    /// Opening the accounts at launch, which adding one waits for.
    @ObservationIgnored private var launch: Task<Void, Never>?

    /// `preset` opens one account and nothing else: debug builds use it for a synthetic profile.
    public convenience init(preset: (record: AccountRecord, context: AccountContext)? = nil) {
        var root = AccountRegistry.defaultRoot
        #if DEBUG
        // Development builds only: COURIER_DATA_DIR keeps runs away from the real account data.
        if let dir = ProcessInfo.processInfo.environment["COURIER_DATA_DIR"] { root = URL(fileURLWithPath: dir) }
        #endif
        self.init(root: root, preset: preset)
    }

    init(root: URL, preset: (record: AccountRecord, context: AccountContext)? = nil) {
        registry = AccountRegistry(root: root) { id in
            if CourierBuild.pushEnvironment != nil { try PushCrypto.forget(service: CourierBuild.baseID, account: id) }
        }
        MailWebView.prewarm()
        MailWebView.onMailto = { [weak self] url in self?.compose(mailto: url) }
        if let preset {
            let model = AccountModel(record: preset.record, context: preset.context)
            models = [model]
            currentId = preset.record.id
            model.start()
            loaded = true
            return
        }
        let registry = registry
        // Keychain reads and database migrations run off the main thread; the window draws meanwhile.
        launch = Task {
            let opened = await Task.detached(priority: .userInitiated) {
                // Wait for the login to confirm membership before exposing cached shared mail.
                Result { try registry.list().filter { $0.removing != true && !$0.isShared }.map { r in (r, Result { try registry.makeContext(r) }) } }
            }.value
            switch opened {
            case .success(let opened): for (record, result) in opened { open(record, result) }
            // Never taken for an empty list: adding an account would write over the accounts it names.
            case .failure(let error): loadError = "The account list could not be read: \(error)"
            }
            await reopenSampleMail()
            if currentId == nil { currentId = models.first?.id }
            loaded = true
            #if DEBUG
            // Development builds only: add a local server's account without the sign-in form.
            let env = ProcessInfo.processInfo.environment
            if models.isEmpty, let url = env["COURIER_DEV_SESSION_URL"].flatMap(URL.init(string:)), let token = env["COURIER_DEV_TOKEN"] {
                try? await add(sessionURL: url, token: token)
            }
            #endif
            let unfinished = registry.load().filter { $0.removing == true }.map(\.id)
            // Their entries go off in the extension's list before anything else, even if the removal can't finish.
            if !unfinished.isEmpty { await AlertCenter.shared.writeDirectory() }
            let left = await registry.finishRemovals()
            let finished = unfinished.filter { !left.contains($0) }
            for id in finished {
                AccountModel.forgetDefaults(id)
                stackPreferences.forget(id)
            }
            if !finished.isEmpty { await AlertCenter.shared.finishedRemovals(finished) }
            if !left.isEmpty { loadError = "An account's removal didn't finish. It will be tried again at the next launch." }
        }
        // Reconnect only when the network comes back, not on every interface update.
        monitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            let metered = path.isExpensive || path.isConstrained
            Task { @MainActor in
                AttachmentPolicy.metered = metered
                guard let self else { return }
                if up && !self.online { self.reconnectAll() }
                self.online = up
                self.downTask?.cancel()
                if up {
                    self.networkDown = false
                } else if !self.networkDown {
                    self.downTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(2))
                        guard let self, !Task.isCancelled, !self.online else { return }
                        self.networkDown = true
                    }
                }
            }
        }
        monitor.start(queue: .main)
    }

    private func open(_ record: AccountRecord, _ context: Result<AccountContext, Error>) {
        switch context {
        case .success(let context):
            // Opened twice at once (a sign-in during launch): one context per account.
            guard !models.contains(where: { $0.id == record.id }) else {
                Task { try? await context.close() }
                return
            }
            let model = AccountModel(record: record, context: context)
            models.append(model)
            if !record.isShared {
                Task { [weak self, weak model, sessions = context.loginSessions] in
                    for await session in sessions {
                        guard let self, let model else { break }
                        await self.reconcileShares(session, login: model)
                    }
                }
            }
            model.start()
            AlertCenter.shared.opened(model)
            // Opened after the app went to the background (a cold launch's migrations): it stops at once, as the
            // others did.
            if inBackground {
                let step = model.beginSuspend()
                Task { await model.suspend(step: step) }
            }
        case .failure(let error):
            unopened.removeAll { $0.record.id == record.id }
            unopened.append((record, AccountModel.describe(error)))
        }
    }

    /// One observer per login, applying successive membership snapshots in order. Removing a
    /// share never invalidates the login or any other account using its credential.
    private func reconcileShares(_ session: JMAPSession, login: AccountModel) async {
        guard models.contains(where: { $0 === login }) else { return }
        let registry = registry, id = login.id
        do {
            let changes = try await Task.detached {
                try registry.reconcileShares(loginId: id, session: session)
            }.value
            guard models.contains(where: { $0 === login }) else { return }
            stackPreferences.reconcile(login: login.record, shares: changes.active)
            for retired in changes.retired { await remove(retired.id) }
            for share in changes.active {
                guard models.contains(where: { $0 === login }) else { return }
                if let existing = models.first(where: { $0.id == share.id }) {
                    if existing.record != share { existing.record = share }
                    await existing.context.membershipConfirmed()
                    // Replacing the login's grant also replaces its shared registrations.
                    AlertCenter.shared.opened(existing)
                } else if !unopened.contains(where: { $0.record.id == share.id }) {
                    await openShare(share, login: login)
                }
            }
        } catch {
            if models.contains(where: { $0 === login }) { loadError = "Couldn’t update shared mailboxes. \(error.localizedDescription)" }
        }
    }

    private func openShare(_ record: AccountRecord, login: AccountModel) async {
        guard opening[record.id] == nil else { return }
        let registry = registry, owner = login.context
        let task = Task {
            let result = await Task.detached { Result { try registry.makeContext(record, login: owner) } }.value
            guard models.contains(where: { $0 === login }), !removing.contains(record.id) else {
                if case .success(let context) = result { try? await context.close() }
                return
            }
            if case .success = result { unopened.removeAll { $0.record.id == record.id } }
            open(record, result)
        }
        opening[record.id] = task
        await task.value
        opening[record.id] = nil
    }

    /// Tries again to open an account that failed to open at launch.
    public func retryOpen(_ id: String) async {
        guard let record = unopened.first(where: { $0.record.id == id })?.record else { return }
        if let loginId = record.loginId {
            if let login = models.first(where: { $0.id == loginId }) { await openShare(record, login: login) }
            return
        }
        let registry = registry
        let result = await Task.detached(priority: .userInitiated) { Result { try registry.makeContext(record) } }.value
        if case .success = result { unopened.removeAll { $0.record.id == id } }
        open(record, result)
        if currentId == nil { currentId = models.first?.id }
    }

    /// Signs this device in with OAuth (design.md "Accounts"): finds the session from an address, registers this
    /// device, and opens the server's consent page through `authenticate`, which returns the callback URL.
    public func signIn(_ input: String, access: AccessCredential? = nil, authenticate: (URL) async throws -> URL) async throws {
        let sessionURL = try SessionAddress.resolve(input)
        let transport = URLSessionTransport()
        defer { transport.invalidate() }
        let credential = try await Self.authorize(sessionURL, access: access, transport: transport, authenticate: authenticate)
        try await add(sessionURL: sessionURL, credential: credential, transport: transport)
    }

    /// Adds an account with a new credential. One already open for the same user takes it as Sign In Again does
    /// (`adopt`): handed to its context directly, never read back from the Keychain a refresh may write meanwhile, and
    /// only if the server account is still the one its mail came from.
    func add(sessionURL: URL, credential: Credential, transport: HTTPTransport) async throws {
        let check = JMAPClient(sessionURL: sessionURL, credentials: Credentials(credential, transport: transport), transport: transport)
        // The accounts open first, however long their migrations take, so one already listed is found open and takes
        // the grant as Sign In Again does, and no account gets a second writer.
        if !loaded { await launch?.value }
        do {
            let username = try await check.fetchSession().username.lowercased()
            if let model = models.first(where: {
                !$0.record.isShared && !Self.isSample($0.id) && AccountRegistry.sameServer($0.record.sessionURL, sessionURL) && $0.record.username.lowercased() == username
            }) {
                try await Self.adopt(await check.credentials.current, for: model, transport: transport)
                currentId = model.id
                return
            }
            let listed = registry.load()
            // One listed that didn't open keeps its grant: a new one isn't stored over it unchecked.
            if listed.contains(where: { r in !r.isShared && r.removing != true && AccountRegistry.sameServer(r.sessionURL, sessionURL)
                && r.username.lowercased() == username && !models.contains { $0.id == r.id } }) {
                throw JMAPError.badResponse(unopened.last?.reason ?? "this account is listed but could not be opened")
            }
            let record = try await registry.add(sessionURL: sessionURL, credential: await check.credentials.current, transport: transport)
            do {
                try await opened(record)
                guard models.contains(where: { $0.id == record.id }) else {
                    throw JMAPError.badResponse(unopened.first { $0.record.id == record.id }?.reason ?? "the account could not be opened")
                }
            } catch {
                // A new account that couldn't open leaves no entry behind, nor a grant the line below revokes.
                if !listed.contains(where: { $0.id == record.id }), !models.contains(where: { $0.id == record.id }) {
                    try? await registry.remove(record.id, context: nil)
                }
                throw error
            }
        } catch {
            // The grant just made serves no account: it goes, so the device list holds no stray one.
            await check.signOutThisDevice()
            throw error
        }
    }

    /// Opens in progress, by account id: a second open of the same account waits for the first.
    private var opening: [String: Task<Void, Never>] = [:]

    /// Opens an account just added, or, when it was already listed (signed out after a restore, say), gives its
    /// open context the grant the registry stored for it.
    private func opened(_ record: AccountRecord) async throws {
        if let pending = opening[record.id] { await pending.value }
        if let model = models.first(where: { $0.id == record.id }) {
            if let stored = registry.token(for: record.id) {
                try await model.context.signedInAgain(with: Credential.decode(stored))
                AlertCenter.shared.opened(model)
                model.signedInAgain()
            }
        } else {
            let registry = registry
            let task = Task { open(record, await Task.detached { Result { try registry.makeContext(record) } }.value) }
            opening[record.id] = task
            await task.value
            opening[record.id] = nil
        }
        currentId = record.id
    }

    /// A new grant for this device from the server's sign-in page.
    /// When the server is behind Cloudflare Access (so unauthenticated `OAuth.discover` is blocked with
    /// 302/401/403), seamlessly falls back to `/enroll` inside `ASWebAuthenticationSession` to mint both
    /// the device's OAuth grant and its per-device Cloudflare Access Service Token with zero manual setup.
    static func authorize(_ sessionURL: URL, access: AccessCredential? = nil, transport: HTTPTransport, authenticate: (URL) async throws -> URL) async throws -> Credential {
        do {
            let metadata = try await OAuth.discover(sessionURL: sessionURL, transport: transport, access: access)
            let clientId = try await OAuth.register(metadata, deviceName: Device.label, transport: transport, access: access)
            let request = try OAuth.begin(metadata, clientId: clientId)
            let callback = try await authenticate(request.url)
            let code = try OAuth.code(from: callback, for: request)
            return try await OAuth.exchange(code: code, for: request, transport: transport, access: access)
        } catch OAuth.Failure.accessRequired {
            let enroll = try OAuth.beginEnroll(sessionURL: sessionURL, deviceName: Device.label)
            let callback = try await authenticate(enroll.url)
            let sealed = try OAuth.unsealEnroll(from: callback, for: enroll)
            return try await OAuth.exchangeEnrolled(sealed, for: enroll, transport: transport)
        }
    }

    /// Signs a signed-out account in again where it is: same account, same local mail, a new grant. The new
    /// sign-in must reach the same user; another account is refused, not swapped in.
    public func signInAgain(_ account: AccountModel, authenticate: (URL) async throws -> URL) async throws {
        guard let model = models.first(where: { $0.id == (account.record.loginId ?? account.id) }) else { throw CancellationError() }
        let transport = URLSessionTransport()
        defer { transport.invalidate() }
        let existingAccess = await model.context.accessCredential()
        let credential = try await Self.authorize(model.record.sessionURL, access: existingAccess, transport: transport, authenticate: authenticate)
        try await Self.adopt(credential, for: model, transport: transport)
    }

    func replacePassword(_ password: String, for account: AccountModel) async throws {
        guard let model = models.first(where: { $0.id == (account.record.loginId ?? account.id) }),
              model.record.usesAppPassword else { throw CancellationError() }
        let transport = URLSessionTransport()
        defer { transport.invalidate() }
        let access = await model.context.accessCredential()
        let credential = Credential(accessToken: password.trimmingCharacters(in: .whitespacesAndNewlines),
                                    accessClientId: access?.clientId, accessClientSecret: access?.clientSecret)
        try await Self.adopt(credential, for: model, transport: transport)
    }

    static func adopt(_ credential: Credential, for model: AccountModel, transport: HTTPTransport) async throws {
        let check = JMAPClient(sessionURL: model.record.sessionURL, credentials: Credentials(credential, transport: transport), transport: transport)
        do {
            let session = try await check.fetchSession()
            // The same user, and the same account on the server as the local mail came from.
            guard !model.record.isShared, model.record.usesAppPassword == credential.usesAppPassword,
                  session.username.lowercased() == model.record.username.lowercased(),
                  model.record.serverAccountId.map({ $0 == session.mailAccountId }) ?? true,
                  try model.context.storedServerAccountId().map({ $0 == session.mailAccountId }) ?? true
            else { throw OAuth.Failure.otherAccount(session.username) }
            // The check may have refreshed the pair, which ends the one it started with.
            try await model.context.signedInAgain(with: await check.credentials.current)
            AlertCenter.shared.opened(model)
            model.signedInAgain()
        } catch {
            // The grant just made serves no account: it goes, so the device list holds no stray one.
            await check.signOutThisDevice()
            throw error
        }
    }

    public func add(sessionURL: URL, token: String, access: AccessCredential? = nil) async throws {
        let transport = URLSessionTransport()
        defer { transport.invalidate() }
        let cred = Credential(
            accessToken: token,
            accessClientId: access?.clientId,
            accessClientSecret: access?.clientSecret
        )
        try await add(sessionURL: sessionURL, credential: cred, transport: transport)
    }

    private(set) var removing: Set<String> = []
    public internal(set) var openingSample = false

    /// Removes an account and its local mail. On failure the account stays hidden and marked for removal. If it can't
    /// be marked, nothing is done: it stays open and signed in.
    public func remove(_ id: String) async {
        guard removing.insert(id).inserted else { return }
        defer { removing.remove(id) }
        let sample = id == Self.sampleAccountId
        // Marked first, so a quit from here on finishes the removal at the next launch (`finishRemovals`).
        if !sample {
            do { try registry.markRemoving(id) } catch {
                loadError = "Removing the account did not start: \(error)."
                return
            }
        }
        let model = models.first { $0.id == id }
        unopened.removeAll { $0.record.id == id }
        models.removeAll { $0.id == id }
        stackPreferences.forget(id)
        if currentId == id {
            let owner = model.flatMap { share in loginModels.first { $0.id == share.record.loginId } }
            currentId = owner?.id ?? loginModels.first?.id
        }
        if composer?.accountId == id {
            composer = nil
            composerSession = nil
        }
        if sample {
            model?.stop()
            AccountModel.forgetDefaults(id)
            return await removeSampleMail(model)
        }
        // The account's work stops before anything goes to the network.
        model?.stop()
        await opening[id]?.value
        await model?.context.stopWork()
        if model?.record.isShared != true {
            for share in registry.load() where share.loginId == id { await remove(share.id) }
        }
        // This device's alerts and grant go next, while the token still works.
        if let model { await AlertCenter.shared.removing(model) }
        AccountModel.forgetDefaults(id)
        if model?.record.isShared != true { await model?.context.signOutThisDevice() }
        do {
            try await registry.remove(id, context: model?.context)
            if model == nil { await AlertCenter.shared.finishedRemovals([id]) }
        } catch {
            loadError = "Removing the account did not finish: \(error). It will be tried again at the next launch."
        }
    }

    /// Opens a thread from an alert: its account becomes current and the thread opens. A thread the alert reached
    /// before the sync that brings it fills in when that sync lands.
    public func showThread(_ threadId: String, in model: AccountModel) {
        // A composer of another account is saved and closed first: it belongs to the account it was opened in.
        if let open = composer, open.accountId != model.id {
            composerSession?.close()
            composer = nil
            composerSession = nil
        }
        currentId = model.id
        model.showAlertThread(threadId)
        model.syncNow()
    }

    /// ⇧⌘R: a hard refresh of every account (`AccountModel.refresh()`).
    public func refreshAll() {
        for m in models { m.refresh() }
        AlertCenter.shared.retryUnsettled()
    }

    public func reconnectAll() {
        for m in models { m.syncNow() }
        AlertCenter.shared.retryUnsettled()
        // A device token APNs couldn't give while offline is asked for again.
        Task { await AlertCenter.shared.refreshPermission() }
    }

    /// Numbers this trip to the background in every account, at once: call it when the app goes, before the work
    /// of `suspendAll(_:)` starts, so a resume after it is always later.
    public func beginSuspend() -> [String: Int] {
        inBackground = true
        return Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0.beginSuspend()) })
    }

    /// The iPhone app is going to the background: every account finishes its work (`AccountModel.suspend`).
    public func suspendAll(_ steps: [String: Int]? = nil) async {
        let steps = steps ?? beginSuspend()
        await withTaskGroup(of: Void.self) { g in
            for m in models { g.addTask { await m.suspend(step: steps[m.id]) } }
        }
    }

    /// Back in the foreground after `suspendAll`.
    public func resumeAll() {
        inBackground = false
        for m in models { m.resume() }
        // Back in front: notification permission may have changed in Settings, and a registration may be owed.
        AlertCenter.shared.retryUnsettled()
        Task { await AlertCenter.shared.refreshPermission() }
    }

    /// iOS is out of background time before `suspendAll` finished. `steps`: that suspend's, from `beginSuspend()`, so
    /// an account resumed since keeps what its resume started.
    /// Checkpoints every account's WAL now, without waiting on any account's work.
    public func checkpointAllNow() {
        for m in models { try? m.context.mail.checkpointNow() }
    }

    public func outOfBackgroundTime(_ steps: [String: Int]? = nil) async {
        await withTaskGroup(of: Void.self) { g in
            for m in models { g.addTask { await m.outOfBackgroundTime(step: steps?[m.id]) } }
        }
    }

    /// A new message, or a reply to the open thread: to its newest message, or to `messageId` of it on the Mac,
    /// where one message of the thread is selected. `all` is Reply All. `resume` opens any reply already started in
    /// the thread, as a button labeled Draft promises.
    public func compose(reply: Bool, all: Bool = false, messageId: String? = nil, resume: Bool = false) {
        guard let model = current, model.access.canDraft else { return }
        if reply, resume {
            if let started = model.activeThreadDraft() {
                edit(started)
                return
            }
            if let serverDraft = model.serverDraftMessage() {
                edit(serverDraft: serverDraft, in: model)
                return
            }
        }
        // A reply already started to the same message the same way (Reply or Reply All), open or closed, is brought
        // back rather than started again. Any other is a new draft, and the started one stays in Drafts.
        if reply, let thread = model.selection {
            guard let target = model.replyTarget(messageId) else { return }
            func same(_ d: Draft) -> Bool {
                model.repliedThread(d) == thread && model.reuses(d, for: target, all: all)
            }
            if let open = composer, open.accountId == model.id, same(open.draft) {
                composerMinimized = false
                composerFocus += 1
                return
            }
            if let started = model.drafts.first(where: same) {
                edit(started)
                return
            }
        }
        guard let draft = reply ? model.replyDraft(all: all, messageId: messageId) : model.newDraft() else { return }
        edit(draft)
    }

    /// Forwards the newest message of the open thread, or `messageId` of it on the Mac.
    /// `still`: checked again if the message must be fetched first.
    public func forward(messageId: String? = nil, while still: (@MainActor () -> Bool)? = nil) {
        guard let model = current, model.access.canDraft else { return }
        if let draft = model.forwardDraft(messageId: messageId) { return edit(draft) }
        // Its body (and so its files) isn't here yet: fetched first.
        guard let thread = model.selection, model.replyTarget(messageId) != nil else { return }
        forward(thread, messageId: messageId ?? model.replyTarget()?.id, in: model) { [weak model] in
            model?.selection == thread && (still?() ?? true)
        }
    }

    /// A mailto: link clicked in a message opens a draft in the current account, saved with the link's fields.
    public func compose(mailto url: URL) {
        guard let model = current, model.access.canDraft, let f = Links.mailto(url) else { return }
        let draft = model.newDraft(to: f.to.map { EmailAddress(email: $0) }, cc: f.cc.map { EmailAddress(email: $0) },
                                   subject: f.subject, body: f.body)
        edit(draft, in: model)
    }

    /// Opens a draft of the current account in the composer. Another draft open there closes first and is kept.
    public func edit(_ draft: Draft) {
        guard let model = current else { return }
        edit(draft, in: model)
    }

    /// Opens a draft of `model`'s account, bound to it: it saves and sends there whatever account is current later.
    /// A draft made while the user switched to another account, such as a reply whose message was being fetched,
    /// does not open. Nothing was typed in it, so nothing is kept.
    public func edit(_ draft: Draft, in model: AccountModel) {
        guard model.access.canDraft, models.contains(where: { $0 === model }), current === model,
              !model.isSending(draft.id) else { return }
        composerRequests += 1
        if composer?.id == draft.id {
            composerMinimized = false
            composerFocus += 1
            return
        }
        composerMinimized = false
        composer = OpenDraft(accountId: model.id, draft: draft)
    }

    /// Opens a server-synced draft message for editing, adopting it into `work.sqlite` if needed.
    public func edit(serverDraft message: MessageSummary, in model: AccountModel) {
        guard model.access.canDraft, models.contains(where: { $0 === model }), current === model, model.isServerDraftEditable(message) else { return }
        if let existing = model.drafts.first(where: { $0.serverEmailId == message.id }) {
            edit(existing, in: model)
            return
        }
        let opens = composerOpens, request = requestComposer()
        Task {
            guard let draft = await model.editServerDraft(message), models.contains(where: { $0 === model }),
                  current === model, composerOpens == opens, composerRequests == request else { return }
            edit(draft, in: model)
        }
    }

    /// Opens a waiting send in the composer to edit it. It leaves the queue first, so it doesn't go out while open.
    /// It opens only if no other composer opened meanwhile and the account is still current or can become so;
    /// else it stays in Drafts.
    public func edit(waiting intent: SendIntent, in model: AccountModel) {
        guard model.access.canDraft else { return }
        let opens = composerOpens, request = requestComposer()
        Task {
            guard let draft = await model.withdraw(intent), models.contains(where: { $0 === model }),
                  composerOpens == opens, composerRequests == request else { return }
            if current !== model, !switchAccount(to: model.id) { return }
            edit(draft, in: model)
        }
    }

    /// Leave the editor and its source conversation as soon as the local save succeeds. A new message
    /// composed over an unrelated thread leaves that thread alone.
    public func send(_ session: ComposerSession, done: Bool? = nil, sendAt: Date? = nil, remindIfNoReply: Date? = nil) {
        let model = session.model
        guard !session.sending, composer?.accountId == model.id, composer?.id == session.draft.id else { return }
        let opens = composerOpens
        let effectiveSendAt = sendAt ?? session.scheduledSendAt
        let effectiveRemind = remindIfNoReply ?? session.remindIfNoReply
        Task {
            guard composerOpens == opens else { return }
            _ = await session.send(done: done, sendAt: effectiveSendAt, remindIfNoReply: effectiveRemind) {
                guard self.composerOpens == opens else { return }
                self.composerMinimized = false
                self.composer = nil
                if self.composerSession === session { self.composerSession = nil }
                let draft = session.draft
                guard let selected = model.selection else { return }
                if model.sourceThread(draft) == selected || model.messages.contains(where: {
                    $0.threadId == selected && $0.id == draft.serverEmailId
                }) {
                    self.sendClosures += 1
                    model.selection = nil
                }
            }
        }
    }

    /// A cancellation that finishes after another composer opens leaves the recovered message in Drafts.
    public func undoSend(_ pending: AccountModel.PendingUndoSend, in model: AccountModel) {
        guard model.undoSend?.id == pending.id else { return }
        let opens = composerOpens, requests = composerRequests
        model.undoPendingSend { draft in
            guard self.composer == nil, self.composerOpens == opens, self.composerRequests == requests else { return }
            self.edit(draft, in: model)
        }
    }

    /// The open draft and its account. The stored copy wins over the one it opened with: a composer shown again,
    /// such as after switching accounts and back, starts from what was saved.
    public func openDraft() -> (AccountModel, Draft)? {
        guard let open = composer, let model = models.first(where: { $0.id == open.accountId }) else { return nil }
        return (model, model.drafts.first { $0.id == open.id } ?? open.draft)
    }
}

/// A draft open in the composer, with the copy it opened with: the store may not have it yet.
public struct OpenDraft: Identifiable, Hashable {
    public let accountId: String
    public let draft: Draft
    public var id: String { draft.id }
}

/// The word for this device in status text.
public enum Device {
    #if os(iOS)
    public static let name = "iPhone"
    #else
    public static let name = "Mac"
    #endif

    /// How the server's device list names this device: the Mac's own name, or "iPhone" (iOS gives apps
    /// only the model name).
    public static var label: String {
        #if os(macOS)
        Host.current().localizedName ?? name
        #else
        name
        #endif
    }
}

/// One line of sync state, notices and errors.
public struct StatusLine: View {
    let model: AccountModel

    public init(model: AccountModel) { self.model = model }

    public var body: some View {
        HStack(spacing: 6) {
            switch model.status {
            case .idle where model.splitConflict:
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.warning)
                Text("Split conflict · Settings › Splits")
            case .idle: Image(systemName: "checkmark.circle").foregroundStyle(.secondary); Text("Up to date")
            case .syncing(let s): ProgressView().controlSize(.mini); Text(s)
            case .offline:
                Image(systemName: "wifi.slash").foregroundStyle(Theme.warning)
                Text(model.lastUpdated.map { "Offline · mail last updated \(RowDate.when($0))" } ?? "Offline")
            case .signedOut:
                Image(systemName: "person.crop.circle.badge.exclamationmark").foregroundStyle(Theme.danger); Text("Sign-in expired")
                SignInAgainButton(model: model)
            case .failed(let e):
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.danger); Text(e).lineLimit(2)
                Button("Retry") { model.syncNow() }.buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(Theme.accent)
            }
            Spacer()
            // Notices and errors are in the feedback toast (`UndoToast`), on every screen.
            if model.heldAfterRestore > 0 { Text("\(model.heldAfterRestore) sends held after restore").foregroundStyle(Theme.warning) }
        }
        .font(.caption)
        .padding(.horizontal, 10).padding(.vertical, 5)
    }
}
