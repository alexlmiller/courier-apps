import AppKit
import MailCore
import MailUI
import SwiftUI

/// Where a key works: in a list, in an open thread, or in the full calendar.
enum KeyPlace { case list, thread, calendar }

/// One key binding of the Mac key map (design.md "Client niceties"): what `?` lists, what a key runs, and, with
/// `palette`, what ⌘K offers that the shared command table doesn't. Keys are matched as `KeyMap.spec` writes them
/// ("j", "shift+j", "cmd+1", "ctrl+tab", "g i", "#").
struct KeyBinding {
    /// `any`: the mail, list or thread. `everywhere`: the mail and the calendar.
    enum Scope { case any, list, thread, calendar, everywhere }
    let section: String
    let title: String
    /// The keys as shown, such as `E`, `⇧J` or `G I`.
    let keys: String
    let match: [String]
    var scope: Scope = .any
    var keywords: [String] = []
    /// Held down, the key repeats: moving and scrolling only, never an action like Done.
    var repeats = false
    let run: @MainActor (MacWindow, String) -> Void

    func works(in place: KeyPlace) -> Bool {
        switch scope {
        case .any: place != .calendar
        case .list: place == .list
        case .thread: place == .thread
        case .calendar: place == .calendar
        case .everywhere: true
        }
    }
}

@MainActor
enum KeyMap {
    /// The `G B` row's title, which the Go menu hides without a calendar.
    static let todayTitle = "Today in the Side Panel"
    static let bindings: [KeyBinding] = [
        // Move
        .init(section: "Move", title: "Next Conversation", keys: "J / ↓", match: ["j", "down"], scope: .list, repeats: true) { w, _ in w.move(1) },
        .init(section: "Move", title: "Previous Conversation", keys: "K / ↑", match: ["k", "up"], scope: .list, repeats: true) { w, _ in w.move(-1) },
        .init(section: "Move", title: "Next Conversation", keys: "J", match: ["j"], scope: .thread, repeats: true) { w, _ in w.move(1) },
        .init(section: "Move", title: "Previous Conversation", keys: "K", match: ["k"], scope: .thread, repeats: true) { w, _ in w.move(-1) },
        .init(section: "Move", title: "Open Conversation", keys: "↩", match: ["return"], scope: .list) { w, _ in w.openFocused() },
        .init(section: "Move", title: "Back", keys: "Esc", match: ["escape"], keywords: ["close", "list"]) { w, _ in w.back() },
        .init(section: "Move", title: "Next Split", keys: "Tab", match: ["tab"], scope: .list, keywords: ["lane", "tab"]) { w, _ in w.moveLane(1) },
        .init(section: "Move", title: "Previous Split", keys: "⇧Tab", match: ["shift+tab"], scope: .list, keywords: ["lane", "tab"]) { w, _ in w.moveLane(-1) },
        .init(section: "Move", title: "Split 1–9", keys: "⌘1–⌘9", match: (1...9).map { "cmd+\($0)" }, keywords: ["lane", "tab", "number"]) { w, spec in
            w.goLane(index: (Int(spec.dropFirst("cmd+".count)) ?? 1) - 1)
        },
        .init(section: "Move", title: "Jump to Top", keys: "⌘↑", match: ["cmd+up"], scope: .list) { w, _ in w.move(-1_000_000) },
        .init(section: "Move", title: "Jump to Bottom", keys: "⌘↓", match: ["cmd+down"], scope: .list) { w, _ in w.move(1_000_000) },
        .init(section: "Move", title: "Next Account", keys: "⌃Tab", match: ["ctrl+tab"], scope: .everywhere, keywords: ["switch", "account"]) { w, _ in w.cycleAccount(1) },
        .init(section: "Move", title: "Previous Account", keys: "⌃⇧Tab", match: ["ctrl+shift+tab"], scope: .everywhere, keywords: ["switch", "account"]) { w, _ in w.cycleAccount(-1) },

        // Reading
        .init(section: "Reading", title: "Scroll Down", keys: "↓", match: ["down"], scope: .thread, repeats: true) { w, _ in w.cursor.send(.scroll(64)) },
        .init(section: "Reading", title: "Scroll Up", keys: "↑", match: ["up"], scope: .thread, repeats: true) { w, _ in w.cursor.send(.scroll(-64)) },
        .init(section: "Reading", title: "Page Down", keys: "Space / fn↓", match: ["space", "pagedown"], scope: .thread, repeats: true) { w, _ in w.cursor.send(.scroll(.infinity)) },
        .init(section: "Reading", title: "Page Up", keys: "⇧Space / fn↑", match: ["shift+space", "pageup"], scope: .thread, repeats: true) { w, _ in w.cursor.send(.scroll(-.infinity)) },
        .init(section: "Reading", title: "Scroll to Top", keys: "⌘↑", match: ["cmd+up"], scope: .thread) { w, _ in w.cursor.send(.ends(bottom: false)) },
        .init(section: "Reading", title: "Scroll to Bottom", keys: "⌘↓", match: ["cmd+down"], scope: .thread) { w, _ in w.cursor.send(.ends(bottom: true)) },
        .init(section: "Reading", title: "Next Message", keys: "N / ⇧N", match: ["n", "shift+n"], scope: .thread) { w, _ in w.cursor.send(.message(1)) },
        .init(section: "Reading", title: "Previous Message", keys: "P", match: ["p"], scope: .thread) { w, _ in w.cursor.send(.message(-1)) },
        .init(section: "Reading", title: "Open or Close Message", keys: "O", match: ["o"], scope: .thread, keywords: ["expand", "collapse"]) { w, _ in
            w.cursor.send(.toggle)
        },
        .init(section: "Reading", title: "Open or Close All Messages", keys: "⇧O", match: ["shift+o"], scope: .thread, keywords: ["expand", "collapse"]) { w, _ in
            w.cursor.send(.toggleAll)
        },
        .init(section: "Reading", title: "Load Images", keys: "⇧L", match: ["shift+l"], scope: .thread, keywords: ["remote", "pictures"]) { w, _ in w.model.loadImages() },
        .init(section: "Reading", title: "Copy Sign-in Code", keys: "⌘⇧C", match: ["cmd+shift+c"], keywords: ["code", "otp"]) { w, _ in w.copyCode() },

        // Select
        .init(section: "Select", title: "Select Conversation", keys: "X / Space / ⌘-click", match: ["x", "space"], scope: .list) { w, _ in w.togglePick() },
        .init(section: "Select", title: "Add to Selection Down", keys: "⇧J / ⇧↓", match: ["shift+j", "shift+down"], scope: .list, repeats: true) { w, _ in w.extendPick(1) },
        .init(section: "Select", title: "Add to Selection Up", keys: "⇧K / ⇧↑", match: ["shift+k", "shift+up"], scope: .list, repeats: true) { w, _ in w.extendPick(-1) },
        .init(section: "Select", title: "Select All From Here", keys: "⌘A", match: ["cmd+a"], scope: .list) { w, _ in w.pickFromHere() },
        .init(section: "Select", title: "Select All", keys: "⌘⇧A", match: ["cmd+shift+a"], scope: .list) { w, _ in w.pickAll() },

        // Triage
        .init(section: "Triage", title: "Done", keys: "E", match: ["e"], keywords: ["archive"]) { w, _ in w.act(.done) },
        .init(section: "Triage", title: "Not Done, or Delete Single Emails in Split", keys: "⇧E", match: ["shift+e"], keywords: ["inbox", "unarchive", "delete all", "clear"]) { w, _ in w.shiftE() },
        .init(section: "Triage", title: "Star", keys: "S", match: ["s"], keywords: ["flag", "unstar"]) { w, _ in w.act(.star) },
        .init(section: "Triage", title: "Mark as Read or Unread", keys: "U", match: ["u"], keywords: ["seen", "mark"]) { w, _ in w.act(.read) },
        .init(section: "Triage", title: "Delete", keys: "# / ⌫", match: ["#", "delete", "cmd+delete"], keywords: ["delete", "bin"]) { w, _ in w.act(.trash) },
        .init(section: "Triage", title: "Mark as Spam or Not Spam", keys: "!", match: ["!"], keywords: ["junk"]) { w, _ in w.act(.spam) },
        .init(section: "Triage", title: "Snooze", keys: "H", match: ["h"], keywords: ["later", "remind", "defer"]) { w, _ in w.openSnooze() },
        .init(section: "Triage", title: "Label", keys: "L", match: ["l"], keywords: ["tag", "folder"]) { w, _ in w.openPicker(.label) },
        .init(section: "Triage", title: "Move", keys: "V", match: ["v"], keywords: ["folder", "file"]) { w, _ in w.openPicker(.move) },
        .init(section: "Triage", title: "Move to Split", keys: "M", match: ["m"], keywords: ["reassign", "lane", "sort"]) { w, _ in w.openSplitPicker() },
        .init(section: "Triage", title: "Undo", keys: "Z / ⌘Z", match: ["z", "cmd+z"]) { w, _ in
            // What the toast shows is what Z takes back, in the toast's order (`UndoToast`).
            if let pending = w.model.undoSend { w.app.undoSend(pending, in: w.model) }
            else if w.model.sendingFromComposer { return }
            else if w.model.calendarToast != nil { Task { await w.model.undoCalendar() } }
            else if w.model.discardedDraft != nil { if let d = w.model.restoreDiscardedDraft() { w.app.edit(d, in: w.model) } }
            else { w.model.undo() }
        },

        // Write
        // In a thread with the side panel shown, `C` is the panel's Email: a message to the person it shows.
        .init(section: "Write", title: "Email the Person in the Side Panel", keys: "C", match: ["c"], scope: .thread, keywords: ["contact", "write"]) { w, _ in
            if w.panelShown, let a = w.panelAddress { w.app.edit(w.model.newDraft(to: [a]), in: w.model) } else { w.app.compose(reply: false) }
        },
        .init(section: "Write", title: "New Message", keys: "C / ⌘N", match: ["c"], keywords: ["compose", "write"]) { w, _ in w.app.compose(reply: false) },
        .init(section: "Write", title: "Reply", keys: "R", match: ["r"]) { w, _ in w.reply(all: false) },
        .init(section: "Write", title: "Reply All", keys: "↩ / A", match: ["a"], keywords: ["everyone"]) { w, _ in w.reply(all: true) },
        .init(section: "Write", title: "Reply All", keys: "↩", match: ["return"], scope: .thread) { w, _ in w.reply(all: true) },
        .init(section: "Write", title: "Forward", keys: "F", match: ["f"]) { w, _ in w.forward() },

        // Go to
        .init(section: "Go to", title: "Inbox", keys: "G I", match: ["g i"], scope: .everywhere) { w, _ in w.goInbox() },
        .init(section: "Go to", title: "Snoozed", keys: "G H", match: ["g h"], scope: .everywhere, keywords: ["snooze", "later", "reminders"]) { w, _ in
            if w.model.canSnooze { w.go(.role("snoozed")) }
        },
        .init(section: "Go to", title: "Starred", keys: "G S", match: ["g s"], scope: .everywhere) { w, _ in w.go(.starred) },
        .init(section: "Go to", title: "Drafts", keys: "G D", match: ["g d"], scope: .everywhere) { w, _ in w.go(.role("drafts")) },
        .init(section: "Go to", title: "Sent", keys: "G T", match: ["g t"], scope: .everywhere) { w, _ in w.go(.role("sent")) },
        .init(section: "Go to", title: "Done", keys: "G E", match: ["g e"], scope: .everywhere, keywords: ["archive"]) { w, _ in w.go(.role("archive")) },
        .init(section: "Go to", title: "Spam", keys: "G !", match: ["g !"], scope: .everywhere, keywords: ["junk"]) { w, _ in if w.model.hasJunk { w.go(.role("junk")) } },
        .init(section: "Go to", title: "Trash", keys: "G #", match: ["g #"], scope: .everywhere) { w, _ in w.go(.role("trash")) },
        .init(section: "Go to", title: "A Mailbox or Label", keys: "G L", match: ["g l"], scope: .everywhere, keywords: ["folder", "label"]) { w, _ in w.openPicker(.go) },
        .init(section: "Go to", title: "Calendar", keys: "G C", match: ["g c"], scope: .everywhere, keywords: ["week", "events", "schedule"]) { w, _ in w.openCalendar() },
        .init(section: "Go to", title: KeyMap.todayTitle, keys: "G B", match: ["g b"], scope: .everywhere, keywords: ["calendar", "agenda", "day panel"]) { w, _ in
            // From the calendar or a thread, back to the list with Today beside it.
            w.toggleToday()
        },
        .init(section: "Go to", title: "Show or Hide the Side Panel", keys: "I", match: ["i"], keywords: ["opens", "contact", "today", "sidebar", "info"]) { w, _ in
            w.togglePanel()
        },

        // Calendar (spec "Getting around on the Mac")
        .init(section: "Calendar", title: "Event from Email", keys: "B", match: ["b"], scope: .thread, keywords: ["add", "create", "schedule", "meeting"]) { w, _ in w.eventFromEmail() },
        .init(section: "Calendar", title: "New Event", keys: "⇧B", match: ["shift+b"], keywords: ["add", "quick add", "create"]) { w, _ in w.newEventFromMail() },
        .init(section: "Calendar", title: "Today", keys: "T", match: ["t"], scope: .calendar) { w, _ in w.calendar.today() },
        .init(section: "Calendar", title: "Next Period", keys: "J / →", match: ["j", "right"], scope: .calendar, keywords: ["week", "forward"], repeats: true) { w, _ in w.calendar.step(1) },
        .init(section: "Calendar", title: "Previous Period", keys: "K / ←", match: ["k", "left"], scope: .calendar, keywords: ["week", "back"], repeats: true) { w, _ in w.calendar.step(-1) },
        .init(section: "Calendar", title: "Show 1 to 7 Days", keys: "1–7", match: (1...7).map { "\($0)" }, scope: .calendar, keywords: ["days", "number"]) { w, spec in
            w.calendar.setDays(Int(spec) ?? 7)
        },
        .init(section: "Calendar", title: "One Day More", keys: "+", match: ["+", "="], scope: .calendar, keywords: ["days"]) { w, _ in w.calendar.setDays(w.calendar.span.days + 1) },
        .init(section: "Calendar", title: "One Day Fewer", keys: "−", match: ["-"], scope: .calendar, keywords: ["days"]) { w, _ in w.calendar.setDays(w.calendar.span.days - 1) },
        .init(section: "Calendar", title: "Day", keys: "⌘1", match: ["cmd+1"], scope: .calendar) { w, _ in w.calendar.show(.day) },
        .init(section: "Calendar", title: "Week", keys: "⌘2", match: ["cmd+2"], scope: .calendar) { w, _ in w.calendar.show(.week) },
        .init(section: "Calendar", title: "Month", keys: "⌘3", match: ["cmd+3"], scope: .calendar) { w, _ in w.calendar.show(.month) },
        .init(section: "Calendar", title: "Schedule", keys: "⌘4", match: ["cmd+4"], scope: .calendar, keywords: ["agenda", "list"]) { w, _ in w.calendar.show(.schedule) },
        .init(section: "Calendar", title: "Next Event", keys: "Tab / ↓", match: ["tab", "down"], scope: .calendar, repeats: true) { w, _ in w.calendar.walk(1) },
        .init(section: "Calendar", title: "Previous Event", keys: "⇧Tab / ↑", match: ["shift+tab", "up"], scope: .calendar, repeats: true) { w, _ in w.calendar.walk(-1) },
        .init(section: "Calendar", title: "Next Upcoming Event", keys: "N", match: ["n"], scope: .calendar, keywords: ["meeting"]) { w, _ in w.calendar.nextUpcoming() },
        .init(section: "Calendar", title: "Back to the Previous Range", keys: "⌘[", match: ["cmd+["], scope: .calendar) { w, _ in w.calendar.goBack() },
        .init(section: "Calendar", title: "Zoom In", keys: "⌘+", match: ["cmd+=", "cmd+shift+="], scope: .calendar, keywords: ["hours", "bigger"]) { w, _ in w.calendar.zoom(by: 1.25) },
        .init(section: "Calendar", title: "Zoom Out", keys: "⌘−", match: ["cmd+-"], scope: .calendar, keywords: ["hours", "smaller"]) { w, _ in w.calendar.zoom(by: 0.8) },
        .init(section: "Calendar", title: "Next Month in the Sidebar", keys: "⌥↓", match: ["opt+down"], scope: .calendar, repeats: true) { w, _ in w.calendar.turnMonth(1) },
        .init(section: "Calendar", title: "Previous Month in the Sidebar", keys: "⌥↑", match: ["opt+up"], scope: .calendar, repeats: true) { w, _ in w.calendar.turnMonth(-1) },
        .init(section: "Calendar", title: "Show or Hide the Sidebar", keys: "⌃⌘S", match: ["cmd+ctrl+s"], scope: .calendar) { w, _ in w.calendar.sidebar.toggle() },
        .init(section: "Calendar", title: "New Event", keys: "C", match: ["c"], scope: .calendar, keywords: ["add", "quick add", "create"]) { w, _ in w.calendar.openQuickAdd() },
        .init(section: "Calendar", title: "Open Event", keys: "↩", match: ["return"], scope: .calendar, keywords: ["details"]) { w, _ in w.calendar.openDetails() },
        .init(section: "Calendar", title: "Edit Event", keys: "E", match: ["e"], scope: .calendar, keywords: ["change"]) { w, _ in w.calendar.openEditor() },
        .init(section: "Calendar", title: "Duplicate Event", keys: "D", match: ["d"], scope: .calendar, keywords: ["copy"]) { w, _ in w.calendar.duplicate() },
        .init(section: "Calendar", title: "Delete Event", keys: "⌫", match: ["delete", "cmd+delete"], scope: .calendar, keywords: ["remove", "cancel"]) { w, _ in w.calendar.deleteSelected() },
        .init(section: "Calendar", title: "Open Email", keys: "O", match: ["o"], scope: .calendar, keywords: ["conversation", "thread", "message"]) { w, _ in w.calendar.openEmail() },
        .init(section: "Calendar", title: "Join Meeting", keys: "⌘J", match: ["cmd+j"], scope: .calendar, keywords: ["video", "zoom", "meet"]) { w, _ in w.calendar.join() },
        .init(section: "Calendar", title: "Join Next Meeting", keys: "⌘J", match: ["cmd+j"], keywords: ["video", "zoom", "meet"]) { w, _ in w.joinNext() },
        .init(section: "Calendar", title: "Answer Yes", keys: "⌥Y", match: ["opt+y"], scope: .thread, keywords: ["accept", "rsvp", "invitation"]) { w, _ in w.model.answerInvitation("ACCEPTED") },
        .init(section: "Calendar", title: "Answer Maybe", keys: "⌥M", match: ["opt+m"], scope: .thread, keywords: ["tentative", "rsvp", "invitation"]) { w, _ in w.model.answerInvitation("TENTATIVE") },
        .init(section: "Calendar", title: "Answer No", keys: "⌥N", match: ["opt+n"], scope: .thread, keywords: ["decline", "rsvp", "invitation"]) { w, _ in w.model.answerInvitation("DECLINED") },
        .init(section: "Calendar", title: "Answer Yes", keys: "⌥Y", match: ["opt+y"], scope: .calendar, keywords: ["accept", "rsvp"]) { w, _ in w.calendar.answer("ACCEPTED") },
        .init(section: "Calendar", title: "Answer Maybe", keys: "⌥M", match: ["opt+m"], scope: .calendar, keywords: ["tentative", "rsvp"]) { w, _ in w.calendar.answer("TENTATIVE") },
        .init(section: "Calendar", title: "Answer No", keys: "⌥N", match: ["opt+n"], scope: .calendar, keywords: ["decline", "rsvp"]) { w, _ in w.calendar.answer("DECLINED") },
        .init(section: "Calendar", title: "Undo", keys: "Z / ⌘Z", match: ["z", "cmd+z"], scope: .calendar) { w, _ in Task { await w.calendar.model.undoCalendar() } },
        .init(section: "Calendar", title: "Close", keys: "Esc", match: ["escape"], scope: .calendar, keywords: ["mail", "back"]) { w, _ in w.calendarEscape() },

        // App
        .init(section: "Reading", title: "Find in Conversation", keys: "⌘F", match: ["cmd+f"], scope: .thread, keywords: ["search", "text"]) { w, _ in w.openFind() },
        .init(section: "Reading", title: "Find Next", keys: "⌘G", match: ["cmd+g"], scope: .thread) { w, _ in w.findStep(1) },
        .init(section: "Reading", title: "Find Previous", keys: "⇧⌘G", match: ["cmd+shift+g"], scope: .thread) { w, _ in w.findStep(-1) },
        .init(section: "Reading", title: "Print Conversation", keys: "⌘P", match: ["cmd+p"], scope: .thread, keywords: ["print", "pdf"]) { w, _ in w.printCurrentThread() },
        .init(section: "App", title: "Search", keys: "/", match: ["/", "cmd+f"], scope: .everywhere, keywords: ["find"]) { w, _ in w.openSearch() },
        .init(section: "App", title: "Sync Now", keys: "⇧⌘R", match: [], scope: .everywhere, keywords: ["refresh", "reload", "fetch"]) { w, _ in w.app.refreshAll() },
        .init(section: "App", title: "Command Palette", keys: "⌘K", match: [], scope: .everywhere, keywords: ["commands"]) { w, _ in w.app.paletteOpen = true },
        .init(section: "App", title: "Keyboard Shortcuts", keys: "?", match: ["?"], scope: .everywhere, keywords: ["help", "keys"]) { w, _ in w.overlay = .help },
        .init(section: "App", title: "Settings", keys: "⌘,", match: [], scope: .everywhere, keywords: ["preferences", "lanes", "splits", "accounts", "access", "routing"]) { w, _ in
            w.openSettings()
        },
    ]

    static func binding(for spec: String, in place: KeyPlace) -> KeyBinding? {
        bindings.first { $0.works(in: place) && $0.match.contains(spec) }
    }

    /// A key press as the table writes it. Shifted punctuation is its symbol ("#", "!", "?") without "shift+".
    static func spec(_ e: NSEvent) -> String {
        let special: [UInt16: String] = [36: "return", 76: "return", 53: "escape", 48: "tab", 125: "down", 126: "up", 123: "left",
                                         124: "right", 51: "delete", 117: "delete", 49: "space", 121: "pagedown", 116: "pageup"]
        var key = special[e.keyCode] ?? (e.charactersIgnoringModifiers ?? "").lowercased()
        let f = e.modifierFlags.intersection([.command, .shift, .option, .control])
        if f == .shift, special[e.keyCode] == nil, let c = e.characters?.first, !c.isLetter { return String(c) }
        if f.contains(.shift) { key = "shift+" + key }
        if f.contains(.option) { key = "opt+" + key }
        if f.contains(.control) { key = "ctrl+" + key }
        if f.contains(.command) { key = "cmd+" + key }
        return key
    }
}

/// The help sheet (`?`): every binding of the table, by section, searchable by what a key does or by the key.
struct HelpSheet: View {
    let place: KeyPlace
    let close: () -> Void
    @State private var query = ""
    @FocusState private var focused: Bool

    struct Row: Identifiable {
        let title: String
        let keys: String
        var id: String { title + keys }
    }

    /// One row per title: a command with keys in both places lists them together. The place shown goes first.
    static func sections(_ place: KeyPlace, query: String) -> [(String, [Row])] {
        var order: [String] = [], rows: [String: [Row]] = [:]
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        let bindings = KeyMap.bindings.filter { $0.works(in: place) } + KeyMap.bindings.filter { !$0.works(in: place) }
        for b in bindings {
            if !q.isEmpty {
                let words = q.split(separator: " ")
                let hay = (b.title + " " + b.keywords.joined(separator: " ")).lowercased()
                // A shortcut matches as typed, alone or as one of the binding's alternatives ("#" finds "# / ⌫").
                let squash = { (k: String) in k.lowercased().replacingOccurrences(of: " ", with: "") }
                let keyHit = b.keys.components(separatedBy: " / ").contains { squash($0) == squash(q) }
                guard keyHit || words.allSatisfy({ hay.contains($0) }) else { continue }
            }
            if rows[b.section] == nil { order.append(b.section) }
            if let i = rows[b.section]?.firstIndex(where: { $0.title == b.title }) {
                let old = rows[b.section]![i]
                if !old.keys.contains(b.keys) { rows[b.section]![i] = Row(title: old.title, keys: old.keys + " / " + b.keys) }
            } else {
                rows[b.section, default: []].append(Row(title: b.title, keys: b.keys))
            }
        }
        return order.map { ($0, rows[$0]!) }
    }

    var body: some View {
        let sections = Self.sections(place, query: query)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "keyboard").foregroundStyle(Theme.secondary)
                TextField("Find a shortcut", text: $query).textFieldStyle(.plain).font(.system(size: 15)).focused($focused)
                    .onKeyPress(.escape) { close(); return .handled }
                Text("esc").font(.system(size: 11)).foregroundStyle(Theme.secondary)
            }
            .padding(14)
            Divider()
            ScrollView {
                let columns = [GridItem(.flexible(), spacing: 28, alignment: .top), GridItem(.flexible(), spacing: 28, alignment: .top)]
                LazyVGrid(columns: columns, alignment: .leading, spacing: 18) {
                    ForEach(sections, id: \.0) { title, rows in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.secondary).padding(.bottom, 2)
                            ForEach(rows) { r in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(r.title).font(.system(size: 13))
                                    Spacer(minLength: 10)
                                    Text(r.keys).font(.system(size: 12, design: .rounded)).foregroundStyle(Theme.secondary)
                                }
                            }
                        }
                    }
                }
                .padding(18)
                if sections.isEmpty {
                    Text("No shortcut matches “\(query)”").foregroundStyle(Theme.secondary).padding(.top, 30)
                }
            }
        }
        .frame(width: 680, height: 560)
        .onAppear { focused = true }
    }
}
