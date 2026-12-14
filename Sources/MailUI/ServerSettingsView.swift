import MailCore
import SwiftUI

/// The account's settings that live on its server (design.md "Accounts"): the addresses it sends as, the primary
/// first, and the app ids that may sign up for notifications. Each change saves at once; a removal offers Undo.
/// The Mac's Settings window and the iPhone's Settings both show it.
public struct ServerSettingsView: View {
    let model: AccountModel
    @State private var server: ServerSettings?
    /// The addresses the account has identities for: what the deploy default most likely is, shown until the key
    /// exists.
    @State private var identityAddresses: [String] = []
    @State private var lists = ServerSettingsLists()
    private var sendAs: [String] { get { lists.sendAs } nonmutating set { lists.sendAs = newValue } }
    private var bundleIds: [String] { get { lists.bundleIds } nonmutating set { lists.bundleIds = newValue } }
    private var edited: Set<String> { get { lists.edited } nonmutating set { lists.edited = newValue } }
    @State private var newAddress = ""
    @State private var newBundleId = ""
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var saving = false
    @State private var saves = SerialSaves()
    @State private var resetting: String?
    @State private var undo = SettingsUndo()

    public init(model: AccountModel) { self.model = model }

    /// This app's own id, which the push list has to include for this device to sign up.
    private static let thisApp = CourierBuild.baseID

    public var body: some View {
        Form {
            if let loadError {
                SettingsProblem(loadError) { Task { await load() } }
            } else if let server {
                if let saveError {
                    Section { SettingsProblem(saveError) { Task { await saveEdited() } } }
                }
                sendAsSection(server)
                pushSection(server)
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) { SettingsUndoBar(undo) }
        .animation(.default, value: undo.text)
        .task { await load() }
        .confirmationDialog("Use the server's default list?", isPresented: Binding(get: { resetting != nil }, set: { if !$0 { resetting = nil } }),
                            titleVisibility: .visible, presenting: resetting) { key in
            Button("Use Default", role: .destructive) { Task { await save([key: nil]) } }
        } message: { _ in
            Text("The server goes back to the list it was deployed with.")
        }
    }

    // MARK: Send as

    private func sendAsSection(_ server: ServerSettings) -> some View {
        Section {
            ForEach(sendAs, id: \.self) { address in
                let i = sendAs.firstIndex(of: address) ?? 0
                row(address, note: i == 0 ? "Primary" : nil,
                    primary: i == 0 ? nil : { edit(ServerSettings.sendAsKey) { sendAs.move(fromOffsets: [i], toOffset: 0) } },
                    remove: sendAs.count == 1 ? nil : { remove(address, at: i, key: ServerSettings.sendAsKey) })
            }
            if let granted = model.access.granted {
                if !model.access.canSend { Text("Sending is unavailable. You can still save drafts.").foregroundStyle(.secondary) }
                let available = granted.filter { !sendAs.contains($0) }
                if !available.isEmpty {
                    Menu("Add an address") {
                        ForEach(available, id: \.self) { address in
                            Button(address) { edit(ServerSettings.sendAsKey) { sendAs.append(address) } }
                        }
                    }.disabled(sendAs.count >= ServerSettings.maxSendAs)
                }
                if let url = URL(string: "/admin/", relativeTo: model.record.sessionURL)?.absoluteURL {
                    Link("Manage addresses on the server", destination: url)
                }
            } else {
            addField("Add an address", text: $newAddress, valid: ServerSettings.address(newAddress), list: sendAs,
                     limit: ServerSettings.maxSendAs, isAddress: true) { a in
                edit(ServerSettings.sendAsKey) { sendAs.append(a) }
            }
            }
            if server.sendAs != nil, !edited.contains(ServerSettings.sendAsKey) {
                Button("Use Server Default…") { resetting = ServerSettings.sendAsKey }
            }
        } header: {
            Text("Send As")
        }
    }

    // MARK: Push apps

    private func pushSection(_ server: ServerSettings) -> some View {
        Section {
            if server.bundleIds == nil, !edited.contains(ServerSettings.bundleIdsKey) {
                Text("The list the server was deployed with").foregroundStyle(.secondary)
            } else if bundleIds.isEmpty {
                Text("Any app").foregroundStyle(.secondary)
            }
            ForEach(bundleIds, id: \.self) { id in
                row(id, note: id == Self.thisApp ? "This app" : nil, primary: nil,
                    remove: { remove(id, at: bundleIds.firstIndex(of: id) ?? 0, key: ServerSettings.bundleIdsKey) })
            }
            if !bundleIds.isEmpty, !bundleIds.contains(Self.thisApp) {
                Label("This app isn’t listed: it gets no notifications", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.warning)
                Button("Add This App") { edit(ServerSettings.bundleIdsKey) { bundleIds.append(Self.thisApp) } }
                    .disabled(bundleIds.count >= ServerSettings.maxBundleIds)
            }
            addField("Add an app id", text: $newBundleId, valid: ServerSettings.bundleId(newBundleId), list: bundleIds,
                     limit: ServerSettings.maxBundleIds, isAddress: false) { id in
                edit(ServerSettings.bundleIdsKey) { bundleIds.append(id) }
            }
            if server.bundleIds != nil, !edited.contains(ServerSettings.bundleIdsKey) {
                Button("Use Server Default…") { resetting = ServerSettings.bundleIdsKey }
            }
        } header: {
            Text("Notification Apps")
        }
    }

    // MARK: Save

    /// Saves every key with an edit: each change as it is made, and again from Retry.
    private func saveEdited() async {
        var changes: [String: [String]?] = [:]
        if edited.contains(ServerSettings.sendAsKey) { changes[ServerSettings.sendAsKey] = .some(sendAs) }
        if edited.contains(ServerSettings.bundleIdsKey) { changes[ServerSettings.bundleIdsKey] = .some(bundleIds) }
        guard !changes.isEmpty else { return }
        await save(changes)
    }

    private func remove(_ value: String, at i: Int, key: String) {
        edit(key) {
            if key == ServerSettings.sendAsKey { sendAs.removeAll { $0 == value } } else { bundleIds.removeAll { $0 == value } }
        }
        undo.offer("Removed \(value)") {
            edit(key) {
                if key == ServerSettings.sendAsKey {
                    if !sendAs.contains(value) { sendAs.insert(value, at: min(i, sendAs.count)) }
                } else if !bundleIds.contains(value) {
                    bundleIds.insert(value, at: min(i, bundleIds.count))
                }
            }
        }
    }

    // MARK: Rows

    private func row(_ text: String, note: String?, primary: (() -> Void)?, remove: (() -> Void)?) -> some View {
        HStack {
            Text(text).lineLimit(1).truncationMode(.middle)
            Spacer()
            if let note { Text(note).foregroundStyle(.secondary) }
            #if os(macOS)
            if primary != nil || remove != nil {
                Menu {
                    if let primary { Button("Make Primary", action: primary) }
                    if let remove { Button("Remove", role: .destructive, action: remove) }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Actions for \(text)")
            }
            #endif
        }
        .contextMenu {
            if let primary { Button("Make Primary", action: primary) }
            if let remove { Button("Remove", role: .destructive, action: remove) }
        }
        #if os(iOS)
        .swipeActions {
            if let remove { Button("Remove", role: .destructive, action: remove) }
            if let primary { Button("Make Primary", action: primary).tint(.accentColor) }
        }
        #endif
    }

    /// A field for one more entry: Add takes it once it would pass the server's check and isn't listed yet.
    private func addField(_ prompt: String, text: Binding<String>, valid: String?, list: [String], limit: Int, isAddress: Bool,
                          add: @escaping (String) -> Void) -> some View {
        let canAdd = valid.map { !list.contains($0) } == true && list.count < limit
        let commit = {
            guard canAdd, let valid else { return }
            add(valid)
            text.wrappedValue = ""
        }
        return HStack {
            TextField(prompt, text: text, prompt: Text(isAddress ? "name@example.com" : "com.example.app"))
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(isAddress ? .emailAddress : .URL)
                #endif
                .onSubmit(commit)
            Button("Add", action: commit).disabled(!canAdd)
        }
    }

    // MARK: Loading and saving

    private func edit(_ key: String, _ change: () -> Void) {
        change()
        edited.insert(key)
        saveError = nil
        // One save at a time, in order: a quick remove and its Undo can't land the wrong way round.
        saves.run { await saveEdited() }
    }

    private func apply(_ s: ServerSettings) {
        server = s
        lists.take(s, identityAddresses: identityAddresses)
    }

    private func load() async {
        do {
            let s = try await model.context.serverSettings()
            var seen = Set<String>()
            identityAddresses = ((try? model.context.mail.read { try $0.identities() }) ?? [])
                .map { $0.email.lowercased() }.filter { seen.insert($0).inserted }
            apply(s)
            loadError = nil
        } catch let e as ServerSettingsError {
            loadError = e.message
        } catch {
            loadError = "Couldn’t read the server’s settings. \(AccountModel.describe(error))"
        }
    }

    /// Writes each key in `changes`, a nil value going back to the server's default, showing what the server has
    /// after each: an edit not in `changes`, or one not saved yet when a key fails, stays on screen.
    private func save(_ changes: [String: [String]?]) async {
        saving = true
        defer { saving = false }
        do {
            for key in ServerSettings.keys {
                guard let value = changes[key] else { continue }
                let latest = try await model.context.saveServerSetting(key, value)
                server = latest
                lists.take(latest, keys: [key], identityAddresses: identityAddresses)
                // This app may register now, or may no longer.
                if key == ServerSettings.bundleIdsKey { Task { await AlertCenter.shared.register(model) } }
            }
            saveError = nil
        } catch let e as ServerSettingsError {
            saveError = e.message
        } catch {
            saveError = "Couldn’t save. \(AccountModel.describe(error))"
        }
    }
}

/// The lists the server settings screen shows, and which of them have edits not saved yet.
struct ServerSettingsLists: Equatable {
    var sendAs: [String] = []
    var bundleIds: [String] = []
    var edited: Set<String> = []

    /// Shows the server's lists in `s` for `keys`, dropping their edits, and for each key without an edit.
    mutating func take(_ s: ServerSettings, keys: Set<String> = Set(ServerSettings.keys), identityAddresses: [String]) {
        for key in ServerSettings.keys where keys.contains(key) || !edited.contains(key) {
            if key == ServerSettings.sendAsKey { sendAs = s.sendAs ?? identityAddresses } else { bundleIds = s.bundleIds ?? [] }
            edited.remove(key)
        }
    }
}
