#if os(iOS)
import GameController
#endif
import MailCore
import SwiftUI

/// One command: what ⌘K lists, what a key runs, and what `?` shows (design.md "Keyboard"). The table is
/// shared, so the iPhone palette and a hardware keyboard run the same commands as the Mac.
public struct Command: Identifiable {
    public let id: String
    public let title: String
    /// The keys as shown, such as `E`, `⇧E` or `G I`.
    public let keys: String
    public let icon: String
    public let enabled: Bool
    /// Other words ⌘K finds the command by, such as "archive" for Done.
    public let keywords: [String]
    /// A heading the palette shows above the first row of a run with it ("Go to", "Events").
    public var section: String?
    /// Quieter text after the title: "3 events · free 12 – 2".
    public var detail: String?
    /// What `Tab` does on the row: opens quick add filled in, say.
    public var tab: (@MainActor () -> Void)?
    public let run: @MainActor () -> Void

    public init(_ id: String, _ title: String, keys: String = "", icon: String = "command", enabled: Bool = true,
                keywords: [String] = [], section: String? = nil, detail: String? = nil, tab: (@MainActor () -> Void)? = nil,
                run: @escaping @MainActor () -> Void) {
        self.section = section
        self.detail = detail
        self.tab = tab
        self.id = id
        self.title = title
        self.keys = keys
        self.icon = icon
        self.enabled = enabled
        self.keywords = keywords
        self.run = run
    }
}

@MainActor
public enum Commands {
    /// Every command for the current account, in palette order.
    /// When `targets` is provided (e.g. Mac's picked conversations), Move to Split commands act on those targets
    /// (bulk moves for 2+, single move for 1, omitted for 0) rather than `model.selection`, preventing single-row
    /// `teach.one.*` commands from shadowing bulk moves in ⌘K. `beforeTeach`, when given, runs before the move and
    /// cancels it if it returns `false` (stale picks).
    public static func all(_ app: AppState, _ model: AccountModel, targets: [String]? = nil,
                           beforeTeach: (@MainActor () -> Bool)? = nil) -> [Command] {
        let login = app.inboxOwner(for: model)
        let selected = model.selection != nil
        let row = model.selectedRow
        var list: [Command] = [
            Command("done", model.doneLabel, keys: "E", icon: "checkmark", enabled: selected && model.offersOpen(.done), keywords: ["archive", "done"]) { model.archiveSelection() },
            Command("notdone", "Move to Inbox", keys: "⇧E", icon: "tray.and.arrow.down", enabled: selected && model.access.canDismiss && (model.offersOpen(.inbox)
                        || (!model.selectedMailbox.isLane && !["inbox", "trash", "junk", "drafts", "sent"].map { MailboxSelector.role($0) }.contains(model.selectedMailbox))),
                    keywords: ["unarchive", "not done"]) {
                model.notDoneSelection()
            },
            Command("clear", "Delete Single Emails in This Split", keys: "⇧E", icon: "trash", enabled: model.clears() && !model.rows.isEmpty,
                    keywords: ["delete all", "clear", "trash all"]) {
                model.clearList()
            },
            Command("star", row?.flagged == true ? "Unstar" : "Star", keys: "S", icon: "star", enabled: selected && model.offersOpen(.star), keywords: ["flag"]) { model.toggleStar() },
            Command("read", (row?.unreadCount ?? 0) > 0 ? "Mark Read" : "Mark Unread", keys: "U", icon: "envelope.open", enabled: selected && model.offersOpen(.read), keywords: ["seen", "unread"]) {
                model.toggleUnread()
            },
            Command("images", "Load Images", keys: "⇧L", icon: "photo", enabled: model.canLoadImages, keywords: ["remote content", "pictures"]) { [ids = model.imageBlockedIds] in model.loadImages(ids) },
            Command("trash", "Move to Trash", keys: "#", icon: "trash", enabled: selected && model.offersOpen(.trash), keywords: ["delete"]) { model.trashSelection() },
            Command("spam", "Mark as Spam", keys: "!", icon: "xmark.bin", enabled: selected && model.offersOpen(.spam), keywords: ["junk"]) { model.spamSelection() },
            Command("notspam", "Not Spam", icon: "checkmark.shield", enabled: selected && model.offersOpen(.notSpam), keywords: ["not junk"]) { model.notSpamSelection() },
            // The id names the record, so a toast replaced while Undo is highlighted needs choosing again.
            Command(model.toast.map { "undo.\($0.id)" } ?? "undo", model.toast.map { "Undo \($0.label)" } ?? "Undo", keys: "Z", icon: "arrow.uturn.backward") { [shown = model.toast] in model.undo(shown) },
            Command("reply", "Reply", keys: "R", icon: "arrowshape.turn.up.left", enabled: model.canReply, keywords: ["answer", "respond"]) { app.compose(reply: true) },
            Command("forward", "Forward", keys: "F", icon: "arrowshape.turn.up.right", enabled: model.canReply, keywords: ["send on"]) { app.forward() },
            Command("compose", "New Message", keys: "C", icon: "square.and.pencil", enabled: model.access.canDraft, keywords: ["write", "compose", "new email"]) { app.compose(reply: false) },
        ]
        let teachIds = targets ?? (model.selection.map { [$0] } ?? [])
        list += splitMoves(model, targets: teachIds, namesOnly: false, beforeTeach: beforeTeach)
        // Quick actions run on the open thread (design.md "Quick actions").
        // The thread and the message it shows as the palette opens, which the action is checked against when run.
        let shown = model.selection.map { ($0, model.shownSourceIds([$0], reading: true)) }
        for q in model.quickActions where q.isRunnable && model.access.canSend {
            list.append(Command("quick.\(q.id)", q.name, icon: q.icon, enabled: selected) {
                if let (id, expected) = shown, model.selection == id { app.run(q, on: [id], in: model, expected: expected) }
            })
        }
        list += [
            Command("next", "Next Conversation", keys: "J", icon: "chevron.down") { model.moveSelection(1) },
            Command("previous", "Previous Conversation", keys: "K", icon: "chevron.up") { model.moveSelection(-1) },
            Command("go.inbox", "Go to Inbox", keys: "G I", icon: "tray") { model.selectedMailbox = inbox(model) },
            Command("search", "Search Mail", keys: "/", icon: "magnifyingglass") {
                if !model.selectedMailbox.isSearch { model.selectedMailbox = .search("") }
            },
            Command("go.starred", "Go to Starred", keys: "G S", icon: "star") { model.selectedMailbox = .starred },
            Command("go.drafts", "Go to Drafts", keys: "G D", icon: "doc") { model.selectedMailbox = .role("drafts") },
            Command("calendar", Device.name == "iPhone" ? "Show Calendar" : (login.dayPanel ? "Hide Day Panel" : "Show Day Panel"), keys: "G B", icon: "calendar", enabled: login.hasCalendar) {
                guard app.current === model, app.inboxOwner(for: model) === login else { return }
                #if os(iOS)
                if model !== login, !app.switchAccount(to: login.id) { return }
                login.dayPanel = true
                #else
                login.dayPanel.toggle()
                #endif
            },
            Command("go.sent", "Go to Sent", keys: "G T", icon: "paperplane") { model.selectedMailbox = .role("sent") },
            Command("opens", model.sidePanel == .opens && Device.name != "iPhone" ? "Hide Recent Opens" : "Recent Opens",
                    icon: "eye", enabled: model.tracksOpens, keywords: ["tracking", "read status", "send tracking"]) {
                model.sidePanel = model.sidePanel == .opens && Device.name != "iPhone" ? nil : .opens
            },
            Command("untrack", "Stop Tracking Opens", icon: "eye.slash", enabled: model.newestTrackedSend != nil,
                    keywords: ["untrack", "read status"]) {
                if let id = model.newestTrackedSend { model.stopTracking(id) }
            },
            Command("go.done", "Go to Done", keys: "G E", icon: "archivebox") { model.selectedMailbox = .role("archive") },
            Command("go.snoozed", "Go to Snoozed", keys: "G H", icon: "clock", enabled: model.canSnooze,
                    keywords: ["snooze", "later", "reminders"]) { model.selectedMailbox = .role("snoozed") },
            Command("go.trash", "Go to Trash", icon: "trash") { model.selectedMailbox = .role("trash") },
            Command("go.spam", "Go to Spam", icon: "xmark.bin", enabled: model.hasJunk) { model.selectedMailbox = .role("junk") },
        ]
        if let id = model.selection, model.offers(.remind, for: id) {
            list.append(Command("remind", RowAction.remind.title(), keys: "H", icon: RowAction.remind.icon(),
                                keywords: ["snooze", "later", "defer"]) { model.run(.remind, on: [id]) })
        }
        for t in ReminderTime.allCases {
            list.append(Command("remind.\(t.rawValue)", "Remind Me \(t.title) If No Reply", icon: "bell", enabled: model.canRemindIfNoReply,
                                keywords: ["follow up", "nudge", "snooze", "no reply"]) { model.remindIfNoReply(t) })
        }
        for lane in login.lanes where lane.count > 0 || lane.lane.id != Lane.other.id {
            list.append(Command("lane.\(lane.id)", "Go to \(lane.lane.name)", icon: "rectangle.split.3x1") {
                if let box = app.routeInboxTab(.split(lane), from: model) { model.selectedMailbox = box }
            })
        }
        for m in model.mailboxes where m.role == nil {
            list.append(Command("mailbox.\(m.id)", "Go to \(m.name)", icon: "folder") { model.selectedMailbox = .id(m.id) })
        }
        for d in model.drafts {
            list.append(Command("draft.\(d.id)", "Continue Draft: \(d.subject.isEmpty ? "(no subject)" : d.subject)", icon: "doc.text") {
                app.edit(d, in: model)
            })
            list.append(Command("draft.delete.\(d.id)", "Delete Draft: \(d.subject.isEmpty ? "(no subject)" : d.subject)", icon: "trash") {
                model.deleteDraft(d)
            })
        }
        list.append(Command("sync", "Sync Now", keys: "⇧⌘R", icon: "arrow.clockwise",
                            keywords: ["refresh", "reload", "fetch"]) { app.refreshAll() })
        list.append(Command("theme", Theme.current == .vellum ? "Switch Theme to Clean" : "Switch Theme to Vellum",
                            icon: "paintpalette", keywords: ["theme", "appearance", "vellum", "clean"]) {
            Theme.toggle()
        })
        if Device.name != "iPhone" {
            let compact = app.density == .compact
            list.append(Command("density", compact ? "Comfortable Rows" : "Compact Rows", icon: "line.3.horizontal",
                                keywords: ["density", "row height", "compact", "comfortable"]) {
                app.density = compact ? .comfortable : .compact
            })
        }
        if model.offersMarketingRecap {
            list.append(Command("marketing.recap", "Generate Marketing Recap", icon: "sparkles",
                                keywords: ["digest", "summary", "promos", "marketing"]) {
                model.selectedMailbox = .lane("marketing")
                model.generateMarketingDigest()
            })
        }
        for pin in app.sharedStacks(for: model) {
            list.append(Command("stack.\(pin.id)", "Go to \(pin.name)", icon: "rectangle.split.3x1", enabled: app.composer == nil,
                                keywords: ["shared", "stack", pin.destination], detail: pin.destination) {
                app.openSharedStack(pin.id, from: model)
            })
        }
        for other in app.loginModels where other.id != login.id {
            list.append(Command("account.\(other.id)", "Switch to \(other.record.name)", icon: "person.crop.circle") {
                app.switchAccount(to: other.id)
            })
        }
        return list
    }

    /// The same destinations and corrections in ⌘K and the Mac's M picker. Capture the single message
    /// at opening time, so a new reply cannot become the target while the user is filtering.
    public static func splitMoves(_ model: AccountModel, targets: [String], namesOnly: Bool = true,
                                  beforeTeach: (@MainActor () -> Bool)? = nil) -> [Command] {
        guard model.learnsTriage, let first = targets.first else { return [] }
        let bulk = targets.count > 1
        let single = bulk ? nil : model.laneMoves(for: first)
        let moves = bulk ? model.bulkLaneMoves() : (single?.moves ?? [])
        let prefix = bulk ? "Move \(targets.count) Conversations to " : "Move to "
        return moves.map { m in
            let extra = m.id == Lane.newslettersTraining.id ? ["newsletter", "file"] : []
            return Command("teach.\(bulk ? "bulk" : "one").\(m.id)", namesOnly ? m.title : prefix + m.title,
                           icon: "tray.and.arrow.down", keywords: namesOnly ? [] : ["split", "lane", "triage", "sort"] + extra) {
                guard model.learnsTriage, beforeTeach?() ?? true else { return }
                if let single { model.teach(m, target: single.target, forSender: false) }
                else { model.teachBulk(m, threadIds: targets) }
            }
        }
    }

    /// A shared Inbox always includes every split, including mail outside Important.
    public static func inbox(_ model: AccountModel) -> MailboxSelector {
        if model.record.isShared { return .role("inbox") }
        #if os(iOS)
        return .lane(model.lanes.first { $0.lane.isVisible && $0.lane.iPhone == .list }?.id ?? (model.lanes.isEmpty ? "important" : Lane.other.id))
        #else
        return .lane(model.lanes.first { $0.lane.isVisible && $0.lane.mac == .tab }?.id ?? (model.lanes.isEmpty ? "important" : Lane.other.id))
        #endif
    }

    /// The key the Mac map sees for a press, or nil when it is not one of the map's keys. A letter's case comes
    /// from Shift alone, so Caps Lock never turns `e` (Done) into `⇧E` (Delete in a split), and a press with ⌘, ⌃ or ⌥ is
    /// left to the menus.
    public nonisolated static func mapKey(_ c: Character, modifiers: EventModifiers) -> Character? {
        guard modifiers.isDisjoint(with: [.command, .control, .option]) else { return nil }
        guard c.isLetter else { return c }
        return Character(modifiers.contains(.shift) ? c.uppercased() : c.lowercased())
    }

    #if os(macOS)
    /// `mapKey` for an AppKit key event, such as the thread table's.
    public nonisolated static func mapKey(_ event: NSEvent) -> Character? {
        guard let c = event.charactersIgnoringModifiers?.first else { return nil }
        let flags = event.modifierFlags
        var m: EventModifiers = []
        if flags.contains(.shift) { m.insert(.shift) }
        if flags.contains(.command) { m.insert(.command) }
        if flags.contains(.control) { m.insert(.control) }
        if flags.contains(.option) { m.insert(.option) }
        return mapKey(c, modifiers: m)
    }
    #endif

    /// The command a single key runs, or for `G` the second key of the pair.
    public static func key(_ c: Character, afterG: Bool, in list: [Command]) -> Command? {
        let shown: String
        switch c {
        case "E": shown = "⇧E"
        case "L": shown = "⇧L"
        default: shown = String(c).uppercased()
        }
        let keys = afterG ? "G \(shown)" : shown
        return list.first { $0.keys == keys && $0.enabled }
    }

    /// How well `query` matches a command:
    /// 0: title starts with the first word (and title holds every word)
    /// 1: a word in the title starts with the first word (and title holds every word)
    /// 2: title holds every word
    /// 3: title + keywords hold every word
    /// 4: fuzzy subsequence match on title (e.g. "gti" -> "Go to Inbox", "snz" -> "Snooze")
    /// nil for no match or a disabled command.
    public static func tier(_ c: Command, _ query: String) -> Int? {
        let words = query.lowercased().split(separator: " ").map(String.init)
        guard c.enabled, !words.isEmpty else { return nil }
        let t = c.title.lowercased()
        if words.allSatisfy(t.contains) {
            if t.hasPrefix(words[0]) { return 0 }
            if t.split(separator: " ").contains(where: { $0.hasPrefix(words[0]) }) { return 1 }
            return 2
        }
        let k = c.keywords.joined(separator: " ").lowercased()
        if words.allSatisfy({ t.contains($0) || k.contains($0) }) { return 3 }
        let collapsed = words.joined()
        if collapsed.count >= 2, Self.isSubsequence(collapsed, of: t) { return 4 }
        return nil
    }

    /// True when every character of `needle` appears in `haystack` in order (case-insensitive).
    public nonisolated static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        guard !needle.isEmpty else { return true }
        var nIdx = needle.startIndex
        for ch in haystack {
            if ch == needle[nIdx] {
                nIdx = needle.index(after: nIdx)
                if nIdx == needle.endIndex { return true }
            }
        }
        return false
    }

    /// The one likely action for what was typed in the iPhone's search and command field: a command whose title
    /// starts with the text, else a result opened recently and often here, else a command a title word starts with.
    /// `commands` are already ranked (`filter`); `results` are the search's thread ids in order.
    public enum TopHit: Equatable {
        case command(String)
        case thread(String)
    }

    public static func topHit(commands: [Command], query: String, results: [String], account: String,
                              frecency: Frecency = .shared, now: Date = Date()) -> TopHit? {
        let first = commands.first.flatMap { c in tier(c, query).map { (c.id, $0) } }
        if let first, first.1 == 0 { return .command(first.0) }
        if let i = frecency.best(results.map { Frecency.thread($0, account: account) }, at: now) { return .thread(results[i]) }
        if let first, first.1 == 1 { return .command(first.0) }
        return nil
    }

    /// Commands whose title contains every typed word, best first: title prefix, then word prefix, then a match
    /// in the title, then one found only by a keyword ("archive" finds Done). Within each of those, what was run
    /// recently and often on this device comes first (`Frecency`); with nothing typed the order is the palette's.
    public static func filter(_ list: [Command], _ query: String, frecency: Frecency = .shared, now: Date = Date()) -> [Command] {
        guard !query.lowercased().split(separator: " ").isEmpty else { return list.filter(\.enabled) }
        let found = list.enumerated().compactMap { i, c in tier(c, query).map { (c, $0, frecency.score(Frecency.command(c.id), at: now), i) } }
        return found.sorted { a, b in
            if a.1 != b.1 { return a.1 < b.1 }
            if a.2 != b.2 { return a.2 > b.2 }
            return a.3 < b.3
        }.map(\.0)
    }
}

/// ⌘K: type to filter, arrows to move, Return to run (design.md "Keyboard"). The iPhone opens it from the
/// floating pill.
public struct CommandPalette: View {
    let commands: [Command]
    let prompt: String
    let close: () -> Void
    /// Searches mail for the typed text: the last row whenever something is typed.
    var search: ((String) -> Void)?
    /// Rows the typed text makes: `top` before the matching commands (a date to go to, an event to create), `bottom`
    /// after them (events found).
    var lookup: ((String) -> (top: [Command], bottom: [Command]))?
    @State private var query = ""
    /// The highlighted command, by id: a list that changes under it (a sync, say) can't swap in another command.
    @State private var chosen: String?
    @FocusState private var focused: Bool

    public init(commands: [Command], prompt: String = "Type a command", search: ((String) -> Void)? = nil,
                lookup: ((String) -> (top: [Command], bottom: [Command]))? = nil, close: @escaping () -> Void) {
        self.commands = commands
        self.prompt = prompt
        self.search = search
        self.lookup = lookup
        self.close = close
    }

    private var shown: [Command] {
        let text = query.trimmingCharacters(in: .whitespaces)
        let found = text.isEmpty ? nil : lookup?(text)
        var list = (found?.top ?? []) + Commands.filter(commands, query) + (found?.bottom ?? [])
        if let search, !text.isEmpty {
            list.append(Command("search.text", "Search Mail for “\(text)”", keys: "/", icon: "magnifyingglass") { search(text) })
        }
        return list
    }

    public var body: some View {
        let shown = shown
        VStack(spacing: 0) {
            TextField(prompt, text: $query)
                .textFieldStyle(.plain)
                .font(.title3)
                .padding(14)
                .focused($focused)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .onSubmit { run(shown) }
                .onChange(of: query) { chosen = self.shown.first?.id }
                .onKeyPress(.downArrow) { step(1, shown); return .handled }
                .onKeyPress(.upArrow) { step(-1, shown); return .handled }
                .onKeyPress(characters: CharacterSet(charactersIn: "nNpP")) { press in
                    guard press.modifiers.contains(.control) else { return .ignored }
                    step(press.characters.lowercased() == "n" ? 1 : -1, shown)
                    return .handled
                }
                .onKeyPress(.escape) { close(); return .handled }
                .onKeyPress(.tab) {
                    guard let c = current(shown), let tab = c.tab else { return .ignored }
                    close()
                    tab()
                    return .handled
                }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { i, c in
                            if let s = c.section, i == 0 || shown[i - 1].section != s {
                                Text(s).scaledFont(11.5, weight: .semibold).foregroundStyle(Theme.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 16).padding(.top, i == 0 ? 8 : 10).padding(.bottom, 2)
                            }
                            HStack(spacing: 10) {
                                Image(systemName: c.icon).frame(width: 16).foregroundStyle(Theme.secondary)
                                Text("\(Text(c.title).foregroundStyle(Theme.ink))\(Text(c.detail.map { " · \($0)" } ?? "").foregroundStyle(Theme.secondary))")
                                    .lineLimit(Self.titleLines)
                                Spacer()
                                if showsKeys, c.tab != nil, c.id == current(shown)?.id {
                                    #if os(macOS)
                                    ButtonKey("Tab")
                                    #endif
                                }
                                if showsKeys, !c.keys.isEmpty {
                                    #if os(macOS)
                                    HStack(spacing: 3) { ForEach(c.keys.split(separator: " ").map(String.init), id: \.self) { ButtonKey($0) } }
                                    #else
                                    Text(c.keys).font(.caption.monospaced()).foregroundStyle(.secondary)
                                    #endif
                                }
                            }
                            #if os(macOS)
                            .scaledFont(13.5)
                            .padding(.horizontal, 10)
                            .frame(height: Self.rowHeight)
                            .background(c.id == current(shown)?.id ? Theme.selection : .clear, in: RoundedRectangle(cornerRadius: Metrics.chipRadius))
                            .padding(.horizontal, 6)
                            #else
                            .padding(.horizontal, 14).padding(.vertical, 6)
                            .frame(minHeight: Self.rowHeight)
                            .background(c.id == current(shown)?.id ? Color.accentColor.opacity(0.18) : .clear)
                            #endif
                            .contentShape(Rectangle())
                            .onTapGesture { chosen = c.id; run(shown) }
                        }
                    }
                }
                // Rows keep the command's id: an id by position would keep a row's old title when the filter changes.
                .onChange(of: chosen) { _, id in if let id { proxy.scrollTo(id) } }
                .overlay(alignment: .top) {
                    if shown.isEmpty {
                        Text("No matches for “\(query)”").foregroundStyle(.secondary).padding(.top, 20)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(width: 560, height: 380)
        #endif
        // The first row is chosen as the palette opens, so a list that changes under it doesn't change what runs.
        .onAppear { focused = true; chosen = shown.first?.id }
    }

    #if os(iOS)
    /// Rows sized for a finger, and key hints only while a hardware keyboard is attached.
    private static let rowHeight: CGFloat = 44
    private static let titleLines = 2
    private var showsKeys: Bool { GCKeyboard.coalesced != nil }
    #else
    private static let rowHeight: CGFloat = 32
    private static let titleLines = 1
    private var showsKeys: Bool { true }
    #endif

    /// The chosen command while it is still listed, else the first when nothing was chosen.
    private func current(_ shown: [Command]) -> Command? {
        guard let chosen else { return shown.first }
        return shown.first { $0.id == chosen }
    }

    private func step(_ delta: Int, _ shown: [Command]) {
        guard !shown.isEmpty else { return }
        let i = current(shown).flatMap { c in shown.firstIndex { $0.id == c.id } } ?? 0
        chosen = shown[max(0, min(shown.count - 1, i + delta))].id
    }

    private func run(_ shown: [Command]) {
        // A chosen command that has left the list is not swapped for whatever took its place.
        guard let c = current(shown), c.enabled else { return }
        Frecency.shared.record(Frecency.command(c.id))
        close()
        c.run()
    }
}
