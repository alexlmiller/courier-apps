import MailCore
import SwiftUI

/// An account's quick actions, to add, edit, reorder and delete (design.md "Quick actions"). The iPhone shows it
/// from Settings, the Mac in its Settings window.
public struct QuickActionsList: View {
    let model: AccountModel
    @State private var editing: QuickAction?
    @State private var undo = SettingsUndo()

    public init(model: AccountModel) { self.model = model }

    public var body: some View {
        Form {
            Section {
                ForEach(model.quickActions) { q in
                    Button { editing = q } label: {
                        HStack(spacing: 12) {
                            Image(systemName: q.icon).frame(width: 22).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(q.name.isEmpty ? "Untitled" : q.name).foregroundStyle(.primary)
                                Text(q.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu { Button("Delete", role: .destructive) { delete(q) } }
                }
                .onDelete { offsets in offsets.map { model.quickActions[$0] }.forEach(delete) }
                .onMove { from, to in
                    var list = model.quickActions
                    list.move(fromOffsets: from, toOffset: to)
                    model.setQuickActions(list)
                }
                Button { editing = QuickAction() } label: { Label("New Quick Action", systemImage: "plus") }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Quick Actions")
        #if os(iOS)
        .toolbar { if !model.quickActions.isEmpty { EditButton() } }
        #endif
        .safeAreaInset(edge: .bottom) { SettingsUndoBar(undo) }
        .animation(.default, value: undo.text)
        .sheet(item: $editing) { q in QuickActionEditor(model: model, action: q) { delete($0) } }
    }

    private func delete(_ q: QuickAction) {
        guard let i = model.quickActions.firstIndex(where: { $0.id == q.id }) else { return }
        model.setQuickActions(model.quickActions.filter { $0.id != q.id })
        undo.offer("Deleted “\(q.name.isEmpty ? "Quick Action" : q.name)”") { [model] in
            var list = model.quickActions
            guard !list.contains(where: { $0.id == q.id }) else { return }
            list.insert(q, at: min(i, list.count))
            model.setQuickActions(list)
        }
    }
}

/// One quick action's settings: what it does, to whom, from which identity, with what text, and whether it sends on
/// its own.
public struct QuickActionEditor: View {
    let model: AccountModel
    @State private var action: QuickAction
    @State private var to: String
    @Environment(\.dismiss) private var dismiss
    let onDelete: (QuickAction) -> Void

    public init(model: AccountModel, action: QuickAction, onDelete: @escaping (QuickAction) -> Void = { _ in }) {
        self.model = model
        self.onDelete = onDelete
        _action = State(initialValue: action)
        _to = State(initialValue: AddressList.format(action.to))
    }

    private var isNew: Bool { !model.quickActions.contains { $0.id == action.id } }

    /// The action as it would be saved: a reply keeps no recipients.
    private var edited: QuickAction {
        var a = action
        a.name = a.name.trimmingCharacters(in: .whitespacesAndNewlines)
        a.to = a.kind == .forward ? AddressList.parse(to) : []
        return a
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Name") {
                        TextField("Name", text: $action.name, prompt: Text("Expenses")).multilineTextAlignment(.trailing).labelsHidden()
                    }
                    Picker("Action", selection: $action.kind) {
                        Text("Forward").tag(QuickAction.Kind.forward)
                        Text("Reply").tag(QuickAction.Kind.reply)
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    if action.kind == .forward {
                        LabeledContent("To") {
                            TextField("To", text: $to, prompt: Text("expenses@example.com"))
                                .multilineTextAlignment(.trailing)
                                .labelsHidden()
                                .textContentType(.emailAddress)
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never)
                                #endif
                        }
                    }
                    Picker("From", selection: $action.identityId) {
                        Text("The address it was sent to").tag(String?.none)
                        ForEach(model.identities, id: \.id) { i in Text(i.email).tag(String?.some(i.id)) }
                        if let id = action.identityId, !model.identities.contains(where: { $0.id == id }) {
                            Text("Removed address").tag(String?.some(id))
                        }
                    }
                }
                Section(action.kind == .forward ? "Note above the message" : "Reply") {
                    TextField(action.kind == .forward ? "Optional" : "Thanks, got it.", text: $action.text, axis: .vertical)
                        .lineLimit(3...8)
                        .labelsHidden()
                }
                Section {
                    Toggle("Review before sending", isOn: $action.review)
                    Toggle("Mark done after sending", isOn: $action.thenDone).disabled(action.review)
                }
                if action.kind == .forward && !AddressList.ambiguous(to).isEmpty {
                    Section {
                        Label("Separate the addresses in To with commas", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.danger)
                    }
                }
                if !isNew {
                    Section {
                        Button("Delete Quick Action", role: .destructive) {
                            dismiss()
                            onDelete(action)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isNew ? "New Quick Action" : "Quick Action")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            // An edit that isn't a working action yet can't be swiped away: Done waits for it.
            .interactiveDismissDisabled(!isNew && !canSave)
            .toolbar {
                if isNew {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Add") { save() }.disabled(!canSave) }
                } else {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { save() }.disabled(!canSave) }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 500, minHeight: 480, idealHeight: 560)
        #endif
    }

    /// Two addresses run together would save as only the last: they are separated first.
    private var canSave: Bool { edited.isRunnable && !(action.kind == .forward && !AddressList.ambiguous(to).isEmpty) }

    private func save() {
        var list = model.quickActions
        if let i = list.firstIndex(where: { $0.id == action.id }) { list[i] = edited } else { list.append(edited) }
        model.setQuickActions(list)
        dismiss()
    }
}
