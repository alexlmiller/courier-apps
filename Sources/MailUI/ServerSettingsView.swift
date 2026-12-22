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
                VacationSettingsSection(model: model)
                SpamSettingsSection(model: model)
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

// MARK: - Compose & Signatures

/// Standalone Settings screen for Undo Send delay and per-identity signatures (usable on Mac & iOS).
public struct ComposeSettingsView: View {
    let model: AccountModel

    public init(model: AccountModel) { self.model = model }

    public var body: some View {
        Form {
            ComposeSettingsSection(model: model)
        }
        .formStyle(.grouped)
    }
}

/// Cross-platform Form sections for Undo Send delay and per-identity email signatures.
public struct ComposeSettingsSection: View {
    @Environment(AppState.self) private var app
    let model: AccountModel
    @State private var selectedIdentityId: String = ""
    @State private var signatureText: String = ""
    @State private var savingSignature = false
    @State private var signatureSaved = false
    @State private var signatureError: String?

    public init(model: AccountModel) { self.model = model }

    private var activeIdentity: IdentityDTO? {
        model.identities.first(where: { $0.id == selectedIdentityId }) ?? model.identities.first
    }

    private static func identityLabel(_ id: IdentityDTO) -> String {
        if let name = id.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return "\(name) <\(id.email)>"
        }
        return id.email
    }

    public var body: some View {
        Section("Sending") {
            Picker("Undo Send Delay", selection: Binding(
                get: { model.undoSendSeconds },
                set: { app.setUndoSendSeconds($0) }
            )) {
                ForEach(SendDelaySettings.choices, id: \.self) { seconds in
                    Text(SendDelaySettings.label(seconds)).tag(seconds)
                }
            }
        }
        if !model.identities.isEmpty {
            Section("Signature") {
                if model.identities.count > 1 {
                    Picker("Address", selection: $selectedIdentityId) {
                        ForEach(model.identities, id: \.id) { id in
                            Text(Self.identityLabel(id)).tag(id.id)
                        }
                    }
                } else if let first = model.identities.first {
                    LabeledContent("Address", value: Self.identityLabel(first))
                }
                TextEditor(text: $signatureText)
                    .font(.body)
                    .frame(minHeight: 88)
                    .onChange(of: signatureText) { _, _ in
                        signatureSaved = false
                        signatureError = nil
                    }
                HStack {
                    Button(savingSignature ? "Saving…" : "Save Signature") {
                        Task { await saveSignature() }
                    }
                    .disabled(savingSignature || activeIdentity == nil)
                    if signatureSaved {
                        Text("Saved").font(.caption).foregroundStyle(Theme.secondary)
                    }
                    if let signatureError {
                        Text(signatureError).font(.caption).foregroundStyle(Theme.danger)
                    }
                    Spacer()
                }
            }
            .onAppear { loadSignature() }
            .onChange(of: selectedIdentityId) { _, _ in loadSignature() }
        }
    }

    private func loadSignature() {
        if selectedIdentityId.isEmpty, let first = model.identities.first {
            selectedIdentityId = first.id
        }
        guard let identity = activeIdentity else { return }
        signatureText = model.signature(for: identity.id).text
        signatureSaved = false
        signatureError = nil
    }

    private func saveSignature() async {
        guard let identity = activeIdentity else { return }
        savingSignature = true
        defer { savingSignature = false }
        let trimmed = signatureText.trimmingCharacters(in: .newlines)
        let html = trimmed.isEmpty
            ? ""
            : trimmed
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\n", with: "<br>")
        do {
            try await model.updateSignature(identityId: identity.id, text: trimmed, html: html)
            signatureText = trimmed
            signatureSaved = true
            signatureError = nil
        } catch {
            signatureError = AccountModel.describe(error)
        }
    }
}

// MARK: - Vacation / Out of Office

/// Cross-platform Form section for RFC 8621 Vacation Response (Out of Office).
public struct VacationSettingsSection: View {
    let model: AccountModel
    @State private var supported = false
    @State private var isEnabled = false
    @State private var useDates = false
    @State private var fromDate = Date()
    @State private var toDate = Date().addingTimeInterval(7 * 86_400)
    @State private var subject = ""
    @State private var textBody = ""
    @State private var saving = false
    @State private var saved = false
    @State private var errorMessage: String?

    public init(model: AccountModel) { self.model = model }

    public var body: some View {
        Group {
            if supported {
                Section("Out of Office") {
                    Toggle("Auto-Reply", isOn: $isEnabled)
                    if isEnabled {
                        Toggle("Limit to date range", isOn: $useDates)
                        if useDates {
                            DatePicker("Starts", selection: $fromDate, displayedComponents: [.date])
                            DatePicker("Ends", selection: $toDate, in: fromDate..., displayedComponents: [.date])
                        }
                        TextField("Subject", text: $subject, prompt: Text("Out of office"))
                        TextEditor(text: $textBody)
                            .font(.body)
                            .frame(minHeight: 88)
                    }
                    HStack {
                        Button(saving ? "Saving…" : "Save Auto-Reply") {
                            Task { await save() }
                        }
                        .disabled(saving)
                        if saved {
                            Text("Saved").font(.caption).foregroundStyle(Theme.secondary)
                        }
                        if let errorMessage {
                            Text(errorMessage).font(.caption).foregroundStyle(Theme.danger)
                        }
                        Spacer()
                    }
                }
            }
        }
        .task(id: model.id) { await load() }
    }

    private func load() async {
        guard await model.context.supportsVacationResponse() else { supported = false; return }
        supported = true
        if let v = try? await model.context.vacationResponse() {
            isEnabled = v.isEnabled
            if let f = v.fromDate, let t = v.toDate {
                useDates = true
                fromDate = f
                toDate = max(f, t)
            } else {
                useDates = false
            }
            subject = v.subject ?? ""
            textBody = v.textBody ?? ""
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        let cleanSubject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = textBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let dto = VacationResponseDTO(
            isEnabled: isEnabled,
            fromDate: isEnabled && useDates ? fromDate : nil,
            toDate: isEnabled && useDates ? toDate : nil,
            subject: cleanSubject.isEmpty ? nil : cleanSubject,
            textBody: cleanBody.isEmpty ? nil : cleanBody
        )
        do {
            _ = try await model.context.setVacationResponse(dto)
            saved = true
            errorMessage = nil
        } catch {
            saved = false
            errorMessage = AccountModel.describe(error)
        }
    }
}

// MARK: - Spam Protection & Rules

/// Cross-platform Form section for server-side hybrid spam and sender allow/block rules.
public struct SpamSettingsSection: View {
    let model: AccountModel
    @State private var supported = false
    @State private var hybridEnabled = true
    @State private var rules: [SpamRuleDTO] = []
    @State private var newSender = ""
    @State private var newVerdict: SpamVerdict = .junk
    @State private var errorMessage: String?

    public init(model: AccountModel) { self.model = model }

    public var body: some View {
        Group {
            if supported {
                Section("Spam Protection") {
                    Toggle("Hybrid Spam Filter", isOn: Binding(
                        get: { hybridEnabled },
                        set: { next in
                            hybridEnabled = next
                            Task {
                                do {
                                    _ = try await model.context.setHybridSpamEnabled(next)
                                    errorMessage = nil
                                } catch {
                                    errorMessage = AccountModel.describe(error)
                                }
                            }
                        }
                    ))
                    ForEach(rules) { rule in
                        HStack(spacing: 8) {
                            Text(rule.sender).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(rule.verdict == .notjunk ? "Allow" : "Block")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(rule.verdict == .notjunk ? Theme.free : Theme.danger)
                            Button(role: .destructive) {
                                Task { await deleteRule(rule) }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Theme.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Delete rule for \(rule.sender)")
                        }
                    }
                    HStack(spacing: 8) {
                        TextField("Email or @domain", text: $newSender, prompt: Text("sender@example.com or @domain.com"))
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.emailAddress)
                            #endif
                        Picker("Action", selection: $newVerdict) {
                            Text("Block").tag(SpamVerdict.junk)
                            Text("Allow").tag(SpamVerdict.notjunk)
                        }
                        .labelsHidden()
                        .fixedSize()
                        Button("Add") { Task { await addRule() } }
                            .disabled(!newSender.trimmingCharacters(in: .whitespacesAndNewlines).contains("@"))
                    }
                    if let errorMessage {
                        Text(errorMessage).font(.caption).foregroundStyle(Theme.danger)
                    }
                }
            }
        }
        .task(id: model.id) { await load() }
    }

    private func load() async {
        guard await model.context.supportsSpamRules() else { supported = false; return }
        supported = true
        if let h = try? await model.context.hybridSpamEnabled() { hybridEnabled = h }
        if let list = try? await model.context.spamRules() {
            rules = list.sorted { $0.sender < $1.sender }
        }
    }

    private func addRule() async {
        let sender = newSender.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard sender.contains("@") else { return }
        do {
            let created = try await model.context.setSpamRule(sender: sender, verdict: newVerdict, source: .manual)
            rules.removeAll { $0.id == created.id || $0.sender == created.sender }
            rules.append(created)
            rules.sort { $0.sender < $1.sender }
            newSender = ""
            errorMessage = nil
        } catch {
            errorMessage = AccountModel.describe(error)
        }
    }

    private func deleteRule(_ rule: SpamRuleDTO) async {
        do {
            try await model.context.deleteSpamRule(id: rule.id)
            rules.removeAll { $0.id == rule.id }
            errorMessage = nil
        } catch {
            errorMessage = AccountModel.describe(error)
        }
    }
}
