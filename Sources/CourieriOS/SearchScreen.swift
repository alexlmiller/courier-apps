#if os(iOS)
import MailCore
import MailUI
import SwiftUI

/// Search and commands, from the floating pill (the PhoneSearch artboard, design.md "Search"): the field with
/// Cancel, filter chips, then the commands until something is typed. Typing searches per keystroke; the commands
/// that match stay on top, then how much was found and where, then the results. A result opens like any row.
struct SearchScreen: View {
    @Environment(AppState.self) private var app
    @Bindable var model: AccountModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @AppStorage(SwipeSettings.leadingKey) private var leading = SwipeSettings.defaultLeading
    @AppStorage(SwipeSettings.trailingKey) private var trailing = SwipeSettings.defaultTrailing
    @AppStorage(SwipeSettings.leading2Key) private var leading2 = SwipeSettings.defaultLeading2
    @AppStorage(SwipeSettings.trailing2Key) private var trailing2 = SwipeSettings.defaultTrailing2
    let open: (String) -> Void
    /// Leaves search, then runs what was picked there, if anything.
    let close: (Command?) -> Void
    var reveal: String? = nil
    var revealToken = 0
    @State private var text = ""
    @State private var picked: Set<String> = []
    @FocusState private var focused: Bool

    private var typed: Bool { !text.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").scaledFont(17).foregroundStyle(Theme.secondary)
                    TextField("Search mail or type a command", text: $text)
                        .scaledFont(17)
                        .focused($focused)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit { runTopHit() }
                    if !text.isEmpty {
                        Button { text = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear")
                    }
                }
                .padding(.horizontal, 12).frame(minHeight: 44)
                .background(Theme.fill, in: RoundedRectangle(cornerRadius: 14))
                Button("Cancel") { close(nil) }.scaledFont(17).foregroundStyle(Theme.ink)
            }
            .padding(.horizontal, 16).padding(.top, 8)
            SearchChipRow(text: $text, suggestion: model.searchStatus.suggestion, height: 34)
                .scaledFont(14)
                .contentMargins(.horizontal, 16, for: .scrollContent)
                .padding(.top, 10).padding(.bottom, 6)
            if typed {
                ThreadCollection(model: model, app: app, theme: Theme.current, picked: $picked,
                                 leading: SwipeSettings.actions(leading, leading2), trailing: SwipeSettings.actions(trailing, trailing2),
                                 header: AnyView(resultsHeader), headerKey: headerKey, open: open,
                                 showsSelection: sizeClass == .regular, list: .search(text),
                                 reveal: reveal, revealToken: revealToken,
                                 terms: model.searchTerms, serverStart: serverStart)
                    .ignoresSafeArea(.container, edges: .bottom)
                    .overlay {
                        if model.searchStatus.asked, !model.searchStatus.searching, model.rows.isEmpty,
                           ![.waiting, .checking].contains(model.searchStatus.server) {
                            Text("No mail matches").scaledFont(15).foregroundStyle(Theme.secondary).padding(.top, 140 + commandsHeight)
                                .frame(maxHeight: .infinity, alignment: .top)
                        }
                    }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Commands").scaledFont(13, weight: .semibold).foregroundStyle(Theme.secondary)
                            .padding(.leading, 24).padding(.top, 8).padding(.bottom, 4)
                        commandRows(Commands.filter(commands, ""))
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .background(Theme.ground)
        .overlay(alignment: .bottom) {
            // With a thread open beside the list, the toast shows there only.
            if !(sizeClass == .regular && model.selection != nil) {
                UndoToast(model: model)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            if case .search(let t) = model.selectedMailbox, t != text { text = t }
            if model.selection == nil { focused = true }
        }
        .onChange(of: text) { _, t in
            if model.selectedMailbox != .search(t) { model.selectedMailbox = .search(t) }
        }
        // A result opened beside the list (wide) is read with the keyboard down, as one pushed over it is.
        .onChange(of: model.selection) { _, id in if id != nil { focused = false } }
    }

    /// Every command but Search Mail, which is this screen.
    private var commands: [Command] { Commands.all(app, model).filter { $0.id != "search" } }

    /// The first row only the server found, under its heading.
    private var serverStart: String? {
        model.searchStatus.serverStart.flatMap { model.rows.indices.contains($0) ? model.rows[$0].id : nil }
    }

    /// Changes with what the header lists rather than observes: the text and the commands it matches.
    /// How far the matching commands push the results down, so "No mail matches" sits below them.
    private var commandsHeight: CGFloat {
        let n = Commands.filter(commands, text).prefix(3).count
        return n == 0 ? 0 : CGFloat(n) * 44 + 13
    }

    private var headerKey: Int {
        var h = Hasher()
        h.combine(text)
        h.combine(topHit.map { "\($0)" })
        for c in Commands.filter(commands, text).prefix(3) { h.combine(c.id); h.combine(c.title); h.combine(c.enabled) }
        return h.finalize()
    }

    /// The one likely action for the text (ranked first rows, design.md "Layout"): Search on the keyboard runs it.
    private var topHit: MailUI.Commands.TopHit? {
        guard typed, !model.searchStatus.searching else { return nil }
        return Commands.topHit(commands: Commands.filter(commands, text), query: text, results: model.rows.map(\.id), account: model.id)
    }

    /// Search on the keyboard: the top hit when there is one, else the keyboard goes down to show the results.
    private func runTopHit() {
        switch topHit {
        case .command(let id):
            if let c = commands.first(where: { $0.id == id }) { run(c) } else { focused = false }
        case .thread(let id):
            focused = false
            open(id)
        case nil: focused = false
        }
    }

    private func run(_ c: Command) {
        Frecency.shared.record(Frecency.command(c.id))
        close(c)
    }

    /// Scrolls with the results: a conversation opened before that matches (the top hit), the commands the text
    /// matches, then what was searched.
    private var resultsHeader: some View {
        VStack(alignment: .leading, spacing: 0) {
            if case .thread(let id) = topHit, let row = model.rows.first(where: { $0.id == id }) {
                Text("Top Hit").scaledFont(13, weight: .semibold).foregroundStyle(Theme.secondary)
                    .padding(.leading, 24).padding(.top, 8).padding(.bottom, 2)
                Button { focused = false; open(id) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.participants).scaledFont(16, weight: .semibold).foregroundStyle(Theme.ink).lineLimit(1)
                        Text(row.subject).scaledFont(15).foregroundStyle(Theme.ink).lineLimit(1)
                    }
                    .padding(.leading, 24).padding(.trailing, 20).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 24).padding(.vertical, 6)
            }
            let matching = Array(Commands.filter(commands, text).prefix(3))
            if !matching.isEmpty {
                commandRows(matching)
                Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 24).padding(.vertical, 6)
            }
            SearchStatusLine(model: model).scaledFont(13).padding(.horizontal, 24).padding(.vertical, 6)
        }
    }

    private func commandRows(_ list: [Command]) -> some View {
        ForEach(list) { c in
            Button { run(c) } label: {
                HStack(spacing: 14) {
                    Image(systemName: c.icon).scaledFont(16).foregroundStyle(Theme.secondary).frame(width: 24)
                    Text(c.title).scaledFont(16).foregroundStyle(Theme.ink).lineLimit(2)
                    Spacer(minLength: 8)
                }
                .padding(.leading, 24).padding(.trailing, 20).frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}
#endif
