#if os(iOS)
import MailCore
import MailUI
import SwiftUI
import UIKit

/// Settings, from the title menu or by holding an avatar: appearance, swipe actions, compose, notifications,
/// and accounts (design.md "iPhone").
struct SettingsSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var removing: AccountModel?
    @AppStorage(SwipeSettings.leadingKey) private var leading = SwipeSettings.defaultLeading
    @AppStorage(SwipeSettings.trailingKey) private var trailing = SwipeSettings.defaultTrailing
    @AppStorage(SwipeSettings.leading2Key) private var leading2 = SwipeSettings.defaultLeading2
    @AppStorage(SwipeSettings.trailing2Key) private var trailing2 = SwipeSettings.defaultTrailing2

    private var composeModel: AccountModel? { app.current ?? app.loginModels.first }

    var body: some View {
        NavigationStack {
            List {
                Section("Appearance") {
                    ThemePicker()
                    PhoneThemePreviewCard()
                        .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
                }
                .listRowBackground(Theme.card)

                Section("Swipe Actions") {
                    swipe("Swipe Right (Full)", $leading)
                    swipe("Swipe Right (Partial)", $leading2)
                    swipe("Swipe Left (Full)", $trailing)
                    swipe("Swipe Left (Partial)", $trailing2)
                }
                .listRowBackground(Theme.card)

                Section("Mail") {
                    if let target = composeModel {
                        NavigationLink("Compose") {
                            ComposeSettingsView(model: target)
                                .scrollContentBackground(.hidden)
                                .background(Theme.ground)
                                .navigationTitle("Compose")
                        }
                    }
                    NavigationLink("Notifications") {
                        NotificationSettings()
                            .scrollContentBackground(.hidden)
                            .background(Theme.ground)
                            .navigationTitle("Notifications")
                    }
                    if Bundle.main.object(forInfoDictionaryKey: "CourierDefaultMailEnabled") as? Bool == true,
                       let settings = URL(string: UIApplication.openDefaultApplicationsSettingsURLString) {
                        Link("Default Email App", destination: settings)
                            .foregroundStyle(Theme.accent)
                    }
                }
                .listRowBackground(Theme.card)

                ForEach(app.unopened, id: \.record.id) { u in
                    Section(u.record.name) {
                        SettingsProblem("Couldn’t open this account. \(u.reason)") { Task { await app.retryOpen(u.record.id) } }
                    }
                    .listRowBackground(Theme.card)
                }

                // Shared inboxes belong to a login and never offer their own sign-in or removal.
                ForEach(app.loginModels) { m in
                    Section {
                        HStack {
                            AccountAvatar(name: m.record.name, color: app.color(of: m),
                                          current: app.current.map { app.inboxOwner(for: $0) === m } ?? false, size: 30)
                            VStack(alignment: .leading) {
                                Text(m.record.name).foregroundStyle(Theme.ink)
                                if !AppState.isSample(m.id) {
                                    Text(m.record.sessionURL.host() ?? "").font(.caption).foregroundStyle(Theme.secondary)
                                }
                            }
                        }
                        pane("Splits", m) { SplitsSettingsView(model: m) }
                        if m.access.canSend { pane("Quick Actions", m) { QuickActionsList(model: m) } }
                        if app.loginModels.count > 1, m.access.canSend {
                            pane("Signatures", m) {
                                ComposeSettingsView(model: m)
                                    .scrollContentBackground(.hidden)
                                    .background(Theme.ground)
                            }
                        }
                        sharedSettings(for: m)
                        if m.hasCalendar {
                            pane("Calendar", m) { CalendarSettingsView(model: m) }
                        }
                        if !AppState.isSample(m.id), !m.record.isMailOnly {
                            pane("Routing Rules", m) { RoutingRulesView(model: m) }
                            pane("Mailbox", m) { ServerSettingsView(model: m) }
                            pane("Signed-In Devices", m) {
                                Form { DevicesView(model: m) }
                                    .scrollContentBackground(.hidden)
                                    .background(Theme.ground)
                            }
                            pane("Cloudflare Access", m) { AccessSettingsView(model: m) }
                        }
                        // A `--profile` run's account is the bench's folder, not this iPhone's to delete.
                        if m.id != AppState.profileAccountId {
                            Button("Remove Account", role: .destructive) { removing = m }
                        }
                    } header: {
                        Text(m.record.name)
                    }
                    .listRowBackground(Theme.card)
                }

                Section {
                    Button { adding = true } label: {
                        Label("Add Account", systemImage: "plus").foregroundStyle(Theme.accent)
                    }
                }
                .listRowBackground(Theme.card)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.ground)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarBackground(Theme.ground, for: .navigationBar)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $adding) {
                SignInView(added: { adding = false }, cancel: { adding = false })
                    .presentationBackground(Theme.ground)
                    .tint(Theme.accent)
            }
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
        .tint(Theme.accent)
    }

    private func sharedSettings(for login: AccountModel) -> some View {
        ForEach(app.models.filter { $0.record.isShared && app.inboxOwner(for: $0) === login }) { share in
            NavigationLink(share.record.name) {
                List {
                    SharedAccessLabel(model: share)
                        .listRowBackground(Theme.card)
                    if share.access.hasActivity {
                        pane("Activity", share) {
                            SharedActivityView(model: share) { threadId in
                                dismiss()
                                app.showThread(threadId, in: share)
                            }
                            .scrollContentBackground(.hidden)
                            .background(Theme.ground)
                        }
                        .listRowBackground(Theme.card)
                    }
                    pane("Splits", share) { SplitsSettingsView(model: share) }
                        .listRowBackground(Theme.card)
                    if share.access.canSend {
                        pane("Quick Actions", share) { QuickActionsList(model: share) }
                            .listRowBackground(Theme.card)
                    }
                }
                .scrollContentBackground(.hidden)
                .background(Theme.ground)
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

    /// A swipe's action: a built-in one, a quick action of the current account, or none.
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

/// Live compact preview card showing Vellum vs Clean typography, warm paper, and terracotta unread dot.
private struct PhoneThemePreviewCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Important")
                    .scaledFont(15, weight: .semibold, design: Theme.titleDesign)
                    .foregroundStyle(Theme.emphasis)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Theme.tabOn, in: Capsule())
                Text("Other")
                    .scaledFont(14, weight: .medium)
                    .foregroundStyle(Theme.secondary)
                Spacer()
            }
            HStack(alignment: .top, spacing: 8) {
                Circle().fill(Theme.unreadDot).frame(width: 6, height: 6).padding(.top, 6)
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Nora Ellis").scaledFont(14, weight: .semibold).foregroundStyle(Theme.ink)
                        Spacer()
                        Text("9:32 AM").scaledFont(12).foregroundStyle(Theme.secondary)
                    }
                    Text("First light at the pass").scaledFont(14, weight: .medium).foregroundStyle(Theme.ink)
                    Text("The second frame is the one.").scaledFont(13).foregroundStyle(Theme.secondary).lineLimit(1)
                }
            }
        }
        .padding(14)
        .background {
            ZStack(alignment: .bottom) {
                Theme.ground
                VellumPaper()
                VellumLandscape(showsSun: false).frame(height: 44).opacity(0.6)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.raisedEdge, lineWidth: 1))
        .accessibilityHidden(true)
    }
}
#endif
