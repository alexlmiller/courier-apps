import MailUI
import SwiftUI

/// Find in conversation (`⌘F` in a thread): Return and `⌘G` go to the next matching message and select the text in
/// it, `⇧Return` and `⇧⌘G` the previous; Esc closes.
struct FindBar: View {
    let window: MacWindow
    let model: AccountModel
    @FocusState private var focused: Bool

    var body: some View {
        let cursor = window.cursor
        let hits = ThreadDetailView.findMatches(model, cursor.find)
        let total = cursor.totalFindMatches(in: hits)
        let ordinal = cursor.currentFindOrdinal(in: hits)
        let text = Binding(get: { cursor.find ?? "" }, set: {
            cursor.find = $0
            cursor.found = nil
            cursor.findOccurrence = 0
            cursor.findCounts = [:]
            cursor.send(.find(0))
        })
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(Theme.secondary)
            TextField("Find in Conversation", text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($focused)
                .onSubmit { cursor.send(.find(NSEvent.modifierFlags.contains(.shift) ? -1 : 1)) }
                .onKeyPress(.escape) { window.closeFind(); return .handled }
            if !(cursor.find ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
                Text(hits.isEmpty ? "Not found" : "\(ordinal ?? 1) of \(max(total, hits.count))")
                    .font(.system(size: 12)).foregroundStyle(Theme.secondary).monospacedDigit()
            }
            RowIcon("chevron.up", "Previous  ⇧⌘G") { cursor.send(.find(-1)) }.disabled(hits.isEmpty)
            RowIcon("chevron.down", "Next  ⌘G") { cursor.send(.find(1)) }.disabled(hits.isEmpty)
            Button("Done") { window.closeFind() }.buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(Theme.accent)
        }
        .padding(.leading, 12).padding(.trailing, 8).frame(height: 34)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 8))
        .frame(maxWidth: Metrics.reading)
        .padding(.horizontal, 24).padding(.top, 8)
        .onAppear { focused = true }
        .onChange(of: window.findFocus) { focused = true }
    }
}
