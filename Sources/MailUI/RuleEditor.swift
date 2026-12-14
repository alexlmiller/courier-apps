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
