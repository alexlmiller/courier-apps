import MailCore
import SwiftUI

/// A split or roll-up rule: From, To, Subject and List fields, the rule's text behind Advanced, and a live line of
/// what it matches in the inbox (design.md "Splits").
public struct RuleEditor: View {
    let model: AccountModel
    @Binding var rule: String
    /// An empty rule matches everything: a roll-up refuses it, a split keeps the one it has.
    let required: Bool
    @State private var advanced: Bool
    @State private var texts: [RuleBuilder.Field: String]
    @State private var preview: RulePreview?

    public init(model: AccountModel, rule: Binding<String>, required: Bool) {
        self.model = model
        _rule = rule
        self.required = required
        let builder = RuleBuilder(rule: rule.wrappedValue)
        _advanced = State(initialValue: builder == nil)
        _texts = State(initialValue: Dictionary(uniqueKeysWithValues: RuleBuilder.Field.allCases.map { ($0, builder?.text($0) ?? "") }))
    }

    private var problem: String? {
        if required, rule.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        return Lane.ruleProblem(rule)
    }

    public var body: some View {
        Group {
            if advanced {
                SettingsTextField("Rule", example: "from:@example.com and subject:invoice", text: $rule, monospaced: true)
            } else {
                ForEach(RuleBuilder.Field.allCases, id: \.self) { f in
                    SettingsTextField(f.title, example: f.example, text: Binding(
                        get: { texts[f] ?? "" },
                        set: { texts[f] = $0; rebuild() }
                    ))
                }
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.danger)
                    .font(.callout)
            } else if let preview, !rule.trimmingCharacters(in: .whitespaces).isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(preview.matched == 0 ? "Matches nothing in the last \(preview.scanned) conversations"
                         : "Matches \(preview.matched) of the last \(preview.scanned) conversations")
                        .foregroundStyle(Theme.ink)
                    ForEach(preview.examples, id: \.self) { s in
                        Text(s).foregroundStyle(Theme.secondary).lineLimit(1)
                    }
                }
                .font(.callout)
            }
            Toggle("Advanced", isOn: Binding(get: { advanced }, set: { setAdvanced($0) }))
                .disabled(advanced && RuleBuilder(rule: rule) == nil)
        }
        .task(id: rule) {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let context = model.context, text = rule
            preview = await Task.detached { context.rulePreview(text) }.value
        }
    }

    private func rebuild() {
        var b = RuleBuilder()
        for (f, t) in texts { b.setText(t, for: f) }
        rule = b.rule
    }

    private func setAdvanced(_ on: Bool) {
        if !on, let b = RuleBuilder(rule: rule) {
            texts = Dictionary(uniqueKeysWithValues: RuleBuilder.Field.allCases.map { ($0, b.text($0)) })
        }
        advanced = on
    }
}

/// Keep the draft local until Add so typing a partial condition never starts sorting mail.
struct SplitRuleEditor: View {
    let title: String
    @Binding var rule: String
    @State private var field: RuleBuilder.Condition?
    @State private var value = ""

    var body: some View {
        let empty = rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let problem = Lane.ruleProblem(rule)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Menu {
                    ForEach(RuleBuilder.Condition.allCases, id: \.self) { condition in
                        Button(condition.title) { field = condition }
                    }
                } label: {
                    Label("Add condition", systemImage: "plus")
                }
                .fixedSize()
                .accessibilityLabel("Add condition to \(title)")
            }
            TextField(title, text: $rule, prompt: Text("No rule"), axis: .vertical)
                .labelsHidden()
                .font(.system(.callout, design: .monospaced))
                .lineLimit(1...6)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            if let problem { warning(problem) }
            if let field {
                let blank = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let issue = field.problem(value)
                SettingsTextField(field.title, example: field.example, text: $value)
                if let issue { warning(issue) }
                HStack {
                    Button("Cancel") { reset() }
                    Spacer()
                    Group {
                        if !empty {
                            Button("And") { add(field, using: .and) }
                                .accessibilityLabel("Require both conditions")
                        }
                        Button(empty ? "Add" : "Or") { add(field, using: .or) }
                            .accessibilityLabel(empty ? "Add condition" : "Match either condition")
                    }
                    .disabled(blank || issue != nil || problem != nil)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 4)
    }

    private func warning(_ problem: String) -> some View {
        Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger).font(.callout)
    }

    private func add(_ condition: RuleBuilder.Condition, using join: RuleBuilder.Condition.Join) {
        rule = condition.adding(value, to: rule, using: join)
        reset()
    }

    private func reset() {
        field = nil
        value = ""
    }
}
