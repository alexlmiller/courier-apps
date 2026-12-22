import MailCore
import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Settings › Notifications on both devices (design.md "Push"): which mail alerts on this device, per account. The
/// server applies the level; sign-in codes and links come at every level but Off.
public struct NotificationSettings: View {
    @Environment(AppState.self) private var app
    private var alerts: AlertCenter { AlertCenter.shared }
    @State private var newSenderByAccount: [String: String] = [:]
    @State private var newModeByAccount: [String: SenderAlertMode] = [:]

    public init() {}

    private var accounts: [AccountModel] { app.models.filter { !AppState.isSample($0.id) && !$0.record.usesAppPassword } }

    public var body: some View {
        Form {
            Section("App Badge") {
                Picker("Badge Count", selection: Binding(
                    get: { alerts.badgePreference },
                    set: { alerts.setBadgePreference($0) }
                )) {
                    ForEach(AlertCenter.BadgePreference.allCases) { pref in
                        Text(pref.title).tag(pref)
                    }
                }
            }
            if CourierBuild.pushMode == "relay" {
                Section {
                    Text("Your server encrypts alerts for this device. Courier’s relay and Apple see delivery information such as the device token, timing, size and priority. The relay also sees the sending server.").font(.callout)
                }
            }
            if alerts.permission == .denied {
                Section {
                    Text("Notifications are off for courier on this \(Device.name).")
                    Button("Open System Settings") { Self.openSystemSettings() }
                }
            }
            if let problem = alerts.deviceProblem {
                Section { Text(problem).foregroundStyle(.secondary) }
            }
            if accounts.isEmpty {
                Text("No accounts").foregroundStyle(.secondary)
            }
            ForEach(accounts) { model in
                Section {
                    Picker("Alerts", selection: Binding(get: { alerts.level(model.id) }, set: { alerts.setLevel($0, for: model) })) {
                        ForEach(AlertLevel.allCases) { Text($0.title).tag($0) }
                    }
                    Text(alerts.level(model.id).detail).font(.callout).foregroundStyle(.secondary)
                    if alerts.level(model.id) != .off, alerts.eventAlertsOffered[model.id] == true {
                        Toggle("Event alerts", isOn: Binding(get: { alerts.eventAlerts(model.id) }, set: { alerts.setEventAlerts($0, for: model) }))
                    }
                    if let problem = alerts.problems[model.id] {
                        SettingsProblem(problem) { Task { await alerts.register(model) } }
                    } else if let note = note(model) {
                        Text(note).foregroundStyle(Theme.secondary)
                    }
                    Button("Test on This Device") { Task { await alerts.sendTestAlert(for: model) } }
                        .disabled(alerts.permission == .denied)
                } header: {
                    Text(model.record.name)
                }
                if !model.record.isShared, !model.record.isMailOnly {
                    senderOverridesSection(model)
                }
            }
        }
        .formStyle(.grouped)
        .task {
            await alerts.refreshPermission()
            for model in accounts where !model.record.isShared && !model.record.isMailOnly {
                await model.reloadSenderAlertOverrides()
            }
        }
    }

    private func senderOverridesSection(_ model: AccountModel) -> some View {
        let sorted = model.senderAlertOverrides.sorted { $0.key < $1.key }
        let inputBinding = Binding<String>(
            get: { newSenderByAccount[model.id] ?? "" },
            set: { newSenderByAccount[model.id] = $0 }
        )
        let modeBinding = Binding<SenderAlertMode>(
            get: { newModeByAccount[model.id] ?? .alert },
            set: { newModeByAccount[model.id] = $0 }
        )
        let cleaned = inputBinding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let canAdd = !cleaned.isEmpty && (cleaned.contains("@"))
        return Section("VIP & Muted Senders · \(model.record.name)") {
            ForEach(sorted, id: \.key) { address, mode in
                HStack(spacing: 8) {
                    Text(address).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(mode == .alert ? "VIP" : "Muted")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(mode == .alert ? Theme.emphasis : Theme.secondary)
                    Button(role: .destructive) {
                        Task { try? await model.setSenderAlertOverride(address: address, mode: nil) }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Theme.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(address)")
                }
            }
            HStack(spacing: 8) {
                TextField("Email or @domain", text: inputBinding, prompt: Text("vip@example.com or @domain.com"))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.emailAddress)
                    #endif
                Picker("Mode", selection: modeBinding) {
                    Text("VIP").tag(SenderAlertMode.alert)
                    Text("Mute").tag(SenderAlertMode.quiet)
                }
                .labelsHidden()
                .fixedSize()
                Button("Add") {
                    let target = cleaned
                    let mode = modeBinding.wrappedValue
                    newSenderByAccount[model.id] = ""
                    Task { try? await model.setSenderAlertOverride(address: target, mode: mode) }
                }
                .disabled(!canAdd)
            }
        }
    }

    private func note(_ model: AccountModel) -> String? {
        guard CourierBuild.pushEnvironment != nil else { return "This build has no push entitlement." }
        guard let a = alerts.availability[model.id] else { return nil }
        if !a.supported { return "This server needs an update for encrypted notifications." }
        if !a.enabled { return "The server hasn't been set up to send notifications yet." }
        return nil
    }

    static func openSystemSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
        #else
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(url) }
        #endif
    }
}
