import MailCore
import PushCrypto
import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Notifications (design.md "Push"): this device's APNs token, each account's alert level and its registration at
/// the server, the categories and their actions, and what happens when one is pressed. The server decides which
/// mail alerts; the app only chooses a level per account and handles the alert.
@MainActor @Observable
public final class AlertCenter {
    public static let shared = AlertCenter()

    /// Which unread count the app icon / dock badge displays across platforms.
    public enum BadgePreference: String, CaseIterable, Sendable, Identifiable {
        case important, allInbox, off

        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .important: "Important"
            case .allInbox: "All Inbox"
            case .off: "Off"
            }
        }
    }

    private static let badgePreferenceKey = "courier.badgePreference"
    public private(set) var badgePreference: BadgePreference =
        UserDefaults.standard.string(forKey: "courier.badgePreference").flatMap(BadgePreference.init(rawValue:)) ?? .important

    public func setBadgePreference(_ preference: BadgePreference) {
        badgePreference = preference
        UserDefaults.standard.set(preference.rawValue, forKey: Self.badgePreferenceKey)
        refreshBadge()
    }

    /// Triggers an asynchronous badge update when the notification center is active.
    public func refreshBadge() {
        guard started else { return }
        Task { await updateBadge() }
    }

    /// This device's APNs registration, once the system gives a token.
    public internal(set) var token: PushToken?
    public private(set) var permission: UNAuthorizationStatus = .notDetermined
    /// Why push can't work on this device, such as a build without the push entitlement.
    public private(set) var deviceProblem: String?
    /// Per account: what is wrong with its registration, if anything.
    public private(set) var problems: [String: String] = [:]
    /// Per account: the server advertises push (`supported`) and has its APNs key (`enabled`).
    public private(set) var availability: [String: (supported: Bool, enabled: Bool)] = [:]
    var levels: [String: AlertLevel] = [:]
    /// Per account: event alerts on this device, as set here.
    var eventAlertChoices: [String: Bool] = [:]
    /// Per account: the server sends event alerts (`Capability.calendar`), so Settings offers the switch.
    public internal(set) var eventAlertsOffered: [String: Bool] = [:]
    @ObservationIgnored weak var app: AppState?
    @ObservationIgnored private let delegate = AlertDelegate()
    @ObservationIgnored private var started = false
    /// Per account: the registration queued or running. One account's registrations run one at a time, in order.
    @ObservationIgnored private var registrations: [String: Task<Void, Never>] = [:]
    /// Accounts whose last registration didn't reach the server: tried again when the network comes back.
    @ObservationIgnored private var unsettled: Set<String> = []
    /// Accounts being removed: nothing registers them again.
    @ObservationIgnored private var removed: Set<String> = []
    /// Removed accounts the extension's list keeps, alerts off, until these times (`PushDirectory.Entry.retiredUntil`).
    @ObservationIgnored private var retiring: [String: Date] = [:]
    /// The token each account last registered again after its server destroyed the registration.
    @ObservationIgnored private var rearmed: [String: String] = [:]
    /// Accounts whose server changed its devices while a registration ran.
    @ObservationIgnored private var devicesChangedDuring: Set<String> = []
    @ObservationIgnored private var directoryWrite: Task<Void, Never>?
    /// Where `PushDirectory` goes; tests set nil.
    /// The extension's list, in the app group. A build without the group keeps it in
    /// the app's own storage, so removed accounts' retirement still guards alert ownership.
    @ObservationIgnored var directoryURL: URL? = PushDirectory.url ?? AccountRegistry.defaultRoot.appending(path: "push-accounts.json")
    /// Alerts the app is filling in, by the push's account and message ids: the Mac's two callbacks for one push share
    /// one fetch and post one alert.
    @ObservationIgnored private var enriching: [String: Task<Bool, Never>] = [:]
    @ObservationIgnored private var pruning: Set<String> = []
    @ObservationIgnored private var pruneAgain: Set<String> = []
    /// A button pressed while the app was in the background stopped the accounts' work afterwards.
    @ObservationIgnored var suspendedForAction = false

    /// Whether an alert's button stopped the accounts' work, clearing it: the app coming forward resumes them.
    public func takeActionSuspension() -> Bool {
        defer { suspendedForAction = false }
        return suspendedForAction
    }

    /// Sets the delegate and the categories. The app delegate calls it as the app finishes launching, before the
    /// system hands over an alert the user pressed.
    public func install() {
        guard !started else { return }
        started = true
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        center.setNotificationCategories(Self.categories)
        Task { await refreshPermission() }
    }

    /// The app's accounts, for registering them and for handling alerts.
    public func attach(_ app: AppState) {
        self.app = app
        install()
    }

    /// A running app can fill in a generic alert the service extension couldn't enrich.
    /// In front, `willPresent` hides the system alert. In the background on Mac,
    /// the full alert replaces the one already showing.
    public func received(userInfo: [AnyHashable: Any]) {
        #if os(macOS)
        if PushEnvelope.isWrapped(userInfo) {
            // AppKit may send the original push even when the service succeeded.
            // Only replace an actual delivered copy that is still encrypted.
            guard let envelope = PushEnvelope(userInfo) else { return }
            scheduleRecoveryScan()
            Task {
                if let n = await UNUserNotificationCenter.current().deliveredNotifications().first(where: {
                    PushEnvelope($0.request.content.userInfo) == envelope
                }) {
                    _ = await recover(envelope, replacing: n.request.identifier)
                }
            }
            return
        }
        #endif
        if let event = EventAlertPayload(userInfo: userInfo) {
            #if os(macOS)
            let replacing = !NSApplication.shared.isActive
            #else
            let replacing = false
            #endif
            Task { _ = await enrich(event, replacing: replacing) }
            return
        }
        guard let payload = AlertPayload(userInfo: userInfo) else { return }
        #if os(macOS)
        let replacing = !NSApplication.shared.isActive
        #else
        let replacing = false
        #endif
        Task { _ = await enrich(payload, badge: nil, replacing: replacing) }
    }

    // MARK: Levels

    public func level(_ accountId: String) -> AlertLevel {
        if let l = levels[accountId] { return l }
        if let saved = UserDefaults.standard.string(forKey: Self.levelKey(accountId)).flatMap(AlertLevel.init(rawValue:)) {
            return saved
        }
        let shared = app?.models.first(where: { $0.id == accountId })?.record.isShared == true
        return shared || CourierBuild.pushMode == "relay" ? .off : .default
    }

    @discardableResult public func setLevel(_ level: AlertLevel, for model: AccountModel) -> Task<Void, Never> {
        levels[model.id] = level
        UserDefaults.standard.set(level.rawValue, forKey: Self.levelKey(model.id))
        return Task {
            // The extension stops filling in this account's alerts before anything goes to the network.
            await writeDirectory()
            await updateBadge()
            await register(model)
        }
    }

    static func levelKey(_ id: String) -> String {
        (CourierBuild.pushMode == "relay" ? "relayAlertLevel." : "alertLevel.") + id
    }

    // MARK: Permission and the device token

    public func refreshPermission() async {
        guard started else { return }
        permission = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        if CourierBuild.pushEnvironment != nil, permission != .denied, permission != .notDetermined { registerForRemote() }
    }

    /// Asks for permission once, when an account first wants alerts. Only in the app: the notification center needs
    /// an app bundle (`install`).
    public func requestPermission() async {
        guard started else { return }
        let options: UNAuthorizationOptions = [.alert, .sound, .badge]
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: options)
        await refreshPermission()
    }

    private func registerForRemote() {
        #if os(iOS)
        UIApplication.shared.registerForRemoteNotifications()
        #else
        NSApplication.shared.registerForRemoteNotifications()
        #endif
    }

    /// From the app delegate: the system's token for this install.
    public func didRegister(deviceToken: Data) {
        guard let environment = CourierBuild.pushEnvironment else { return }
        deviceProblem = nil
        var next = PushToken(deviceToken: deviceToken, bundleId: CourierBuild.baseID, environment: environment, name: Device.label)
        next.route = CourierBuild.pushMode
        guard next != token else { return }
        token = next
        registerAll()
    }

    public func didFailToRegister(_ error: Error) {
        deviceProblem = "This build can't get notifications: \(error.localizedDescription)"
    }

    // MARK: Registration

    /// An account was opened: register it, and ask for permission the first time an account wants alerts.
    func opened(_ model: AccountModel) {
        guard !AppState.isSample(model.id) else { return }
        Task {
            await register(model)
            await updateBadge()
        }
    }

    public func registerAll() {
        for m in app?.models ?? [] where !AppState.isSample(m.id) { Task { await register(m) } }
    }

    /// The network is back: accounts whose last registration didn't reach the server try again.
    public func retryUnsettled() {
        for m in app?.models ?? [] where unsettled.contains(m.id) { Task { await register(m) } }
    }

    /// Makes the server match the account's level and this device's token. One account's registrations run one at a
    /// time, and each reads the level and token when it starts, so the last change wins whatever finishes first.
    func register(_ model: AccountModel) async {
        guard !AppState.isSample(model.id) else { return }
        let previous = registrations[model.id]
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await self?.reconcile(model)
        }
        registrations[model.id] = task
        await task.value
        if registrations[model.id] == task {
            registrations[model.id] = nil
            // The server changed its devices while this ran: what it saved may already be gone.
            if devicesChangedDuring.remove(model.id) != nil { await devicesChanged(model) }
        }
    }

    private func reconcile(_ model: AccountModel) async {
        guard !Task.isCancelled, !removed.contains(model.id), app?.models.contains(where: { $0 === model }) ?? false else { return }
        // A signed-out account (restored onto this device, say) waits for Sign In Again rather than sending requests
        // the server refuses.
        let level = level(model.id)
        if await model.context.status == .signedOut {
            await writeDirectory()
            problems[model.id] = level == .off
                ? "Sign in again to turn notifications off at the server."
                : "Sign in again to get notifications."
            unsettled.insert(model.id)
            return
        }
        availability[model.id] = await model.context.pushAvailability()
        if level != .off, CourierBuild.pushEnvironment != nil,
           let status = availability[model.id], status.supported, status.enabled,
           permission == .notDetermined, !removed.contains(model.id) {
            await requestPermission()
        }
        guard !Task.isCancelled, !removed.contains(model.id) else { return }
        eventAlertsOffered[model.id] = await model.context.offersEventAlerts()
        await writeDirectory()
        do {
            var registration = token
            if level != .off, registration?.route != nil {
                guard CourierBuild.pushEnvironment != nil, availability[model.id]?.enabled == true else { return }
                registration?.publicKey = try PushCrypto.registrationKey(service: CourierBuild.baseID, account: model.id)
            }
            try await model.context.registerPush(registration, level: level, eventAlerts: eventAlerts(model.id))
            // The extension finds the account by the registration the push names.
            await writeDirectory()
            problems[model.id] = nil
            unsettled.remove(model.id)
        } catch let e as PushDeviceError {
            problems[model.id] = e == .unsupported ? nil : e.message
            // A refusal the server may not repeat (its own failure, a rate limit) is tried again like a lost connection.
            if case .refused(let type, _) = e, ["serverFail", "serverUnavailable", "rateLimit", "tooManyRequests"].contains(type) {
                unsettled.insert(model.id)
            } else {
                unsettled.remove(model.id)
            }
        } catch {
            // Offline or signed out: tried again when the network comes back, after signing in again, and at launch.
            problems[model.id] = level == .off
                ? "Couldn't reach the server to turn notifications off. This tries again when it's back."
                : "Couldn't reach the server to set notifications."
            unsettled.insert(model.id)
        }
    }

    /// The account's server changed its `PushDevice` records, which it does when it destroys one (a legacy
    /// registration, a revoked grant's, a dead token's). If this device's is gone, it registers again, once per token
    /// per launch, so a token the server keeps refusing doesn't loop.
    func devicesChanged(_ model: AccountModel) async {
        guard !AppState.isSample(model.id), level(model.id) != .off, let token, rearmed[model.id] != token.deviceToken else { return }
        // A registration still running may be saving an id the server just dropped: checked once it finishes.
        guard registrations[model.id] == nil else { devicesChangedDuring.insert(model.id); return }
        guard let saved = try? model.context.pushRegistration(), (try? await model.context.hasPushDevice(saved.id)) == false else { return }
        guard registrations[model.id] == nil else { devicesChangedDuring.insert(model.id); return }
        rearmed[model.id] = token.deviceToken
        await register(model)
    }

    /// Before an account is removed: after any registration still running for it, its server stops alerting this
    /// device, and its alerts and settings on this device go.
    func removing(_ model: AccountModel) async {
        guard !AppState.isSample(model.id) else { return }
        // Which delivered alerts are this account's, decided while it still counts among the accounts.
        // The account has already left the app's list, so it is counted explicitly.
        let mine = await deliveredAlerts { await self.owner(of: $0, including: model) === model }
        removed.insert(model.id)
        retiring[model.id] = .distantFuture
        // Its entry stays in the extension's list, alerts off, before anything else can drop it.
        await writeDirectory()
        // A registration in flight finishes first, so the Off below finds what it made.
        let pending = registrations[model.id]
        await pending?.value
        registrations[model.id] = nil
        // Drop the key immediately. AccountRegistry checks deletion again before clearing the removal marker.
        if CourierBuild.pushEnvironment != nil { try? PushCrypto.forget(service: CourierBuild.baseID, account: model.id) }
        let off: Bool
        do {
            try await model.context.registerPush(token, level: .off)
            off = true
        } catch PushDeviceError.unsupported {
            off = true
        } catch {
            off = false
        }
        // Kept in the extension's list, alerts off, so a push its server still sends is never taken for another
        // account's: a day once its registration is gone, for good if that couldn't be confirmed.
        retiring[model.id] = off ? Date().addingTimeInterval(86_400) : .distantFuture
        levels[model.id] = nil
        problems[model.id] = nil
        availability[model.id] = nil
        eventAlertsOffered[model.id] = nil
        unsettled.remove(model.id)
        UserDefaults.standard.removeObject(forKey: Self.levelKey(model.id))
        UserDefaults.standard.removeObject(forKey: Self.eventAlertsKey(model.id))
        await writeDirectory()
        if started, !mine.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: mine) }
        await updateBadge()
    }

    /// Removals a quit cut off, finished at launch with their push registrations gone: their entries stay a day.
    func finishedRemovals(_ ids: [String]) async {
        for id in ids {
            retiring[id] = Date().addingTimeInterval(86_400)
            UserDefaults.standard.removeObject(forKey: Self.levelKey(id))
            UserDefaults.standard.removeObject(forKey: Self.eventAlertsKey(id))
        }
        await writeDirectory()
    }

    /// The accounts the notification extension may fetch for (`PushDirectory`). An account whose server id isn't
    /// known just now keeps its earlier entry. Writes run one at a time, so an older one never lands last.
    func writeDirectory() async {
        guard directoryURL != nil else { return }
        let previous = directoryWrite
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await self?.saveDirectory()
        }
        directoryWrite = task
        await task.value
        if directoryWrite == task { directoryWrite = nil }
    }

    /// A second copy of the retired entries, beside the list: a list that can't be read is written again without
    /// losing them.
    var retiredURL: URL? { directoryURL?.deletingLastPathComponent().appending(path: "push-retired.json") }

    private func saveDirectory() async {
        var before = PushDirectory.load(from: directoryURL)
        let kept = PushDirectory.load(from: retiredURL)
        for old in kept.accounts where !before.accounts.contains(where: { $0.id == old.id }) { before.accounts.append(old) }
        var entries: [PushDirectory.Entry] = []
        // Accounts with alerts off stay listed, marked so, for the extension's ambiguity check.
        for m in app?.models ?? [] where !AppState.isSample(m.id) && !removed.contains(m.id) {
            let on = level(m.id) != .off
            if let sid = try? m.context.storedServerAccountId() {
                entries.append(.init(serverAccountId: sid, sessionURL: m.record.sessionURL, id: m.id, name: m.record.name,
                                     loginId: m.record.loginId, primaryAccountId: m.record.primaryAccountId, username: m.record.username,
                                     deviceId: (try? m.context.pushRegistration())?.id, alerts: on,
                                     writable: m.access.writable, submit: m.access.canSend))
            } else if var old = before.accounts.first(where: { $0.id == m.id }) {
                old.alerts = on
                entries.append(old)
            }
        }
        // A removed account stays, alerts off, until its time is up.
        let now = Date()
        entries.removeAll { removed.contains($0.id) }
        // So does one that is gone without that (a removal the app quit during, an account that failed to open).
        // One the same mail account was added back as is dropped: its mail is the new entry's, so it makes no alert
        // ambiguous.
        let active = entries
        for var old in before.accounts where !entries.contains(where: { $0.id == old.id }) {
            if active.contains(where: { $0.serverAccountId == old.serverAccountId && AccountRegistry.sameServer($0.sessionURL, old.sessionURL) }) {
                continue
            }
            let until = retiring[old.id] ?? old.retiredUntil ?? .distantFuture
            guard until > now else { continue }
            old.alerts = false
            old.retiredUntil = until
            entries.append(old)
        }
        // A list that couldn't be read, with no copy of what it retired, may have held a removed account: it is
        // left as it is, so no push is placed in any account rather than one being taken for another's.
        if before.unreadable && kept.accounts.isEmpty && !FileManager.default.fileExists(atPath: retiredURL?.path ?? "") { return }
        try? PushDirectory(accounts: entries.filter { $0.retiredUntil != nil }).save(to: retiredURL)
        try? PushDirectory(accounts: entries).save(to: directoryURL)
    }

    // MARK: Categories and actions

    static var categories: Set<UNNotificationCategory> {
        let done = UNNotificationAction(identifier: AlertAction.done, title: "Done", options: [], icon: .init(systemImageName: "checkmark"))
        let read = UNNotificationAction(identifier: AlertAction.markRead, title: "Mark Read", options: [], icon: .init(systemImageName: "envelope.open"))
        let copy = UNNotificationAction(identifier: AlertAction.copyCode, title: "Copy Code", options: [.authenticationRequired],
                                        icon: .init(systemImageName: "doc.on.doc"))
        #if os(iOS)
        // iOS opens a browser only from an app in front, so this one brings courier up for a moment.
        let openOptions: UNNotificationActionOptions = [.authenticationRequired, .foreground]
        #else
        let openOptions: UNNotificationActionOptions = [.authenticationRequired]
        #endif
        let open = UNNotificationAction(identifier: AlertAction.openLink, title: "Open Link", options: openOptions, icon: .init(systemImageName: "safari"))
        // Sending needs the device unlocked; the reply goes through the outbox like any other.
        let reply = UNTextInputNotificationAction(identifier: AlertAction.reply, title: "Reply", options: [.authenticationRequired],
                                                  icon: .init(systemImageName: "arrowshape.turn.up.left"),
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Reply")
        let snooze = UNNotificationAction(identifier: AlertAction.snooze, title: "Snooze", options: [],
                                          icon: .init(systemImageName: "clock"))
        let star = UNNotificationAction(identifier: AlertAction.star, title: "Star", options: [], icon: .init(systemImageName: "star"))
        let delete = UNNotificationAction(identifier: AlertAction.delete, title: "Delete", options: [.destructive, .authenticationRequired],
                                          icon: .init(systemImageName: "trash"))
        return ([
            UNNotificationCategory(identifier: AlertCategory.code, actions: [copy, done], intentIdentifiers: [],
                                   hiddenPreviewsBodyPlaceholder: "Sign-in code", options: []),
            UNNotificationCategory(identifier: AlertCategory.link, actions: [open, done], intentIdentifiers: [],
                                   hiddenPreviewsBodyPlaceholder: "Sign-in link", options: []),
            UNNotificationCategory(identifier: AlertCategory.mail, actions: [done, reply, snooze, star, read, delete], intentIdentifiers: [],
                                   hiddenPreviewsBodyPlaceholder: "New mail",
                                   categorySummaryFormat: "%u more", options: []),
            UNNotificationCategory(identifier: AlertCategory.organize, actions: [done, snooze, star, read, delete], intentIdentifiers: []),
            UNNotificationCategory(identifier: AlertCategory.copyOnly, actions: [copy], intentIdentifiers: []),
            UNNotificationCategory(identifier: AlertCategory.linkOnly, actions: [open], intentIdentifiers: []),
            invitationCategory,
        ] as Set<UNNotificationCategory>).union(eventCategories)
    }

    /// The open accounts an alert may be for: the one the extension named, else the one whose registration the push
    /// names, else each account whose server uses the push's account id. Waits for the accounts to open when the alert
    /// started the app. A shared mailbox opens only after its login has verified membership.
    /// `including` counts an account being removed, which has already left the app's list.
    func candidates(for payload: AlertPayload, including extra: AccountModel? = nil) async -> [AccountModel] {
        // Opening and migrating every account can take a while at a cold launch; an action waits for it.
        for _ in 0..<1200 where app?.loaded != true { try? await Task.sleep(for: .milliseconds(50)) }
        if extra == nil, let app, let id = payload.localAccountId,
           !app.models.contains(where: { $0.id == id }),
           let login = app.registry.load().first(where: { $0.id == id && $0.removing != true })?.loginId {
            for _ in 0..<100 {
                guard !Task.isCancelled, app.models.contains(where: { $0.id == login }),
                      !app.models.contains(where: { $0.id == id }) else { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        let models = ((app?.models ?? []) + (extra.map { [$0] } ?? [])).filter { m in
            !AppState.isSample(m.id) && (m === extra || !removed.contains(m.id))
        }
        if let local = payload.localAccountId { return models.filter { $0.id == local } }
        var found: [AccountModel] = []
        for m in models where (try? m.context.storedServerAccountId()) == payload.accountId { found.append(m) }
        // A push naming a registration is for that one only: another account is never picked by its account id (a
        // removed account's late push), so with no match the alert opens nothing and changes no mail.
        if let device = payload.deviceId { return found.filter { (try? $0.context.pushRegistration())?.id == device } }
        return found
    }

    /// The one account an alert is for. Nil when several could be: their servers can share message and thread ids
    /// as well, so such an alert opens nothing and changes no mail.
    func model(for payload: AlertPayload, including extra: AccountModel? = nil) async -> AccountModel? {
        let found = await candidates(for: payload, including: extra)
        guard found.count == 1 else { return nil }
        // A removed account the extension's list still keeps could be the one, unless the alert names its account.
        if payload.localAccountId == nil,
           PushDirectory.load(from: directoryURL).entries(for: payload).contains(where: { $0.id != found[0].id }) { return nil }
        return found[0]
    }

    /// The message an alert is about, from its one account.
    func fetched(_ payload: AlertPayload) async -> (message: AlertMessage, model: AccountModel)? {
        guard let m = await model(for: payload), let message = try? await m.context.alertMessage(emailId: payload.emailId) else { return nil }
        return (message, m)
    }

    /// What a pressed alert or one of its buttons does. Copy Code and Open Link use what the alert carries first, so
    /// they work offline.
    func handle(action: String, payload: AlertPayload, text: String? = nil, request: String? = nil, subject: String? = nil) async {
        // A test alert has no message behind it: only its code can be copied.
        // The background stop below runs either way, as a button wakes the app whatever it is.
        if !payload.isTest || action == AlertAction.copyCode { await act(action, payload: payload, text: text, request: request, subject: subject) }
        await stopAfterBackgroundAction()
    }

    /// A button that launched the app in the background, whatever it did: every account stops its work again
    /// afterwards, as at suspension, with its WAL checkpointed.
    func stopAfterBackgroundAction() async {
        #if os(iOS)
        if UIApplication.shared.applicationState == .background, let app {
            for _ in 0..<100 where !app.loaded { try? await Task.sleep(for: .milliseconds(50)) }
            // Still in the background: the user may have opened the app while the accounts opened.
            guard UIApplication.shared.applicationState == .background else { return }
            suspendedForAction = true
            await app.suspendAll()
        }
        #endif
    }

    /// An earlier button stopped the accounts again; this one needs them working.
    func resumeForAction() {
        #if os(iOS)
        if suspendedForAction, let app {
            suspendedForAction = false
            app.resumeAll()
        }
        #endif
    }

    private func act(_ action: String, payload: AlertPayload, text: String?, request: String?, subject: String? = nil) async {
        switch action {
        case AlertAction.copyCode:
            var copied = false
            if let code = payload.code {
                copied = Self.copy(code)
            } else if let code = await fetched(payload)?.message.code {
                copied = Self.copy(code)
            }
            if copied, !payload.isTest, let model = await model(for: payload) {
                resumeForAction()
                await model.context.reportCodeUsed(emailId: payload.emailId)
                await markRead(payload, in: model)
            }
        case AlertAction.openLink:
            var opened = false
            if let link = payload.link {
                opened = await Self.open(link)
            } else if let link = await fetched(payload)?.message.link {
                opened = await Self.open(link)
            }
            if opened, !payload.isTest, let model = await model(for: payload) {
                resumeForAction()
                await model.context.reportCodeUsed(emailId: payload.emailId)
                await markRead(payload, in: model)
            }
        case AlertAction.yes, AlertAction.maybe, AlertAction.no:
            guard let partstat = AlertAction.partstat(action), let model = await model(for: payload) else { return }
            resumeForAction()
            await answer(partstat, payload: payload, in: model)
        case AlertAction.done, AlertAction.markRead, AlertAction.star, AlertAction.delete, AlertAction.snooze:
            guard let model = await model(for: payload) else { return }
            resumeForAction()
            // The alert can come before the sync that brings its message.
            await model.context.requestSync()
            await model.context.waitForSync()
            // Without the message itself here (offline at a cold launch), the thread's older mail isn't touched. Mail
            // that came after the alert isn't either: the alert's message and what it answered are what was shown.
            let scope = model.context.alertScope(emailId: payload.emailId, threadId: payload.threadId)
            guard !scope.isEmpty else { return }
            switch action {
            case AlertAction.done: _ = try? await model.context.archive(threadIds: [payload.threadId], only: scope)
            case AlertAction.star: _ = try? await model.context.setFlagged(emailId: payload.emailId, threadId: payload.threadId)
            case AlertAction.delete: _ = try? await model.context.move(threadIds: [payload.threadId], toRole: "trash", only: scope)
            case AlertAction.snooze:
                let now = Date()
                if let until = SnoozeTime.laterToday.date(after: now) ?? SnoozeTime.tomorrow.date(after: now) {
                    _ = try? await model.context.snooze(threadIds: [payload.threadId], until: until)
                }
            default: _ = try? await model.context.setSeen(threadIds: [payload.threadId], true, only: scope)
            }
            await model.context.waitForSync()
            // iOS may suspend the app as soon as this returns, before the WAL's next checkpoint.
            try? model.context.mail.checkpointNow()
        case AlertAction.reply:
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let model = await model(for: payload) else { return }
            if model.record.isShared {
                resumeForAction()
                await model.context.requestSync()
                await model.context.waitForSync()
                guard model.context.mailboxAccess().canSend else {
                    await postNotice(title: "Reply not sent", body: "Open Courier to check your access.", group: payload.group(local: model.id))
                    return
                }
            }
            // One draft per alert, named from its request: a response handled before (iOS redelivering it) finds it
            // saved, sent or discarded and does nothing more.
            let id = request.map(Self.draftId)
            if let id, model.context.knowsDraft(id) { return }
            resumeForAction()
            // The text is saved before anything waits on the network, so the app being stopped loses nothing.
            // Addressed and titled from the alert, so the copy that may reach the server's Drafts reads as a reply.
            let to = payload.from.map { [EmailAddress(name: payload.fromName, email: $0)] } ?? []
            // The alert's subtitle, less the account name it carries when there are several.
            let re = Self.replySubject(from: subject, accountName: model.record.name)
            var kept = model.newDraft(to: to, subject: re, body: text)
            if let id { kept.id = id }
            do {
                try await model.context.saveDraftLocally(kept)
            } catch {
                await postNotice(title: "Reply not sent", body: "Open courier and write it again.", group: payload.group(local: model.id))
                return
            }
            await model.context.requestSync()
            await model.context.waitForSync()
            // A reply needs the message it answers, for its recipients and threading. Without it (offline, or the
            // message not synced yet) the text stays in Drafts and the user is told.
            guard model.context.hasAlertMessage(emailId: payload.emailId, threadId: payload.threadId),
                  var draft = await model.replyDraft(threadId: payload.threadId, messageId: payload.emailId, draftId: kept.id) else {
                await postNotice(title: "Reply not sent", body: "It's in Drafts. Open courier to finish it.", group: payload.group(local: model.id))
                return
            }
            draft.body = text + draft.body
            // Through the outbox: an unknown outcome is shown in the app, never sent again. No Undo Send hold:
            // there's no Undo to press in an alert.
            if !(await model.send(draft, label: "Reply")) {
                await postNotice(title: "Reply not sent", body: "Open courier to see why.", group: payload.group(local: model.id))
            }
            await model.context.waitForSync()
            try? model.context.mail.checkpointNow()
        case UNNotificationDefaultActionIdentifier:
            guard let model = await model(for: payload) else { return }
            app?.showThread(payload.threadId, in: model)
        default:
            break
        }
    }

    /// Builds an offline reply subject from a notification subtitle, never producing a bare `"Re: "` or using the
    /// account name as a subject.
    public nonisolated static func replySubject(from subtitle: String?, accountName: String) -> String {
        guard var raw = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return "" }
        let separatorPrefix = "\(accountName) ·"
        if raw.hasPrefix(separatorPrefix) {
            raw = String(raw.dropFirst(separatorPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if raw.caseInsensitiveCompare(accountName) == .orderedSame {
            return ""
        }
        guard !raw.isEmpty else { return "" }
        return raw.lowercased().hasPrefix("re:") ? raw : "Re: \(raw)"
    }

    /// One draft per alert reply, so the outbox's once-only send holds even across launches.
    static func draftId(_ request: String) -> String {
        var h1: UInt64 = 0xcbf2_9ce4_8422_2325, h2: UInt64 = 0x8422_2325_cbf2_9ce4
        for b in request.utf8 {
            h1 = (h1 ^ UInt64(b)) &* 0x100_0000_01b3
            h2 = (h2 &+ UInt64(b)) &* 0x9e37_79b9_7f4a_7c15
        }
        let bytes = withUnsafeBytes(of: h1.bigEndian) { Array($0) } + withUnsafeBytes(of: h2.bigEndian) { Array($0) }
        let u = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], (bytes[6] & 0x0f) | 0x50, bytes[7],
                            (bytes[8] & 0x3f) | 0x80, bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return u.uuidString.lowercased()
    }

    /// A plain alert from the app itself, such as a reply it couldn't send.
    private func postNotice(title: String, body: String, group: String) async {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.threadIdentifier = group
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    /// Copy Code and Open Link also mark the message read, so the alert clears after the next sync. Only that message.
    private func markRead(_ payload: AlertPayload, in model: AccountModel) async {
        await model.context.requestSync()
        await model.context.waitForSync()
        guard model.context.hasAlertMessage(emailId: payload.emailId, threadId: payload.threadId) else { return }
        _ = try? await model.context.setSeen(threadIds: [payload.threadId], true, only: [payload.emailId])
        await model.context.waitForSync()
        try? model.context.mail.checkpointNow()
    }

    /// True when the pasteboard took it.
    @discardableResult
    static func copy(_ text: String) -> Bool {
        #if os(iOS)
        // Reading the pasteboard back would ask the user (or read nil in the background): its change count says it took.
        let before = UIPasteboard.general.changeCount
        UIPasteboard.general.string = text
        return UIPasteboard.general.changeCount != before
        #else
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    /// Opens a sign-in link in the default browser; true when the system opened it.
    @discardableResult
    static func open(_ url: URL) async -> Bool {
        guard SignInLink.clean(url.absoluteString) != nil, Links.action(url) == .browser(url) else { return false }
        #if os(iOS)
        return await UIApplication.shared.open(url)
        #else
        return NSWorkspace.shared.open(url)
        #endif
    }

    // MARK: Alerts the app writes itself

    #if os(macOS)
    @ObservationIgnored private var recovering: [PushEnvelope: Task<Bool, Never>] = [:]

    @ObservationIgnored private var recoveryScan: Task<Void, Never>?

    /// The extension can time out after both the sync and AppKit callback finish.
    /// Coalesce overlapping accounts and check once after the fallback has appeared.
    private func scheduleRecoveryScan() {
        guard started, recoveryScan == nil else { return }
        recoveryScan = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self else { return }
            recoveryScan = nil
            for n in await UNUserNotificationCenter.current().deliveredNotifications() {
                guard let envelope = PushEnvelope(n.request.content.userInfo),
                      app?.models.contains(where: {
                          level($0.id) != .off && envelope.isRecent(for: $0.id, delivered: n.date)
                      }) == true else { continue }
                _ = await recover(envelope, replacing: n.request.identifier)
            }
        }
    }

    @concurrent private static func open(_ envelope: PushEnvelope, directory: URL?) async -> sending UNMutableNotificationContent? {
        let content = UNMutableNotificationContent()
        guard envelope.open(into: content, directory: PushDirectory.load(from: directory)) else { return nil }
        return content
    }

    /// Restore an encrypted mail preview only while this Mac still owns its registration.
    /// Use the delivered request's ID to replace a fallback silently in Notification Center.
    fileprivate func recover(_ envelope: PushEnvelope, replacing: String? = nil) async -> Bool {
        if let current = recovering[envelope] { return await current.value }
        let task = Task { await self.restorePreview(envelope, replacing: replacing) }
        recovering[envelope] = task
        defer { recovering[envelope] = nil }
        return await task.value
    }

    private func restorePreview(_ envelope: PushEnvelope, replacing: String?) async -> Bool {
        guard let content = await Self.open(envelope, directory: directoryURL) else { return false }
        if let replacing {
            // A dismissal or a newer push with this collapse ID wins while the Keychain was busy.
            guard await UNUserNotificationCenter.current().deliveredNotifications().contains(where: {
                $0.request.identifier == replacing && PushEnvelope($0.request.content.userInfo) == envelope
            }) else { return false }
        }
        guard let request = recoveredRequest(content, replacing: replacing) else { return false }
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch { return false }
    }

    func recoveredRequest(_ content: UNMutableNotificationContent, replacing: String?) -> UNNotificationRequest? {
        if let event = EventAlertPayload(userInfo: content.userInfo) {
            guard let local = event.localAccountId, let device = event.deviceId,
                  let model = app?.models.first(where: { $0.id == local }),
                  !removed.contains(local), !AppState.isSample(local), eventAlertsShown(local),
                  (try? model.context.storedServerAccountId()) == event.accountId,
                  (try? model.context.pushRegistration())?.id == device else { return nil }
            let directory = PushDirectory.load(from: directoryURL)
            let entries = directory.entries(for: event)
            guard entries.count == 1, let entry = entries.first, entry.id == local,
                  entry.alerts, entry.retiredUntil == nil else { return nil }
            let account = directory.accounts.filter { $0.retiredUntil == nil }.count > 1 ? entry.name : nil
            var info = content.userInfo
            info["localAccountId"] = local
            info["enriched"] = "1"
            var updatedEvent = event
            if event.title != nil {
                let text = EventAlertText.served(event, subtitle: content.subtitle, body: content.body, account: account)
                content.title = text.title
                content.subtitle = text.subtitle
                content.body = text.body
                content.categoryIdentifier = EventAlertPayload.category(join: event.join, location: event.location)
            } else if let stored = model.context.eventAlertEvent(event) {
                let text = EventAlertText(event: stored, account: account)
                content.title = text.title
                content.subtitle = text.subtitle
                content.body = text.body
                content.categoryIdentifier = EventAlertPayload.category(join: stored.join, location: stored.location)
                if let join = stored.join { info["join"] = join.absoluteString }
                if let location = stored.location { info["location"] = location }
                if updatedEvent.calendarColor == nil, let color = stored.calendarColor {
                    updatedEvent.calendarColor = color
                    info["calendarColor"] = color
                }
            } else if !event.enriched && content.title.isEmpty {
                return nil
            }
            content.userInfo = info
            content.threadIdentifier = "\(local)/calendar"
            content.interruptionLevel = .timeSensitive
            if replacing != nil { content.sound = nil }
            let finalContent = AlertArt.decorate(content, event: updatedEvent)
            let id = replacing ?? EventAlertPayload.notificationId(local: local, href: event.eventHref, start: event.start)
            return UNNotificationRequest(identifier: id, content: finalContent, trigger: nil)
        }
        guard let payload = AlertPayload(userInfo: content.userInfo), payload.enriched,
              let local = payload.localAccountId, let device = payload.deviceId,
              let model = app?.models.first(where: { $0.id == local }),
              !removed.contains(local), !AppState.isSample(local), level(local) != .off,
              (try? model.context.storedServerAccountId()) == payload.accountId,
              (try? model.context.pushRegistration())?.id == device,
              PushEnvelope.place(payload, in: content, directory: .load(from: directoryURL), access: model.access),
              !model.context.handledAlertMessages([payload.emailId]).contains(payload.emailId) else { return nil }
        if replacing != nil { content.sound = nil }
        let finalContent = AlertArt.decorate(content, payload: payload)
        let id = replacing ?? AlertPayload.notificationId(local: local, emailId: payload.emailId)
        return UNNotificationRequest(identifier: id, content: finalContent, trigger: nil)
    }
    #endif

    /// If the extension left a push with only IDs, the app fills in the message.
    /// It posts the alert with the sender, subject and the code or link. Callbacks for
    /// the same push share one fetch and one alert. `replacing`: the system's generic alert is already showing, so
    /// the full one comes without a second sound and the generic one goes.
    func enrich(_ pushed: AlertPayload, badge: Int?, replacing: Bool = false) async -> Bool {
        guard !pushed.enriched else { return false }
        let key = "\(pushed.localAccountId ?? "")/\(pushed.deviceId ?? "")/\(pushed.accountId)/\(pushed.emailId)"
        if let running = enriching[key] { return await running.value }
        let task = Task { @MainActor [weak self] () -> Bool in
            await self?.fillIn(pushed, badge: badge, replacing: replacing) ?? false
        }
        enriching[key] = task
        let done = await task.value
        // Kept a while for the other callback of the same push.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            if self?.enriching[key] == task { self?.enriching[key] = nil }
        }
        return done
    }

    private func fillIn(_ pushed: AlertPayload, badge: Int?, replacing: Bool) async -> Bool {
        // An account with alerts off shows nothing of its mail, though a push sent before it was turned off arrives.
        guard let model = await model(for: pushed), level(model.id) != .off,
              let message = try? await model.context.alertMessage(emailId: pushed.emailId), level(model.id) != .off,
              // Accounts added or removed during the fetch: still surely this one's.
              await self.model(for: pushed) === model else { return false }
        var payload = pushed
        let multi = (app?.models.filter { !AppState.isSample($0.id) }.count ?? 0) > 1
        let text = AlertText(kind: payload.kind, message: message, account: multi ? model.record.name : nil)
        payload.code = text.code
        payload.link = text.link
        payload.enriched = true
        payload.localAccountId = model.id
        if payload.from == nil { payload.from = message.from?.email }
        if payload.fromName == nil { payload.fromName = message.from?.name }
        if payload.kind == .invite, payload.inviteStart == nil,
           let item = model.context.alertInvitation(emailId: payload.emailId)?.item {
            payload.inviteStart = item.start
            payload.inviteEnd = item.end
        }
        await post(text, payload: payload, badge: badge, sound: !replacing)
        if replacing {
            // The system may show its alert a moment after the app hears of the push.
            let same: (AlertPayload) -> Bool = {
                !$0.enriched && $0.accountId == pushed.accountId && $0.emailId == pushed.emailId && $0.deviceId == pushed.deviceId
            }
            await removeDelivered(where: same)
            try? await Task.sleep(for: .seconds(1))
            await removeDelivered(where: same)
        }
        return true
    }

    /// Posts an alert under an id and a thread group of its local account, so accounts whose servers use the same ids
    /// never replace or group each other's alerts.
    func post(_ text: AlertText, payload: AlertPayload, badge: Int? = nil, sound: Bool = true) async {
        let local = payload.localAccountId ?? payload.accountId
        let c = UNMutableNotificationContent()
        c.title = text.title
        c.subtitle = text.subtitle
        c.body = text.body
        if let model = app?.models.first(where: { $0.id == payload.localAccountId }) {
            c.categoryIdentifier = AlertCategory.allowed(payload.category, writable: model.access.writable, submit: model.access.canSend)
        } else { c.categoryIdentifier = payload.category }
        c.threadIdentifier = payload.group(local: local)
        c.userInfo = payload.userInfo
        // As the server sends it (apns.md "Payload"): other mail arrives silently.
        let signIn = payload.kind == .code || payload.kind == .link
        c.interruptionLevel = signIn ? .timeSensitive : payload.quiet ? .passive : .active
        c.sound = sound && !payload.quiet ? UNNotificationSound(named: UNNotificationSoundName(payload.kind == .invite ? "calendar.caf" : "mail.caf")) : nil
        c.badge = badge.map { NSNumber(value: $0) }
        let finalContent = await AlertArt.decorateAsync(c, payload: payload)
        let id = AlertPayload.notificationId(local: local, emailId: payload.emailId)
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: finalContent, trigger: nil))
    }

    /// The account a delivered alert is for: the one it names, else the one `model(for:)` is sure of.
    func owner(of p: AlertPayload, including extra: AccountModel? = nil) async -> AccountModel? {
        if let local = p.localAccountId { return extra?.id == local ? extra : app?.models.first { $0.id == local } }
        return await model(for: p, including: extra)
    }

    /// The ids of delivered alerts whose payload `matches`.
    func deliveredAlerts(where matches: (AlertPayload) async -> Bool) async -> [String] {
        guard started else { return [] }
        var ids: [String] = []
        for n in await UNUserNotificationCenter.current().deliveredNotifications() {
            if let p = AlertPayload(userInfo: n.request.content.userInfo), await matches(p) { ids.append(n.request.identifier) }
        }
        return ids
    }

    /// Takes away delivered alerts whose payload `matches`.
    func removeDelivered(where matches: (AlertPayload) -> Bool) async {
        guard started else { return }
        let center = UNUserNotificationCenter.current()
        let ids = await center.deliveredNotifications().compactMap { n -> String? in
            guard let p = AlertPayload(userInfo: n.request.content.userInfo), matches(p) else { return nil }
            return n.request.identifier
        }
        if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }

    // MARK: After a sync

    /// After an account syncs: its alerts for mail since read or moved out of the Inbox, here or on another device,
    /// go, and on the iPhone the app icon's badge becomes the Inbox unread count again.
    func synced(_ model: AccountModel) {
        // Only in the app: the notification center needs an app bundle (`install`).
        guard started, !AppState.isSample(model.id), !removed.contains(model.id) else { return }
        // A new account's server id is known once it has synced: it joins the extension's list then.
        let saved = PushDirectory.load(from: directoryURL).accounts.first { $0.id == model.id }
        if (saved?.writable != model.access.writable || saved?.submit != model.access.canSend),
           (try? model.context.storedServerAccountId()) != nil {
            Task { await writeDirectory() }
        }
        #if os(macOS)
        if saved?.alerts == true, saved?.deviceId != nil { scheduleRecoveryScan() }
        #endif
        // A sync that finishes during a prune gets one more after it.
        guard !pruning.contains(model.id) else { pruneAgain.insert(model.id); return }
        pruning.insert(model.id)
        Task {
            repeat {
                pruneAgain.remove(model.id)
                await pruneDelivered(for: model)
                await updateBadge()
            } while pruneAgain.contains(model.id)
            pruning.remove(model.id)
        }
    }

    private func pruneDelivered(for model: AccountModel) async {
        let center = UNUserNotificationCenter.current()
        var alerts: [String: [String]] = [:]
        var gone: [String] = []
        for n in await center.deliveredNotifications() {
            #if os(macOS)
            // A delayed extension or an alert delivered while the Mac app was quit
            // can miss both delegate callbacks. Never replay older notifications.
            if PushEnvelope.isWrapped(n.request.content.userInfo) {
                if let envelope = PushEnvelope(n.request.content.userInfo),
                   envelope.isRecent(for: model.id, delivered: n.date) {
                    _ = await recover(envelope, replacing: n.request.identifier)
                }
                continue
            }
            #endif
            // A generic alert counts only when it is surely this account's.
            guard let p = AlertPayload(userInfo: n.request.content.userInfo), !p.isTest, await owner(of: p) === model else { continue }
            alerts[p.emailId, default: []].append(n.request.identifier)
            // Delivered well before this sync and still not stored: deleted for good since (the sync would have
            // brought it otherwise), so its alert opens nothing.
            if n.date < Date().addingTimeInterval(-300), !model.context.hasAlertMessage(emailId: p.emailId, threadId: p.threadId) {
                gone.append(n.request.identifier)
            }
        }
        // Only mail this account's store has, so an alert from another account that shares the server id stays.
        let handled = model.context.handledAlertMessages(Array(alerts.keys))
        let ids = handled.flatMap { alerts[$0] ?? [] } + gone
        if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }

    /// Computes the app/dock badge count according to `badgePreference` across all active accounts.
    public func badgeCount() -> Int {
        guard badgePreference != .off else { return 0 }
        let active = (app?.models ?? []).filter { !AppState.isSample($0.id) && !removed.contains($0.id) }
        #if os(iOS)
        let counted = active.filter { level($0.id) != .off }
        #else
        let counted = active
        #endif
        switch badgePreference {
        case .important:
            return counted.reduce(0) { total, model in
                if let imp = model.lanes.first(where: { $0.id == "important" }) {
                    return total + imp.unread
                }
                return total + model.context.inboxUnread()
            }
        case .allInbox:
            return counted.reduce(0) { $0 + $1.context.inboxUnread() }
        case .off:
            return 0
        }
    }

    /// Updates the system app icon / dock tile badge across platforms.
    public func updateBadge() async {
        guard started else { return }
        let count = badgeCount()
        #if os(iOS)
        try? await UNUserNotificationCenter.current().setBadgeCount(count)
        #else
        NSApp.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
        #endif
    }

    /// Settings' "Send a Test Alert": a made-up sign-in code alert, so the buttons can be tried without mail.
    public func sendTestAlert(for model: AccountModel) async {
        if permission == .notDetermined { await requestPermission() }
        let payload = AlertPayload(accountId: (try? model.context.storedServerAccountId()) ?? "", emailId: "test-\(UUID().uuidString)",
                                   threadId: "test", kind: .code, code: "482913", enriched: true, localAccountId: model.id, isTest: true)
        let message = AlertMessage(from: EmailAddress(name: "courier", email: "test@example.test"),
                                   subject: "Your test sign-in code", preview: "", keyFacts: [KeyFactDTO(kind: "code", value: "482913")])
        await post(AlertText(kind: .code, message: message), payload: payload)
    }
}

/// Hands everything to `AlertCenter`. The completion-handler forms, called back on the main actor: with the async
/// forms the system's completion runs wherever the method returns, and UIKit aborts when that is off the main thread
/// (opening an alert crashed the app).
final class AlertDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completion: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        let content = notification.request.content
        // Read only, by the payload parsers: the plist values a push carries.
        nonisolated(unsafe) let info = content.userInfo
        let isPush = notification.request.trigger is UNPushNotificationTrigger
        let passive = content.interruptionLevel == .passive
        let badge = content.badge?.intValue
        Task { @MainActor in completion(await Self.presentation(info: info, isPush: isPush, passive: passive, badge: badge)) }
    }

    @MainActor private static func presentation(info: [AnyHashable: Any], isPush: Bool, passive: Bool, badge: Int?) async
        -> UNNotificationPresentationOptions {
        // A quiet alert (kind other, a burst) goes to the list without a banner or sound, as it would in the background.
        let shown: UNNotificationPresentationOptions = passive ? [.list] : [.banner, .list, .sound]
        #if os(macOS)
        if isPush, PushEnvelope.isWrapped(info) {
            guard let envelope = PushEnvelope(info) else { return shown }
            return await AlertCenter.shared.recover(envelope) ? [] : shown
        }
        #endif
        if isPush, let event = EventAlertPayload(userInfo: info) {
            guard let m = await AlertCenter.shared.model(for: event), AlertCenter.shared.eventAlertsShown(m.id) else { return [] }
            return await AlertCenter.shared.enrich(event) ? [] : shown
        }
        guard isPush, let payload = AlertPayload(userInfo: info) else {
            return shown
        }
        // An account with alerts off shows nothing, as a push its server sent before the Off arrived would otherwise.
        if !payload.isTest {
            // Nor does one it can't place in an account with alerts on (removed, say, or ambiguous): the app has
            // nothing to fill it in from, and the alert would name no account.
            guard let m = await AlertCenter.shared.model(for: payload), AlertCenter.shared.level(m.id) != .off else { return [] }
        }
        return await AlertCenter.shared.enrich(payload, badge: badge) ? [] : shown
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping @Sendable () -> Void) {
        let content = response.notification.request.content
        // Read only, by the payload parsers: the plist values a push carries.
        nonisolated(unsafe) let info = content.userInfo
        let action = response.actionIdentifier
        let text = (response as? UNTextInputNotificationResponse)?.userText
        let request = response.notification.request.identifier
        let subject = content.subtitle.isEmpty ? nil : content.subtitle
        Task { @MainActor in
            guard !PushEnvelope.isWrapped(info) else { return completion() }
            if let event = EventAlertPayload(userInfo: info) {
                await AlertCenter.shared.handle(action: action, event: event)
            } else if let payload = AlertPayload(userInfo: info) {
                await AlertCenter.shared.handle(action: action, payload: payload, text: text, request: request, subject: subject)
            }
            completion()
        }
    }
}
