import MailCore
import MailUI
import SwiftUI

/// The picker behind `H`: the presets, numbered 1 to 4, or a typed time such as `fri 9` (`TimeText.reminder`).
struct SnoozePicker: View {
    let pick: (Date) -> Void
    let close: () -> Void
    @State private var query = ""
    @State private var chosen = 0
    @FocusState private var focused: Bool

    private struct Choice: Identifiable {
        let id: String
        let title: String
        let date: Date
    }

    private var choices: [Choice] {
        let now = Date()
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            return TimeText.reminder(q, now: now).map { [Choice(id: "typed", title: q, date: $0)] } ?? []
        }
        return SnoozeTime.shown(now: now).compactMap { t in t.date(after: now).map { Choice(id: t.rawValue, title: t.title, date: $0) } }
    }

    var body: some View {
        let choices = choices
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Snooze").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.secondary)
                TextField("Until", text: $query)
                    .textFieldStyle(.plain).font(.system(size: 16))
                    .focused($focused)
                    .onSubmit { choose(chosen, choices) }
                    .onChange(of: query) { chosen = 0 }
                    .onKeyPress(.downArrow) { chosen = min(chosen + 1, max(choices.count - 1, 0)); return .handled }
                    .onKeyPress(.upArrow) { chosen = max(chosen - 1, 0); return .handled }
                    .onKeyPress(characters: CharacterSet(charactersIn: "nNpP")) { press in
                        guard press.modifiers.contains(.control) else { return .ignored }
                        if press.characters.lowercased() == "n" {
                            chosen = min(chosen + 1, max(choices.count - 1, 0))
                        } else {
                            chosen = max(chosen - 1, 0)
                        }
                        return .handled
                    }
                    .onKeyPress(characters: CharacterSet(charactersIn: "1234")) { press in
                        guard query.isEmpty, press.modifiers.isEmpty,
                              let digit = Int(press.characters),
                              choices.indices.contains(digit - 1) else { return .ignored }
                        choose(digit - 1, choices)
                        return .handled
                    }
                    .onKeyPress(.escape) { close(); return .handled }
            }
            .padding(14)
            Divider()
            VStack(spacing: 0) {
                ForEach(Array(choices.enumerated()), id: \.element.id) { i, c in
                    HStack(spacing: 10) {
                        if query.isEmpty && i < 4 {
                            ButtonKey("\(i + 1)")
                        }
                        Text(c.title)
                        Spacer()
                        Text(c.date.formatted(Self.when(c.date))).foregroundStyle(Theme.secondary)
                    }
                    .font(.system(size: 13.5))
                    .padding(.horizontal, 14).frame(height: 30)
                    .background(i == chosen ? Theme.tabOn : .clear)
                    .contentShape(Rectangle())
                    .onTapGesture { choose(i, choices) }
                }
                if choices.isEmpty {
                    Text("Can’t read “\(query)” as a time").foregroundStyle(Theme.secondary).frame(height: 30)
                }
            }
            .padding(.vertical, 6)
        }
        .frame(width: 400)
        .onAppear { focused = true }
    }

    /// The weekday and time, with the date when it is more than a week out.
    private static func when(_ date: Date) -> Date.FormatStyle {
        date.timeIntervalSinceNow > 6 * 86_400
            ? .dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()
            : .dateTime.weekday(.abbreviated).hour().minute()
    }

    private func choose(_ i: Int, _ choices: [Choice]) {
        guard choices.indices.contains(i) else { return }
        pick(choices[i].date)
    }
}
