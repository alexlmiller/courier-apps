import MailCore
import SwiftUI

/// Server-side inbound routing rules (`server.routingRules`): forward matching mail and then archive, trash or keep it.
/// Login links, sign-in codes, receipts and Important mail are skipped unless a rule says otherwise.
public struct RoutingRulesView: View {
    let model: AccountModel
    @State private var rules: [RoutingRule] = []
    @State private var categories: [String: String] = [:]
    @State private var loading = true
    @State private var saving = false
    @State private var error: String?
    @State private var loadFailed = false
    @State private var unsupported = false
    @State private var editing: RoutingRule?
    @State private var isNew = false
    @State private var undo = SettingsUndo()
    @State private var attempt = RetryableSave<[RoutingRule]>()
    @State private var saves = SerialSaves()

    public init(model: AccountModel) { self.model = model }

    public var body: some View {
        Form {
            if let error {
                Section { SettingsProblem(error) { if loadFailed { Task { await load() } } else { persist(attempt.retry(shown: rules)) } } }
            }
            Section {
                if loading {
                    ProgressView().frame(maxWidth: .infinity)
                } else if unsupported {
                    Text("This server doesn’t keep routing rules.").foregroundStyle(Theme.secondary)
                } else if !loadFailed {
                    if rules.isEmpty {
                        Text("No routing rules").foregroundStyle(Theme.secondary)
                    }
                    ForEach(rules) { rule in
                        ruleRow(rule)
                            .contextMenu { Button("Delete", role: .destructive) { delete(rule) } }
                    }
                    .onDelete { offsets in offsets.map { rules[$0] }.forEach(delete) }
                }
            }

            if !unsupported && !loading && !loadFailed {
                Section {
                    Button {
                        isNew = true
                        editing = RoutingRule(name: "", onlyNewsletters: true, forwardTo: "")
                    } label: {
                        Label("New Routing Rule", systemImage: "plus")
                    }
                    .disabled(saving)
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) { SettingsUndoBar(undo) }
        .animation(.default, value: undo.text)
        .task(id: model.id) { await load() }
        .task(id: model.splitRevision) {
            let splits = (try? await model.context.storedLanes()) ?? []
            categories = Dictionary(splits.filter { $0.enabled && $0.kind == .category }
                .map { ($0.canonicalCategory, $0.name) }, uniquingKeysWith: { first, _ in first })
        }
        .sheet(item: $editing) { rule in
            RoutingRuleEditorSheet(rule: rule, isNew: isNew, categories: categories) { updated in
                var next = rules
                if let idx = next.firstIndex(where: { $0.id == updated.id }) {
                    next[idx] = updated
                } else {
                    next.append(updated)
                }
                persist(next)
            } onDelete: { id in
                if let rule = rules.first(where: { $0.id == id }) { delete(rule) }
            }
        }
    }

    private func delete(_ rule: RoutingRule) {
        guard !saving, let i = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        persist(rules.filter { $0.id != rule.id })
        undo.offer("Deleted “\(rule.name)”") {
            guard !loadFailed, !rules.contains(where: { $0.id == rule.id }) else { return }
            var next = rules
            next.insert(rule, at: min(i, next.count))
            persist(next)
        }
    }

    private func ruleRow(_ rule: RoutingRule) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Toggle(rule.name, isOn: Binding(
                get: { rule.enabled },
                set: { on in
                    var next = rules
                    if let i = next.firstIndex(where: { $0.id == rule.id }) {
                        next[i].enabled = on
                        persist(next)
                    }
                }
            ))
            .labelsHidden()
            .disabled(saving)

            VStack(alignment: .leading, spacing: 3) {
                Text(rule.name).fontWeight(.medium)
                Text(matchSummary(rule))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(2)
                Text(actionSummary(rule))
                    .foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 8)
            Button("Edit") {
                isNew = false
                editing = rule
            }
            .disabled(saving)
        }
        .padding(.vertical, 2)
    }

    private func matchSummary(_ r: RoutingRule) -> String {
        var parts: [String] = []
        if let f = r.from, !f.isEmpty { parts.append("From \(f.joined(separator: ", "))") }
        if let t = r.to, !t.isEmpty { parts.append("To \(t.joined(separator: ", "))") }
        if let c = r.categories, !c.isEmpty {
            parts.append(c.map { categories[$0] ?? $0 }.joined(separator: ", "))
        }
        if let ex = r.excludeFrom, !ex.isEmpty { parts.append("except \(ex.joined(separator: ", "))") }
        return parts.joined(separator: " · ")
    }

    private func actionSummary(_ r: RoutingRule) -> String {
        if let fwd = r.forwardTo, !fwd.isEmpty {
            return "Forward to \(fwd), then \(r.dispose.title.lowercased())"
        }
        return r.dispose.title
    }

    private func load() async {
        loading = true
        error = nil
        unsupported = false
        loadFailed = false
        do {
            rules = try await model.context.routingRules()
        } catch ServerSettingsError.unsupported {
            unsupported = true
        } catch {
            loadFailed = true
            self.error = "Couldn’t read the routing rules. \(Self.describe(error))"
        }
        loading = false
    }

    static func describe(_ error: Error) -> String {
        (error as? ServerSettingsError)?.message ?? AccountModel.describe(error)
    }

    /// Shows `next` at once and saves it after any save still going. A failure puts back what was shown before and
    /// keeps `next` for Retry.
    private func persist(_ next: [RoutingRule]) {
        let previous = rules
        rules = next
        saving = true
        error = nil
        attempt.begin(next)
        saves.run {
            do {
                rules = try await model.context.saveRoutingRules(next, replacing: previous)
                attempt.succeeded()
            } catch ServerSettingsError.refused("conflict", _) {
                loadFailed = true
                error = "Routing rules changed on another device. Reload them before editing."
                rules = previous
            } catch {
                rules = previous
                attempt.failed()
                self.error = "Couldn’t save the routing rules. \(Self.describe(error))"
            }
            saving = false
        }
    }
}

private struct RoutingRuleEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let ruleId: String
    let isNew: Bool
    let original: RoutingRule
    let onSave: (RoutingRule) -> Void
    let onDelete: (String) -> Void

    @State private var name: String
    @State private var enabled: Bool
    @State private var fromText: String
    @State private var toText: String
    @State private var excludeText: String
    let categories: [String: String]
    @State private var selected: [String]
    @State private var onlyNewsletters: Bool
    @State private var forwardTo: String
    @State private var dispose: RoutingDispose?

    init(rule: RoutingRule, isNew: Bool, categories: [String: String], onSave: @escaping (RoutingRule) -> Void, onDelete: @escaping (String) -> Void) {
        self.ruleId = rule.id
        self.isNew = isNew
        self.original = rule
        self.onSave = onSave
        self.onDelete = onDelete
        _name = State(initialValue: rule.name)
        _enabled = State(initialValue: rule.enabled)
        _fromText = State(initialValue: (rule.from ?? []).joined(separator: ", "))
        _toText = State(initialValue: (rule.to ?? []).joined(separator: ", "))
        _excludeText = State(initialValue: (rule.excludeFrom ?? []).joined(separator: ", "))
        self.categories = categories
        _selected = State(initialValue: rule.categories ?? [])
        _onlyNewsletters = State(initialValue: rule.onlyNewsletters ?? true)
        _forwardTo = State(initialValue: rule.forwardTo ?? "")
        // A new rule has no action until one is picked.
        _dispose = State(initialValue: isNew ? nil : rule.dispose)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SettingsTextField("Name", example: "Newsletters to reader", text: $name)
                    if !isNew { Toggle("On", isOn: $enabled) }
                }
                Section("Match") {
                    SettingsTextField("From", example: "name@example.com, @example.com", text: $fromText)
                    SettingsTextField("To", example: "news@example.com", text: $toText)
                    ForEach(Set(categories.keys).union(original.categories ?? []).sorted(), id: \.self) { slug in
                        Toggle(categories[slug] ?? "\(slug) (inactive)", isOn: Binding(
                            get: { selected.contains(slug) },
                            set: { on in
                                if on, !selected.contains(slug) { selected.append(slug) }
                                if !on { selected.removeAll { $0 == slug } }
                            }
                        ))
                        .disabled(categories[slug] == nil && !selected.contains(slug))
                    }
                    if !selected.isEmpty {
                        Text("Match any selected category and all other conditions. Inactive categories won’t route mail.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    SettingsTextField("Except from", example: "no-reply@example.com", text: $excludeText)
                }
                Section("Then") {
                    SettingsTextField("Forward to", example: "reader@example.com", text: $forwardTo)
                    Picker("Afterwards", selection: $dispose) {
                        if dispose == nil { Text("Choose").tag(RoutingDispose?.none) }
                        ForEach(RoutingDispose.allCases) { d in Text(d.title).tag(RoutingDispose?.some(d)) }
                    }
                    Toggle("Skip sign-in links, codes, receipts and Important mail", isOn: $onlyNewsletters)
                }
                if let problem {
                    Section {
                        Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
                    }
                }
                if !isNew {
                    Section {
                        Button("Delete Rule", role: .destructive) {
                            onDelete(ruleId)
                            dismiss()
                        }
                    }
                }
            }
            .formStyle(.grouped)
            #if os(macOS)
            .frame(minWidth: 460, idealWidth: 520, minHeight: 520, idealHeight: 640)
            #endif
            .navigationTitle(isNew ? "New Routing Rule" : "Routing Rule")
            // An edit that doesn't make a rule yet can't be closed by a swipe: Done says what is missing.
            .interactiveDismissDisabled(!isNew && built == nil)
            .toolbar {
                if isNew {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add") { finish() }.disabled(built == nil)
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { finish() }.disabled(built == nil)
                    }
                }
            }
        }
    }

    /// The rule as typed, or nil while it isn't one yet.
    private var built: RoutingRule? { validated.rule }
    private var problem: String? {
        // Nothing to say about a new rule before anything is typed.
        if isNew, name.isEmpty, fromText.isEmpty, toText.isEmpty, selected.isEmpty { return nil }
        return validated.problem
    }

    private var validated: (rule: RoutingRule?, problem: String?) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return (nil, "Give the rule a name") }
        let fromList = RoutingRule.parsePatterns(fromText)
        let toList = RoutingRule.parsePatterns(toText)
        let excludeList = RoutingRule.parsePatterns(excludeText)
        if let bad = (fromList + toList + excludeList).first(where: { !RoutingRule.isValidPattern($0) }) {
            return (nil, "“\(bad)” isn’t an address or @domain")
        }
        guard !fromList.isEmpty || !toList.isEmpty || !selected.isEmpty else { return (nil, "Add a sender, a recipient or a category") }
        guard selected.count <= 10 else { return (nil, "Choose up to 10 categories") }
        let trimmedForward = forwardTo.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !trimmedForward.isEmpty, ServerSettings.address(trimmedForward) == nil {
            return (nil, "“\(trimmedForward)” isn’t an address")
        }
        guard let dispose else { return (nil, "Choose what happens afterwards") }
        return (RoutingRule(
            id: ruleId, name: trimmedName, enabled: enabled, from: fromList, to: toList, categories: selected,
            excludeFrom: excludeList, onlyNewsletters: onlyNewsletters,
            forwardTo: trimmedForward.isEmpty ? nil : trimmedForward, dispose: dispose
        ), nil)
    }

    private func finish() {
        guard let rule = built else { return }
        if isNew || rule != original { onSave(rule) }
        dismiss()
    }
}
