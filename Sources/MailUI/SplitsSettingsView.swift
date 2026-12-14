import MailCore
import SwiftUI

/// What Settings › Splits edits: the account's splits as stored, and the edits not yet saved. A change saves half a
/// second after the last keystroke, as far as it is complete (`Lane.savable`): a split or roll-up with no name or a
/// rule that doesn't read waits, marked, while everything else is kept.
@MainActor @Observable final class SplitsEditor {
    let account: AccountModel
    var lanes: [Lane] = [] {
        didSet { if loaded, lanes != oldValue { scheduleSave() } }
    }
    private(set) var saved: [Lane] = []
    private(set) var loaded = false
    private(set) var starterVersion: Int?
    private(set) var presets: [Lane] = []
    var supportsPresets: Bool { (starterVersion ?? 0) >= 1 }
    var hostedSorting: Bool?
    var ruleHint: String? {
        guard supportsPresets, hostedSorting != true else { return nil }
        return hostedSorting == false ? "AI sorting is off. Add a rule to match mail. Descriptions alone won’t match it."
                                      : "Descriptions need AI sorting. Add a rule to match mail without it."
    }
    var availablePresets: [Lane] {
        guard supportsPresets else { return [] }
        return presets.filter { preset in !lanes.contains { $0.id == preset.id } }
    }

    func addPreset(_ id: Lane.ID) {
        guard loaded, var preset = availablePresets.first(where: { $0.id == id }) else { return }
        preset.enabled = true
        lanes.append(preset)
    }

    var preview: SplitPreviewResult?
    var previewing = false
    var retriaging = false
    var statusMessage: String?
    var error: String?
    let undo = SettingsUndo()
    private var pending: Task<Void, Never>?

    init(account: AccountModel) { self.account = account }

    func runPreview(lanes draft: [Lane]? = nil) async {
        preview = nil
        previewing = true
        error = nil
        defer { previewing = false }
        let candidate = Lane.savable(draft ?? lanes, over: saved)
        do {
            preview = try await account.context.previewSplits(candidate, limit: 15)
        } catch {
            self.error = "Couldn’t preview splits. \(AccountModel.describe(error))"
        }
    }

    func retriageInbox() async {
        retriaging = true
        error = nil
        statusMessage = nil
        defer { retriaging = false }
        await save()
        guard loaded, error == nil else { return }
        guard lanes == saved else {
            error = "Finish editing your splits before re-sorting."
            return
        }
        do {
            let res = try await account.context.retriageInbox()
            statusMessage = res.queued ? "Re-sorting Inbox in the background." : "A re-sort is already running."
        } catch let issue as TriageLearningError {
            self.error = issue.message
        } catch {
            self.error = "Couldn’t re-sort Inbox. \(AccountModel.describe(error))"
        }
    }

    func resolveConflict(keepLocal: Bool) async {
        pending?.cancel()
        if keepLocal {
            await save()
            guard error == nil, lanes == saved else { return }
        }
        loaded = false
        defer { loaded = true }
        do {
            try await account.context.resolveSplitConflict(keepLocal: keepLocal)
            await load()
        } catch {
            self.error = "Couldn’t resolve the split conflict. \(AccountModel.describe(error))"
        }
    }

    func loadIfNeeded() async {
        guard !loaded else { return }
        await load()
    }

    func load(ifUnchanged: Bool = false) async {
        do {
            let stored = try await account.context.storedLanes()
            let templates = try await account.context.splitTemplates()
            if ifUnchanged, !loaded || lanes != saved { return }
            starterVersion = templates.version
            presets = templates.presets
            loaded = false
            lanes = stored
            saved = stored
            error = nil
            loaded = true
        } catch {
            self.error = "Couldn’t read the splits. \(AccountModel.describe(error))"
        }
    }

    private func scheduleSave() {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await self?.save()
        }
    }

    /// Saves now what can be saved: on leaving the pane, a pending save doesn't wait.
    func save() async {
        pending?.cancel()
        guard loaded else { return }
        let next = Lane.savable(lanes, over: saved)
        guard next != saved else { return }
        do {
            try await account.context.setLanes(next)
            saved = next
            error = nil
        } catch {
            self.error = "Couldn’t save the splits. \(AccountModel.describe(error))"
        }
    }

    /// Whether this split, or one of its roll-ups, has edits that can't be saved yet.
    func waiting(_ lane: Lane) -> Bool {
        let kept = Lane.savable([lane], over: saved).first
        return kept != lane
    }

    func binding(_ id: Lane.ID) -> Binding<Lane> {
        Binding(
            get: { self.lanes.first { $0.id == id } ?? Lane(id: id, name: "", rule: "") },
            set: { new in if let i = self.lanes.firstIndex(where: { $0.id == id }) { self.lanes[i] = new } }
        )
    }

    func canDelete(_ lane: Lane) -> Bool { lane.id != "important" && lane.id != Lane.other.id }

    func delete(_ id: Lane.ID) {
        guard let i = lanes.firstIndex(where: { $0.id == id }), canDelete(lanes[i]) else { return }
        let lane = lanes.remove(at: i)
        undo.offer("Deleted “\(lane.name.isEmpty ? "New Split" : lane.name)”") { [weak self] in
            guard let self, !self.lanes.contains(where: { $0.id == id }) else { return }
            self.lanes.insert(lane, at: min(i, self.lanes.count))
        }
    }

    func deleteRollup(_ id: RollupRule.ID, in laneId: Lane.ID) {
        guard let l = lanes.firstIndex(where: { $0.id == laneId }),
              let r = lanes[l].rollups.firstIndex(where: { $0.id == id }) else { return }
        let rollup = lanes[l].rollups.remove(at: r)
        undo.offer("Deleted “\(rollup.name.isEmpty ? "New Roll-up" : rollup.name)”") { [weak self] in
            guard let self, let l = self.lanes.firstIndex(where: { $0.id == laneId }) else { return }
            self.lanes[l].rollups.insert(rollup, at: min(r, self.lanes[l].rollups.count))
        }
    }

    func discardNewSplit(_ id: Lane.ID) {
        pending?.cancel()
        lanes.removeAll { $0.id == id }
        Task { await save() }
    }

    func discardNewRollup(_ id: RollupRule.ID, in laneId: Lane.ID) {
        guard let l = lanes.firstIndex(where: { $0.id == laneId }) else { return }
        pending?.cancel()
        lanes[l].rollups.removeAll { $0.id == id }
        Task { await save() }
    }

    func newSplit() -> Lane.ID {
        // A fresh id every time: a split deleted and replaced never hands its id to one with another rule.
        let id = "split-\(UUID().uuidString.prefix(8).lowercased())"
        let lane = Lane(
            id: id,
            name: "",
            rule: "category:\(id)",
            kind: .category,
            onlyHere: true,
            description: "",
            exclude: "",
            defaultImportance: "normal",
            allowActionRequired: true,
            protectFromRouting: true
        )
        lanes.append(lane)
        return lane.id
    }

    func newRollup(in laneId: Lane.ID) -> RollupRule.ID? {
        guard let l = lanes.firstIndex(where: { $0.id == laneId }) else { return nil }
        let rollup = RollupRule(id: "rollup-\(UUID().uuidString.prefix(8).lowercased())", name: "", rule: "", description: "")
        lanes[l].rollups.append(rollup)
        return rollup.id
    }
}

/// Settings › Splits, on both platforms: the splits, then a split's form and its roll-ups, then a roll-up's form.
/// Drag to reorder, Delete with Undo, and every change saved as it is made (design.md "Settings").
public struct SplitsSettingsView: View {
    private struct CreatingSplit: Identifiable { let id: Lane.ID }

    let model: AccountModel
    @State private var editor: SplitsEditor
    @State private var creatingSplit: CreatingSplit?
    @State private var showingPreview = false
    @State private var showingReview = false
    @State private var reviewAvailable = false

    public init(model: AccountModel) {
        self.model = model
        _editor = State(initialValue: SplitsEditor(account: model))
    }

    public var body: some View {
        List {
            if model.context.isShared {
                Text("Split settings for a shared mailbox stay on this device.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if model.splitConflict {
                Section("Splits changed on both devices") {
                    Button("Keep local splits") { Task { await editor.resolveConflict(keepLocal: true) } }
                    Button("Use server splits", role: .destructive) { Task { await editor.resolveConflict(keepLocal: false) } }
                }.disabled(!editor.loaded)
            }
            if let error = editor.error {
                SettingsProblem(error) { Task { editor.loaded ? await editor.save() : await editor.load() } }
            }
            if let status = editor.statusMessage {
                Text(status).font(.callout).foregroundStyle(Theme.secondary)
            }
            Section {
                ForEach(editor.lanes) { lane in
                    NavigationLink { SplitForm(editor: editor, id: lane.id) } label: { row(lane) }
                        .contextMenu {
                            if editor.supportsPresets {
                                Button(lane.enabled ? "Disable" : "Enable") { editor.binding(lane.id).wrappedValue.enabled.toggle() }
                            }
                            if editor.canDelete(lane) {
                                Button("Delete", role: .destructive) { editor.delete(lane.id) }
                            }
                        }
                        .deleteDisabled(!editor.canDelete(lane))
                }
                .onMove { editor.lanes.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { offsets in offsets.map { editor.lanes[$0].id }.forEach(editor.delete) }
                Button { creatingSplit = CreatingSplit(id: editor.newSplit()) } label: { Label("New Split", systemImage: "plus") }
                    .disabled(!editor.loaded)
            }
            if !model.record.isShared { SharedStackSettings(model: model) }
            if !editor.availablePresets.isEmpty {
                Section("Presets") {
                    ForEach(editor.availablePresets) { preset in
                        Button { editor.addPreset(preset.id) } label: {
                            Label("Add \(preset.name)", systemImage: "plus")
                        }
                    }
                }
            }
            if editor.supportsPresets, model.learnsTriage, !model.context.isShared {
                HostedProcessingSection(model: model, editor: editor)
            }
            Section("Inbox sorting") {
                if reviewAvailable {
                    Button { showingReview = true } label: {
                        Label("Daily review", systemImage: "checklist")
                    }
                }
                if model.learnsTriage {
                    Button {
                        showingPreview = true
                        Task { await editor.runPreview() }
                    } label: {
                        HStack {
                            Label("Test on recent mail", systemImage: "sparkles")
                            Spacer()
                            if editor.previewing { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(!editor.loaded || editor.previewing)
                    Button {
                        Task { await editor.retriageInbox() }
                    } label: {
                        HStack {
                            Label("Re-sort Inbox", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if editor.retriaging { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(!editor.loaded || editor.retriaging)
                    Text(editor.supportsPresets
                         ? "Re-sorting includes prior Inbox imports. It never forwards, moves or deletes messages."
                         : "Re-sorting can forward eligible newsletters and move them to Trash. Historical imports are sorted without forwarding.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Splits")
        #if os(iOS)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { EditButton() } }
        #else
        .formStyle(.grouped)
        #endif
        .sheet(item: $creatingSplit) { item in
            NavigationStack {
                SplitForm(editor: editor, id: item.id, isNewSheet: true)
            }
            #if os(macOS)
            .frame(minWidth: 480, idealWidth: 540, minHeight: 520, idealHeight: 620)
            #endif
        }
        .sheet(isPresented: $showingPreview) {
            NavigationStack {
                SplitPreviewSheet(editor: editor)
            }
            #if os(macOS)
            .frame(minWidth: 520, idealWidth: 600, minHeight: 440, idealHeight: 560)
            #endif
        }
        .safeAreaInset(edge: .bottom) { SettingsUndoBar(editor.undo) }
        .animation(.default, value: editor.undo.text)
        .sheet(isPresented: $showingReview) { SplitReviewSheet(context: model.context) }
        .task(id: model.id) {
            reviewAvailable = (try? await model.context.cachedReview()) != nil
            await editor.loadIfNeeded()
            if !reviewAvailable { reviewAvailable = await model.context.supportsSplitReview() }
        }
        .onChange(of: model.splitRevision) {
            Task { await editor.load(ifUnchanged: true) }
        }
        .onDisappear { Task { await editor.save() } }
    }

    private func row(_ lane: Lane) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(lane.name.isEmpty ? "New Split" : lane.name)
                    .foregroundStyle(lane.name.isEmpty ? Theme.secondary : Theme.ink)
                if let desc = lane.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                    Text(desc).font(.callout).foregroundStyle(Theme.secondary).lineLimit(1)
                }
            }
            Spacer()
            if editor.waiting(lane) {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(Theme.danger)
                    .accessibilityLabel("Not saved yet")
            }
            if !lane.enabled {
                Text("Disabled").foregroundStyle(Theme.secondary)
            } else if lane.presentationHere == .hidden {
                Text("Hidden").foregroundStyle(Theme.secondary)
            }
        }
    }
}

private struct HostedProcessingSection: View {
    let model: AccountModel
    let editor: SplitsEditor
    @State private var consent: HostedProcessingConsent?
    @State private var confirm = false
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        Section("Hosted processing") {
            if let problem {
                SettingsProblem(problem) { Task { await reload() } }
            } else if let consent {
                if consent.available || consent.allowed {
                    Toggle("Allow Workers AI", isOn: Binding(
                        get: { consent.allowed },
                        set: { enabled in
                            if enabled { confirm = true }
                            else { Task { await reload(changing: consent) } }
                        }
                    )).disabled(busy)
                }
                if !consent.available {
                    Text("Hosted processing is unavailable on this server.").foregroundStyle(.secondary)
                }
                if consent.available || consent.allowed {
                    Text("When allowed, the server can send eligible addresses, subjects, message excerpts and past corrections to Cloudflare Workers AI for sorting, previews, embeddings and digests. Review excluded domains before enabling it.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let url = URL(string: "/admin/#mail/sorting", relativeTo: model.record.sessionURL)?.absoluteURL {
                        Link("Review excluded domains on the server", destination: url)
                    }
                }
            } else {
                ProgressView()
            }
        }
        .task { await reload() }
        .confirmationDialog("Allow hosted processing for this mailbox?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Allow Workers AI") {
                guard let consent, !consent.allowed else { return }
                Task { await reload(changing: consent) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This applies across devices. Sorting and previews can include up to 1,500 characters of message text. Domain exclusions check participants only.")
        }
    }

    private func reload(changing previous: HostedProcessingConsent? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if let previous { try await model.context.setHostedProcessing(!previous.allowed, replacing: previous) }
            consent = try await model.context.hostedProcessingConsent()
            editor.hostedSorting = consent?.allowed == true && consent?.available == true
            problem = nil
        } catch {
            editor.hostedSorting = nil
            consent = nil
            problem = "Couldn’t confirm hosted processing. Reload to see the current permission."
        }
    }
}

private struct SplitForm: View {
    let editor: SplitsEditor
    let id: Lane.ID
    var isNewSheet = false
    @Environment(\.dismiss) private var dismiss
    @State private var creatingRollup: RollupKey?
    @State private var cancelled = false
    @State private var showOverrides = false
    @State private var showingPreview = false

    var body: some View {
        let lane = editor.binding(id)
        let isCategory = lane.wrappedValue.kind == .category && id != Lane.other.id
        Form {
            Section {
                SettingsTextField("Name", example: "Admin", text: lane.name)
                if editor.supportsPresets {
                    Toggle("Enabled", isOn: lane.enabled)
                }
            }
            if isCategory {
                Section("What belongs here") {
                    if let hint = editor.ruleHint { Text(hint).font(.callout).foregroundStyle(Theme.secondary) }
                    SettingsField("What goes here") {
                        TextField(
                            "What goes here",
                            text: Binding(
                                get: { lane.wrappedValue.description ?? "" },
                                set: { lane.wrappedValue.description = $0 }
                            ),
                            prompt: Text("Describe in plain English what emails belong in this split"),
                            axis: .vertical
                        )
                        .lineLimit(3...8)
                    }
                    SettingsField("Keep out") {
                        TextField(
                            "Keep out",
                            text: Binding(
                                get: { lane.wrappedValue.exclude ?? "" },
                                set: { lane.wrappedValue.exclude = $0 }
                            ),
                            prompt: Text("Optional: what should stay out of this split"),
                            axis: .vertical
                        )
                        .lineLimit(2...5)
                    }
                }
                Section("Behavior") {
                    Picker("Default importance", selection: Binding(
                        get: { lane.wrappedValue.defaultImportance ?? "normal" },
                        set: { lane.wrappedValue.defaultImportance = $0 }
                    )) {
                        Text("Normal").tag("normal")
                        Text("Low").tag("low")
                    }
                    Toggle("Promote urgent mail to Important", isOn: Binding(
                        get: { lane.wrappedValue.allowActionRequired ?? true },
                        set: { lane.wrappedValue.allowActionRequired = $0 }
                    ))
                    Toggle("Protect from auto-routing", isOn: Binding(
                        get: { lane.wrappedValue.protectFromRouting ?? true },
                        set: { lane.wrappedValue.protectFromRouting = $0 }
                    ))
                }
            }
            Section("Show") {
                Toggle("On Mac", isOn: Binding(get: { lane.wrappedValue.mac == .tab },
                                               set: { lane.wrappedValue.mac = $0 ? .tab : .hidden }))
                Toggle("On iPhone", isOn: Binding(get: { lane.wrappedValue.iPhone != .hidden },
                                                  set: { lane.wrappedValue.iPhone = $0 ? (id == "important" ? .list : .stack) : .hidden }))
                if lane.wrappedValue.kind != .attention {
                    Toggle("Keep its mail out of other splits", isOn: lane.onlyHere)
                }
            }
            if isCategory {
                Section("Roll-ups") {
                    ForEach(lane.wrappedValue.rollups) { r in
                        NavigationLink { RollupForm(editor: editor, key: RollupKey(lane: id, rollup: r.id)) } label: { rollupRow(r) }
                            .contextMenu { Button("Delete", role: .destructive) { editor.deleteRollup(r.id, in: id) } }
                    }
                    .onMove { lane.wrappedValue.rollups.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { offsets in offsets.map { lane.wrappedValue.rollups[$0].id }.forEach { editor.deleteRollup($0, in: id) } }
                    Button {
                        if let rid = editor.newRollup(in: id) {
                            creatingRollup = RollupKey(lane: id, rollup: rid)
                        }
                    } label: { Label("New Roll-up", systemImage: "plus") }
                }
            }
            Section {
                DisclosureGroup(editor.ruleHint == nil ? "Rule overrides" : "Match rules", isExpanded: $showOverrides) {
                    if isCategory {
                        let alwaysBinding = Binding(
                            get: { lane.wrappedValue.overrides?.always ?? "" },
                            set: { val in
                                var ov = lane.wrappedValue.overrides ?? SplitOverrides()
                                ov.always = val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : val
                                lane.wrappedValue.overrides = ov.isEmpty ? nil : ov
                            }
                        )
                        let neverBinding = Binding(
                            get: { lane.wrappedValue.overrides?.never ?? "" },
                            set: { val in
                                var ov = lane.wrappedValue.overrides ?? SplitOverrides()
                                ov.never = val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : val
                                lane.wrappedValue.overrides = ov.isEmpty ? nil : ov
                            }
                        )
                        SettingsTextField("Always include", example: "list:updates.example.test", text: alwaysBinding, monospaced: true)
                        if let p = alwaysBinding.wrappedValue.isEmpty ? nil : Lane.ruleProblem(alwaysBinding.wrappedValue) {
                            Label(p, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger).font(.callout)
                        }
                        SettingsTextField("Never include", example: "from:@promo.example", text: neverBinding, monospaced: true)
                        if let p = neverBinding.wrappedValue.isEmpty ? nil : Lane.ruleProblem(neverBinding.wrappedValue) {
                            Label(p, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger).font(.callout)
                        }
                    }
                    if id == Lane.other.id {
                        Text("Mail no other split takes").foregroundStyle(Theme.secondary)
                    } else {
                        RuleEditor(model: editor.account, rule: lane.rule, required: false)
                    }
                }
            }
            if isCategory, editor.account.learnsTriage {
                Section {
                    Button {
                        showingPreview = true
                        Task { await editor.runPreview(lanes: editor.lanes) }
                    } label: {
                        Label("Test on recent mail", systemImage: "sparkles")
                    }
                    .disabled(editor.previewing)
                    if editor.supportsPresets {
                        Text("If hosted processing is allowed, previews can send eligible mail excerpts to Workers AI.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            if !isNewSheet, editor.canDelete(lane.wrappedValue) {
                Section {
                    Button("Delete Split", role: .destructive) {
                        dismiss()
                        editor.delete(id)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(lane.wrappedValue.name.isEmpty ? "New Split" : lane.wrappedValue.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if isNewSheet {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        cancelled = true
                        editor.discardNewSplit(id)
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        // Settings can close from here: the last edit is saved without waiting for the root pane.
        .onDisappear {
            guard !cancelled else { return }
            if isNewSheet,
               lane.wrappedValue.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               (lane.wrappedValue.description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
               lane.wrappedValue.rollups.isEmpty {
                editor.discardNewSplit(id)
                return
            }
            Task { await editor.save() }
        }
        .sheet(item: $creatingRollup) { key in
            NavigationStack {
                RollupForm(editor: editor, key: key, isNewSheet: true)
            }
            #if os(macOS)
            .frame(minWidth: 460, idealWidth: 500, minHeight: 440, idealHeight: 540)
            #endif
        }
        .sheet(isPresented: $showingPreview) {
            NavigationStack {
                SplitPreviewSheet(editor: editor)
            }
            #if os(macOS)
            .frame(minWidth: 520, idealWidth: 600, minHeight: 440, idealHeight: 560)
            #endif
        }
        .safeAreaInset(edge: .bottom) { SettingsUndoBar(editor.undo) }
        .animation(.default, value: editor.undo.text)
    }

    private func rollupRow(_ r: RollupRule) -> some View {
        let group = r.groupLabel?.trimmingCharacters(in: .whitespaces) ?? ""
        let name = r.name.isEmpty ? "New Roll-up" : r.name
        let desc = r.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(group.isEmpty ? name : "\(group) · \(name)")
                    .foregroundStyle(r.enabled && !r.name.isEmpty ? Theme.ink : Theme.secondary)
                if !desc.isEmpty {
                    Text(desc).font(.callout).foregroundStyle(Theme.secondary).lineLimit(1)
                } else if !r.rule.isEmpty {
                    Text(r.rule).font(.callout.monospaced()).foregroundStyle(Theme.secondary).lineLimit(1)
                }
            }
            Spacer()
            if r.name.isEmpty || RollupRule.definitionProblem(rule: r.rule, description: r.description) != nil {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(Theme.danger)
                    .accessibilityLabel("Not saved yet")
            } else if !r.enabled {
                Text("Off").foregroundStyle(Theme.secondary)
            }
        }
    }
}

struct RollupKey: Hashable, Identifiable {
    let lane: Lane.ID
    let rollup: RollupRule.ID
    var id: String { "\(lane):\(rollup)" }
}

private struct RollupForm: View {
    let editor: SplitsEditor
    let key: RollupKey
    var isNewSheet = false
    @Environment(\.dismiss) private var dismiss
    @State private var cancelled = false
    @State private var showRuleOverride = false

    private var rollup: Binding<RollupRule> {
        let lane = editor.binding(key.lane)
        return Binding(
            get: { lane.wrappedValue.rollups.first { $0.id == key.rollup } ?? RollupRule(id: key.rollup, name: "", rule: "") },
            set: { new in
                if let i = lane.wrappedValue.rollups.firstIndex(where: { $0.id == key.rollup }) { lane.wrappedValue.rollups[i] = new }
            }
        )
    }

    var body: some View {
        let r = rollup
        Form {
            Section {
                Toggle("On", isOn: r.enabled)
                SettingsTextField("Name", example: "Shipping updates", text: r.name)
                SettingsTextField("Group", example: "Store", text: Binding(
                    get: { r.wrappedValue.groupLabel ?? "" },
                    set: { r.wrappedValue.groupLabel = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
                ))
            }
            Section("What belongs in this roll-up") {
                if let hint = editor.ruleHint { Text(hint).font(.callout).foregroundStyle(Theme.secondary) }
                SettingsField("What goes here") {
                    TextField(
                        "What goes here",
                        text: Binding(
                            get: { r.wrappedValue.description ?? "" },
                            set: { r.wrappedValue.description = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                        ),
                        prompt: Text("Plain-English description for contextual grouping (e.g. Shipping, tracking, and delivery notices)"),
                        axis: .vertical
                    )
                    .lineLimit(2...6)
                }
            }
            Section {
                DisclosureGroup(editor.ruleHint == nil ? "Rule override (optional)" : "Match rule", isExpanded: $showRuleOverride) {
                    RuleEditor(model: editor.account, rule: r.rule, required: false)
                }
            }
            if !isNewSheet {
                Section {
                    Button("Delete Roll-up", role: .destructive) {
                        dismiss()
                        editor.deleteRollup(key.rollup, in: key.lane)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(r.wrappedValue.name.isEmpty ? "New Roll-up" : r.wrappedValue.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if isNewSheet {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        cancelled = true
                        editor.discardNewRollup(key.rollup, in: key.lane)
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            if !r.wrappedValue.rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               (r.wrappedValue.description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                showRuleOverride = true
            }
        }
        // Settings can close from here: the last edit is saved without waiting for the root pane.
        .onDisappear {
            guard !cancelled else { return }
            if isNewSheet,
               r.wrappedValue.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               r.wrappedValue.rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               (r.wrappedValue.description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                editor.discardNewRollup(key.rollup, in: key.lane)
                return
            }
            Task { await editor.save() }
        }
        .safeAreaInset(edge: .bottom) { SettingsUndoBar(editor.undo) }
        .animation(.default, value: editor.undo.text)
    }
}

private struct SplitPreviewSheet: View {
    let editor: SplitsEditor
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if editor.previewing {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Testing splits on recent Inbox mail…").foregroundStyle(Theme.secondary)
                }
            } else if let preview = editor.preview {
                if !preview.counts.isEmpty {
                    Section("Sample placements on \(SplitPreviewResult.device)") {
                        ForEach(editor.lanes + [Lane.other]) { lane in
                            if let count = preview.counts[lane.id] {
                                LabeledContent(lane.name, value: String(count))
                            }
                        }
                        if let overlap = preview.overlap {
                            LabeledContent("Matched multiple splits", value: String(overlap))
                        }
                    }
                }
                let changed = preview.items.count(where: \.changed)
                Section("\(changed) of \(preview.items.count) classifications would change") {
                    if preview.items.isEmpty {
                        Text("No recent Inbox mail to preview.").foregroundStyle(Theme.secondary)
                    } else {
                        ForEach(preview.items) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(item.subject).font(.body.weight(.medium)).lineLimit(1)
                                    Spacer()
                                    Text(item.changed ? "\(item.currentCategory) → \(item.proposedCategory)" : item.proposedCategory)
                                        .font(.caption.weight(item.changed ? .semibold : .regular))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(item.changed ? Theme.warning.opacity(0.16) : Theme.fill, in: Capsule())
                                }
                                HStack(spacing: 6) {
                                    Text(item.from).font(.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                                    if item.placements.isEmpty, let rollup = item.proposedRollupId {
                                        Text("· \(rollup)").font(.caption).foregroundStyle(Theme.secondary)
                                    }
                                    if item.actionRequired {
                                        Text("· Important").font(.caption.weight(.semibold)).foregroundStyle(Theme.ink)
                                    }
                                    if let conf = item.confidence {
                                        Spacer()
                                        Text("\(Int((conf * 100).rounded()))%").font(.caption).foregroundStyle(Theme.secondary)
                                    }
                                }
                                if !item.placements.isEmpty {
                                    Text(item.placements.joined(separator: ", ")).font(.callout)
                                }
                                if !item.reason.isEmpty {
                                    Text(item.reason).font(.caption).foregroundStyle(Theme.secondary).lineLimit(2)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            } else if let error = editor.error {
                Text(error).foregroundStyle(Theme.danger)
            }
        }
        .navigationTitle("Split Preview")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }
}
