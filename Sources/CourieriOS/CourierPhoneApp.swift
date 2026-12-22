#if os(iOS)
import CoreSpotlight
import MailCore
import MailUI
import SwiftUI
import UIKit

@main
struct CourierPhoneApp: App {
    @UIApplicationDelegateAdaptor(PhoneAppDelegate.self) private var delegate
    @State private var app: AppState
    @Environment(\.scenePhase) private var phase

    init() {
        let app = AppState.make()
        _app = State(initialValue: app)
        AlertCenter.shared.attach(app)
        CourierIntentBridge.shared.app = app
        PhoneAppDelegate.app = app
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if CommandLine.arguments.contains("--review-demo") {
                SplitReviewPreview()
            } else {
                root
            }
            #else
            root
            #endif
        }
        .onChange(of: phase) { _, now in
            #if DEBUG
            if CommandLine.arguments.contains("--review-demo") { return }
            #endif
            switch now {
            case .active:
                Background.resume(app)
                PhoneAppDelegate.consumePendingShortcut()
            case .background:
                Background.suspend(app)
            default: break
            }
        }
    }

    private var root: some View {
        PhoneRoot()
            .courierOpenItems(app)
            .onContinueUserActivity(CourierActivityType.viewThread) { app.handleUserActivity($0) }
            .onContinueUserActivity(CourierActivityType.composeDraft) { app.handleUserActivity($0) }
            .onContinueUserActivity(CourierActivityType.viewCalendar) { app.handleUserActivity($0) }
            .onContinueUserActivity(CSSearchableItemActionType) { app.handleUserActivity($0) }
            .toggleStyle(ThemedSwitch())
            .environment(app)
            .dynamicTypeSize(...TextSize.largest)
    }
}

/// The system's push callbacks (design.md "Push") and Home Screen Quick Action routing.
final class PhoneAppDelegate: NSObject, UIApplicationDelegate {
    @MainActor static weak var app: AppState?
    @MainActor private static var pendingShortcutType: String?

    func application(_ application: UIApplication, willFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AlertCenter.shared.install()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let shortcut = options.shortcutItem {
            Self.pendingShortcutType = shortcut.type
        }
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = PhoneSceneDelegate.self
        return config
    }

    func application(_ application: UIApplication, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(Self.handleShortcut(shortcutItem.type))
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AlertCenter.shared.didRegister(deviceToken: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        AlertCenter.shared.didFailToRegister(error)
    }

    @MainActor @discardableResult
    static func handleShortcut(_ type: String) -> Bool {
        guard let app, app.loaded, let current = app.current else {
            pendingShortcutType = type
            return true
        }
        pendingShortcutType = nil
        switch type {
        case CourierShortcutType.compose:
            app.compose(reply: false)
            return true
        case CourierShortcutType.search:
            current.selectedMailbox = .search("")
            return true
        case CourierShortcutType.calendar:
            let login = app.inboxOwner(for: current)
            guard login.hasCalendar else { return false }
            if current !== login { _ = app.switchAccount(to: login.id) }
            login.dayPanel = true
            return true
        default:
            return false
        }
    }

    @MainActor
    static func consumePendingShortcut() {
        guard let pending = pendingShortcutType, let app, app.loaded, app.current != nil else { return }
        _ = handleShortcut(pending)
    }
}

/// Scene delegate forwarding Home Screen Quick Actions on warm and cold scene connections.
final class PhoneSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        if let shortcut = connectionOptions.shortcutItem {
            _ = PhoneAppDelegate.handleShortcut(shortcut.type)
        }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(PhoneAppDelegate.handleShortcut(shortcutItem.type))
    }
}

/// Before the app suspends, inside a background task: the open composer's text is saved, drafts and commands go out,
/// push stops, and the WAL is checkpointed, so no request or SQLite lock is open while suspended (design.md
/// "Background and storage").
/// The task ends when that is done, when the app comes back, or when iOS calls time: then what is still out is
/// cancelled and the WAL checkpointed first.
@MainActor enum Background {
    private static var task = UIBackgroundTaskIdentifier.invalid
    private static var suspended = false
    /// Counts trips to the background: the work of an earlier trip ends nothing of a later one.
    private static var trip = 0
    private static var work: Task<Void, Never>?

    static func suspend(_ app: AppState) {
        guard !suspended else { return }
        suspended = true
        trip += 1
        let mine = trip
        end()
        // What is typed in an open composer is queued now, ahead of the suspend that waits for queued saves.
        app.composerSession?.flush()
        // Numbered now: a resume before the work below starts must still come after it.
        let steps = app.beginSuspend()
        task = UIApplication.shared.beginBackgroundTask(withName: "finish-writes") {
            // iOS needs the task ended before this returns. Only this trip's work is cut short; a later trip's isn't.
            MainActor.assumeIsolated {
                if mine == trip, suspended {
                    work?.cancel()
                    // The WALs are checkpointed here, before the task ends: the cancels below may run only later.
                    app.checkpointAllNow()
                    Task { await app.outOfBackgroundTime(steps) }
                }
                end(trip: mine)
            }
        }
        work = Task {
            await app.suspendAll(steps)
            end(trip: mine)
        }
    }

    static func resume(_ app: AppState) {
        // An alert's button that launched the app in the background stopped every account's work too.
        if AlertCenter.shared.takeActionSuspension(), !suspended { return app.resumeAll() }
        guard suspended else { return app.reconnectAll() }
        suspended = false
        trip += 1
        app.resumeAll()
        end()
    }

    private static func end(trip t: Int? = nil) {
        guard t == nil || t == trip, task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

extension AppState {
    /// The iPhone's app state. Debug builds open only a synthetic profile with `--profile <dir>` (made by
    /// `courier-bench make-profile` or `make-mockup`; "~" is the app's data container). A folder that is not a
    /// profile stops the app, so a typo never opens real account data.
    static func make() -> AppState {
        #if DEBUG
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--profile") {
            // A flag with no folder stops too: it never falls through to real accounts.
            guard i + 1 < args.count else { fatalError("--profile needs a folder") }
            let dir = URL(fileURLWithPath: (args[i + 1] as NSString).expandingTildeInPath).standardizedFileURL
            do {
                return AppState(preset: try profileAccount(dir))
            } catch {
                fatalError("can't open the profile \(dir.path): \(error)")
            }
        }
        #endif
        return AppState()
    }
}

struct PhoneRoot: View {
    @Environment(AppState.self) private var app

    var body: some View {
        Group {
            if let model = app.current {
                InboxScreen(model: model).id(model.id)
            } else if app.loaded {
                SignInView()
            } else {
                Theme.ground.ignoresSafeArea()
            }
        }
        .onChange(of: app.loaded, initial: true) { _, loaded in
            if loaded { PhoneAppDelegate.consumePendingShortcut() }
        }
        .sheet(item: Bindable(app).composer) { _ in
            if let (model, draft) = app.openDraft() {
                PhoneComposer(model: model, draft: draft) { app.composer = nil }
                    .presentationDetents([.large])
            }
        }
    }
}
#else
/// The iPhone app builds only for iOS; `swift build` on a Mac builds this stub.
@main enum CourierPhoneApp { static func main() {} }
#endif
