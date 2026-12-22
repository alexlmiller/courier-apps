import MailCore
import SwiftUI

/// The line over a search's results: how many this device found, and what the server added or why it could not
/// (design.md "Search"). Offline it says how much was not searched.
public struct SearchStatusLine: View {
    let model: AccountModel
    /// The Mac shows how long the local search took.
    var showsTime: Bool

    public init(model: AccountModel, showsTime: Bool = false) {
        self.model = model
        self.showsTime = showsTime
    }

    private var s: SearchStatus { model.searchStatus }

    private var found: Text {
        let n = s.capped ? "\(s.local.formatted())+" : s.local.formatted()
        return Text("\(Text(n).fontWeight(.semibold).foregroundStyle(Theme.ink)) on this \(Device.name)")
    }

    public var body: some View {
        HStack(spacing: 6) {
            if !s.asked {
                Text(" ")
            } else if s.searching && s.local == 0 {
                Text("Searching…")
            } else {
                found
                if showsTime { Text("in \(max(s.millis, 1)) ms") }
                Text("·")
                server
            }
            if s.coverage?.indexing == true { Text("· still indexing older mail") }
        }
        .lineLimit(1)
        .foregroundStyle(Theme.secondary)
    }

    @ViewBuilder private var server: some View {
        switch s.server {
        case .waiting, .checking:
            Text("checking the server")
        case .checked:
            if s.fromServer > 0 {
                Text("\(s.fromServer) more from the server")
            } else {
                Text("Server checked, nothing more").foregroundStyle(Theme.good)
            }
        case .offline:
            Text(s.unindexedBodies > 0 ? "Offline: the text of \(s.unindexedBodies.formatted()) messages was not searched" : "Offline")
        case .unreachable:
            Text("The server didn't answer")
            Button("Retry") { model.retrySearch() }.buttonStyle(.plain).foregroundStyle(Theme.accent)
        case .notAsked:
            Text("searched this \(Device.name) only")
        }
    }
}

/// The filter chips under the search field, and the suggested sender first when there is one.
public struct SearchChipRow: View {
    @Binding var text: String
    let suggestion: EmailAddress?
    var height: CGFloat

    public init(text: Binding<String>, suggestion: EmailAddress?, height: CGFloat = 32) {
        _text = text
        self.suggestion = suggestion
        self.height = height
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if let suggestion, SearchChips.lastWord(text) != nil {
                    chip(SearchChips.title(suggestion), style: .offer, icon: "person") { text = SearchChips.accept(suggestion, in: text) }
                }
                ForEach(SearchChips.senders(in: text), id: \.self) { term in
                    chip("From \(term.dropFirst(5))", style: .on, icon: "person") { text = SearchChips.remove(term, from: text) }
                }
                ForEach(SearchChips.all) { c in
                    chip(c.title, style: SearchChips.isOn(c, in: text) ? .on : .off, icon: nil) { text = SearchChips.toggle(c, in: text) }
                }
            }
        }
    }

    private enum Style { case off, on, offer }

    private func chip(_ title: String, style: Style, icon: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).imageScale(.small) }
                Text(title).lineLimit(1)
                if style == .on { Image(systemName: "xmark").imageScale(.small).opacity(0.7) }
            }
            .padding(.horizontal, 12).frame(height: height)
            .foregroundStyle(style == .on ? Theme.ground : style == .offer ? Theme.accent : Theme.ink)
            .background(style == .on ? Theme.ink : style == .offer ? Theme.accent.opacity(0.12) : Theme.fill, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(style == .on ? .isSelected : [])
    }
}

/// Cross-platform recent searches strip shown when the search field is empty.
public struct RecentSearchesRow: View {
    let queries: [String]
    let onSelect: (String) -> Void
    let onRemove: ((String) -> Void)?
    let onClear: () -> Void
    var height: CGFloat

    public init(queries: [String], height: CGFloat = 28,
                onSelect: @escaping (String) -> Void,
                onRemove: ((String) -> Void)? = nil,
                onClear: @escaping () -> Void) {
        self.queries = queries
        self.height = height
        self.onSelect = onSelect
        self.onRemove = onRemove
        self.onClear = onClear
    }

    public var body: some View {
        if !queries.isEmpty {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(queries, id: \.self) { q in
                            HStack(spacing: 4) {
                                Button { onSelect(q) } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "clock.arrow.circlepath")
                                            .imageScale(.small)
                                            .foregroundStyle(Theme.secondary)
                                        Text(q).lineLimit(1)
                                    }
                                    .foregroundStyle(Theme.ink)
                                }
                                .buttonStyle(.plain)
                                if let onRemove {
                                    Button { onRemove(q) } label: {
                                        Image(systemName: "xmark")
                                            .font(.caption2)
                                            .foregroundStyle(Theme.tertiary)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Remove \(q)")
                                }
                            }
                            .padding(.horizontal, 10)
                            .frame(height: height)
                            .background(Theme.fill, in: Capsule())
                        }
                    }
                }
                Button("Clear", action: onClear)
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(Theme.secondary)
            }
        }
    }
}
