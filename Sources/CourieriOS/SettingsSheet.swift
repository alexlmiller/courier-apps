#if os(iOS)
import MailCore
import MailUI
import SwiftUI
import UIKit

/// Settings, from the title menu or by holding an avatar: accounts (add, or remove one with its local mail), what
/// each swipe does on this iPhone, and the current account's quick actions (design.md "iPhone").
struct SettingsSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var removing: AccountModel?
    @AppStorage(SwipeSettings.leadingKey) private var leading = SwipeSettings.defaultLeading
    @AppStorage(SwipeSettings.trailingKey) private var trailing = SwipeSettings.defaultTrailing
    @AppStorage(SwipeSettings.leading2Key) private var leading2 = SwipeSettings.defaultLeading2
    @AppStorage(SwipeSettings.trailing2Key) private var trailing2 = SwipeSettings.defaultTrailing2

    var body: some View {
        NavigationStack {
            List {
                Section("Appearance") {
                    ThemePicker()
                }
                if Bundle.main.object(forInfoDictionaryKey: "CourierDefaultMailEnabled") as? Bool == true,
                   let settings = URL(string: UIApplication.openDefaultApplicationsSettingsURLString) {
                    Section {
                        Link("Default Email App", destination: settings)
                    } footer: {
                        Text("Choose Email, then Courier in iPhone Settings.")
                    }
                }
                ForEach(app.unopened, id: \.record.id) { u in
                    Section(u.record.name) {
                        SettingsProblem("Couldn’t open this account. \(u.reason)") { Task { await app.retryOpen(u.record.id) } }
                    }
                }
                // Shared inboxes belong to a login and never offer their own sign-in or removal.
                ForEach(app.loginModels) { m in
                    Section {
                        HStack {
                            AccountAvatar(name: m.record.name, color: app.color(of: m),
                                          current: app.current.map { app.inboxOwner(for: $0) === m } ?? false, size: 30)
                            VStack(alignment: .leading) {
                                Text(m.record.name)
                                if !AppState.isSample(m.id) {
                                    Text(m.record.sessionURL.host() ?? "").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        pane("Splits", m) { SplitsSettingsView(model: m) }
                        if m.access.canSend { pane("Quick Actions", m) { QuickActionsList(model: m) } }
                        sharedSettings(for: m)
                        if m.hasCalendar {
                            pane("Calendar", m) { CalendarSettingsView(model: m) }
                        }
                        if !AppState.isSample(m.id), !m.record.isMailOnly {
                            pane("Routing Rules", m) { RoutingRulesView(model: m) }
                            pane("Mailbox", m) { ServerSettingsView(model: m) }
                            pane("Signed-In Devices", m) { Form { DevicesView(model: m) } }
                            pane("Cloudflare Access", m) { AccessSettingsView(model: m) }
                        }
                        // A `--profile` run's account is the bench's folder, not this iPhone's to delete.
                        if m.id != AppState.profileAccountId {
                            Button("Remove Account", role: .destructive) { removing = m }
                        }
                    } header: {
                        Text(m.record.name)
                    }
                }
                Section {
                    Button { adding = true } label: { Label("Add Account", systemImage: "plus") }
                }
                if app.loginModels.contains(where: { !AppState.isSample($0.id) }) {
                    Section {
                        NavigationLink("Notifications") { NotificationSettings().navigationTitle("Notifications") }
                    }
                }
                Section("Swipe Right on This iPhone") {
                    swipe("Full Swipe", $leading)
                    swipe("Partial Swipe", $leading2)
                }
                Section("Swipe Left on This iPhone") {
                    swipe("Full Swipe", $trailing)
                    swipe("Partial Swipe", $trailing2)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $adding) { SignInView(added: { adding = false }, cancel: { adding = false }) }
            .confirmationDialog("Remove \(removing?.record.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible, presenting: removing) { target in
                // The account the dialog was for, which dismissing may clear from `removing` before this runs.
                Button("Remove Account", role: .destructive) { Task { await app.remove(target.id) } }
            } message: { account in
                if account.id == AppState.sampleAccountId {
                    Text("This deletes the sample mail, calendars and drafts on this device.")
                } else {
                    Text("This iPhone is signed out and its mail and drafts here are deleted. The mail stays on the server.")
                }
            }
        }
    }

    private func sharedSettings(for login: AccountModel) -> some View {
        ForEach(app.models.filter { $0.record.isShared && app.inboxOwner(for: $0) === login }) { share in
            NavigationLink(share.record.name) {
                List {
                    SharedAccessLabel(model: share)
                    if share.access.hasActivity { pane("Activity", share) { SharedActivityView(model: share) } }
                    pane("Splits", share) { SplitsSettingsView(model: share) }
                    if share.access.canSend { pane("Quick Actions", share) { QuickActionsList(model: share) } }
                }
                .navigationTitle(share.record.name)
            }
        }
    }

    /// A pane of one account's settings, titled with the pane and the account.
    private func pane<V: View>(_ title: String, _ m: AccountModel, @ViewBuilder _ content: @escaping () -> V) -> some View {
        NavigationLink(title) {
            content().navigationTitle(title).navigationSubtitle(m.record.name)
        }
    }

    /// A swipe's action: a built-in one, a quick action of the current account, or none. A quick action that was
    /// deleted, or belongs to another account, still shows as chosen, as unavailable here: the swipe does nothing.
    private func swipe(_ title: String, _ selection: Binding<String>) -> some View {
        let quick = app.current?.quickActions.filter(\.isRunnable) ?? []
        let choices = RowAction.swipeChoices.filter { $0 != .remind || app.current?.canSnooze == true }
        let tags = choices.map(\.rawValue) + [SwipeSettings.move] + quick.map { RowAction.quick($0.id).rawValue } + [SwipeSettings.none]
        return Picker(title, selection: selection) {
            ForEach(choices, id: \.rawValue) { a in
                Text(Self.name(a)).tag(a.rawValue)
            }
            Text("Move to Split").tag(SwipeSettings.move)
            ForEach(quick) { q in
                Text(q.name).tag(RowAction.quick(q.id).rawValue)
            }
            Text("None").tag(SwipeSettings.none)
            if !tags.contains(selection.wrappedValue) {
                Text(selection.wrappedValue == RowAction.remind.rawValue ? "Remind Me (Unavailable)" : "Unavailable Quick Action").tag(selection.wrappedValue)
            }
        }
    }

    private static func name(_ a: RowAction) -> String {
        switch a {
        case .read: "Mark as Read or Unread"
        case .star: "Star or Unstar"
        default: a.title()
        }
    }
}
#endif
