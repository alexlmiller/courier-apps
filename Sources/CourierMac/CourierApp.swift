import MailCore
import MailUI
import SwiftUI

@main
struct CourierApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var delegate
    @State private var app: AppState

    init() {
        let app = AppState.make()
        _app = State(initialValue: app)
        AlertCenter.shared.attach(app)
        MeetingBar.shared.app = app
        CourierIntentBridge.shared.app = app
    }

    var body: some Scene {
        WindowGroup("courier", id: "main") {
            RootView()
                .courierOpenItems(app)
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .environment(app)
                .frame(minWidth: 900, minHeight: 560)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    app.reconnectAll()
                }
        }
        // The Main artboard: no title bar, the rail and header run to the top edge.
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Message") { app.compose(reply: false) }.keyboardShortcut("n")
                    .disabled(app.current?.access.canDraft != true)
                Button("Import Calendar File…") { app.incoming.choosingFile = true }
                    .disabled(app.current == nil || (app.composer != nil && !app.composerMinimized))
            }
            CommandGroup(replacing: .printItem) {
                Button("Print Conversation…") { MacWindow.active?.printCurrentThread() }
                    .keyboardShortcut("p")
                    .disabled(MacWindow.active?.place != .thread)
            }
            CommandGroup(after: .toolbar) {
                MeetingBarToggle()
            }
            CommandGroup(before: .windowList) {
                MainWindowCommand()
                Divider()
            }
            CommandMenu("Go") {
                Button("Command Palette…") { app.paletteOpen = true }.keyboardShortcut("k")
                Divider()
                MailboxMenuItems(window: { MacWindow.active }, model: app.current,
                                 hasCalendar: app.current.map { app.inboxOwner(for: $0).hasCalendar } ?? false)
                Divider()
                Button("Next Account") { MacWindow.forMenu?.cycleAccount(1) }.keyboardShortcut(.tab, modifiers: .control).disabled(app.loginModels.count < 2)
                Button("Previous Account") { MacWindow.forMenu?.cycleAccount(-1) }.keyboardShortcut(.tab, modifiers: [.control, .shift]).disabled(app.loginModels.count < 2)
            }
            CommandMenu("Message") {
                Button("Reply") { MacWindow.forMenu?.reply(all: false) }.keyboardShortcut("r")
                Button("Reply All") { MacWindow.forMenu?.reply(all: true) }.keyboardShortcut("r", modifiers: [.command, .option])
                Button("Forward") { MacWindow.forMenu?.forward() }.keyboardShortcut("f", modifiers: [.command, .shift])
                Divider()
                Button(app.composerSession?.primarySendLabel ?? "Send") {
                    if MacWindow.active?.window?.isKeyWindow == true, let s = app.composerSession { app.send(s) }
                }
                    .keyboardShortcut(.return)
                    .disabled(app.composerSession.map { $0.sending } ?? true)
                if let s = app.composerSession, s.thread != nil {
                    Button("Send") { if MacWindow.active?.window?.isKeyWindow == true { app.send(s, done: false) } }
                        .keyboardShortcut(.return, modifiers: [.command, .shift])
                        .disabled(s.sending)
                }
                Button(app.current?.doneLabel ?? "Done") { MacWindow.forMenu?.act(.done) }.keyboardShortcut("e")
                Button("Mark as Read or Unread") { MacWindow.forMenu?.act(.read) }.keyboardShortcut("u", modifiers: [.command, .shift])
                MessageMenuItems()
                Divider()
                Button("Sync Now") { app.refreshAll() }.keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }

        Settings {
            MacSettingsView()
                .environment(app)
                .frame(minWidth: 740, idealWidth: 840, minHeight: 480, idealHeight: 560)
        }
        .windowResizability(.contentMinSize)
    }
}

private enum MacSettingsPane: String, CaseIterable, Identifiable, Hashable {
    case accounts
    case appearance
    case compose
    case defaultApps
    case activity
    case splits
    case calendar
    case routing
    case quickActions
    case server
    case access
    case notifications

    var id: String { rawValue }

    var title: String {
        switch self {
        case .activity: "Activity"
        case .accounts: "Accounts"
        case .appearance: "Appearance"
        case .compose: "Compose"
        case .defaultApps: "Default Apps"
        case .splits: "Splits"
        case .calendar: "Calendar"
        case .routing: "Routing Rules"
        case .quickActions: "Quick Actions"
        case .server: "Mailbox"
        case .access: "Cloudflare Access"
        case .notifications: "Notifications"
        }
    }

    var icon: String {
        switch self {
        case .activity: "clock"
        case .accounts: "person.crop.circle"
        case .appearance: "paintpalette"
        case .compose: "square.and.pencil"
        case .defaultApps: "checkmark.app"
        case .splits: "rectangle.split.3x1"
        case .calendar: "calendar"
        case .routing: "arrow.triangle.branch"
        case .quickActions: "bolt"
        case .server: "tray"
        case .access: "lock.shield"
        case .notifications: "bell.badge"
        }
    }
}

private struct MacSettingsView: View {
    @Environment(AppState.self) private var app
    @State private var selected: MacSettingsPane? = .accounts

    private var availablePanes: [MacSettingsPane] {
        var panes: [MacSettingsPane] = [.accounts, .appearance]
        if let model = app.current {
            if model.access.canSend { panes.append(.compose) }
        }
        panes.append(.defaultApps)
        if let model = app.current {
            let owner = app.inboxOwner(for: model)
            panes.append(.splits)
            if owner.hasCalendar { panes.append(.calendar) }
            if model.access.canSend { panes.append(.quickActions) }
            if model.record.isShared { panes.append(.activity) }
            // The sample account has no server: nothing for these panes to read or change.
            if !AppState.isSample(owner.id), !owner.record.isMailOnly {
                panes.append(.routing)
                panes.append(.server)
                panes.append(.access)
            }
        }
        if app.loginModels.contains(where: { !AppState.isSample($0.id) }) {
            panes.append(.notifications)
        }
        return panes
    }

    private var activePane: MacSettingsPane {
        if let selected, availablePanes.contains(selected) { return selected }
        return .accounts
    }

    /// Activity and split edits belong to the selected mailbox. Personal settings stay with its login.
    private var settingsModel: AccountModel? {
        guard let model = app.current else { return nil }
        switch activePane {
        case .calendar, .routing, .server, .access: return app.inboxOwner(for: model)
        default: return model
        }
    }

    /// Settings have a row of tabs at the top and no sidebar (design.md "Layout", R3MacSettings).
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 26) {
                        ForEach(availablePanes, id: \.self) { pane in
                            let on = pane == activePane
                            Button { selected = pane } label: {
                                ZStack {
                                    Text(pane.title).font(.system(size: 14, weight: .semibold)).hidden()
                                    Text(pane.title).font(.system(size: 14, weight: on ? .semibold : .regular))
                                        .foregroundStyle(on ? Theme.ink : Theme.secondary)
                                }
                                .frame(height: 40)
                                .overlay(alignment: .bottom) { if on { Rectangle().fill(Theme.emphasis).frame(height: 2) } }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.leading, 28).padding(.trailing, 12)
                }
                if app.loginModels.count > 1, let current = app.current {
                    let owner = app.inboxOwner(for: current)
                    Menu {
                        ForEach(app.loginModels) { m in
                            Button {
                                _ = app.switchAccount(to: m.id)
                            } label: {
                                if m.id == owner.id {
                                    Label(m.record.name, systemImage: "checkmark")
                                } else {
                                    Text(m.record.name)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(owner.record.name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.ink)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 10)).foregroundStyle(Theme.secondary)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Theme.fill, in: Capsule())
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .padding(.trailing, 18)
                }
            }
            .padding(.top, 6)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            NavigationStack {
                detailView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle(activePane.title)
                    // Every pane but these edits one account: the window says which.
                    .navigationSubtitle([.accounts, .appearance, .defaultApps, .notifications].contains(activePane) ? "" : settingsModel?.record.name ?? "")
            }
            .id(activePane)
        }
        .onChange(of: availablePanes) { _, panes in
            if let s = selected, !panes.contains(s) { selected = .accounts }
        }
    }

    @ViewBuilder private var detailView: some View {
        switch activePane {
        case .activity:
            if let model = app.current {
                SharedActivityView(model: model) { threadId in
                    app.showThread(threadId, in: model)
                    MacWindow.active?.window?.makeKeyAndOrderFront(nil)
                }.id(model.id)
            }
        case .accounts:
            AccountsList()
        case .appearance:
            AppearanceSettings()
        case .compose:
            if let model = app.current {
                ComposeSettingsView(model: model).id(model.id)
            } else {
                AccountsList()
            }
        case .defaultApps:
            DefaultAppsSettings()
        case .splits:
            if let model = app.current {
                SplitsSettingsView(model: model).id(model.id)
            } else {
                AccountsList()
            }
        case .calendar:
            if let model = settingsModel {
                CalendarSettingsView(model: model).id(model.id)
            } else {
                AccountsList()
            }
        case .routing:
            if let model = settingsModel {
                RoutingRulesView(model: model).id(model.id)
            } else {
                AccountsList()
            }
        case .quickActions:
            if let model = app.current {
                QuickActionsList(model: model).id(model.id)
            } else {
                AccountsList()
            }
        case .server:
            if let model = settingsModel {
                ServerSettingsView(model: model).id(model.id)
            } else {
                AccountsList()
            }
        case .access:
            if let model = settingsModel {
                AccessSettingsView(model: model).id(model.id)
            } else {
                AccountsList()
            }
        case .notifications:
            NotificationSettings()
        }
    }
}

extension AppState {
    /// The Mac's app state. Debug builds open only a synthetic profile with `--profile` (Bench.swift).
    static func make() -> AppState {
        #if DEBUG
        if let (record, context) = DebugFlags.profileAccount() {
            let app = AppState(preset: (record, context))
            if let out = DebugFlags.bench, let model = app.current { Task { await Bench(model: model, out: out).run() } }
            if let dir = DebugFlags.drive { Drive.shared = Drive(dir: dir) }
            return app
        }
        #endif
        return AppState()
    }
}

/// The system's push callbacks (design.md "Push"), handed to `AlertCenter`.
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        AlertCenter.shared.install()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MeetingBar.shared.start()
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AlertCenter.shared.didRegister(deviceToken: deviceToken)
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        AlertCenter.shared.didFailToRegister(error)
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        AlertCenter.shared.received(userInfo: userInfo)
    }
}
