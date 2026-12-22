import MailCore
import MailUI
import SwiftUI

/// The places to go, for the Inbox title's menu and the Mailbox menu in the menu bar: the "Go to" rows of the key
/// table (so a menu and its key always agree), then the account's own mailboxes.
struct MailboxMenuItems: View {
    /// The window to act on, read when an item is chosen.
    let window: () -> MacWindow?
    /// Whose mailboxes to list.
    let model: AccountModel?
    let hasCalendar: Bool

    var body: some View {
        ForEach(KeyMap.bindings.filter { $0.section == "Go to" && $0.title != "A Mailbox or Label" }, id: \.title) { b in
            if (b.title != "Spam" || model?.hasJunk != false),
               (b.title != "Snoozed" || model?.canSnooze == true),
               (!["Calendar", KeyMap.todayTitle].contains(b.title) || hasCalendar) {
                Button(b.title) { if let w = window() { b.run(w, b.match.first ?? "") } }
            }
        }
        if let model {
            let others = model.mailboxes.filter { m in !PrimaryMailbox.all.contains { $0.role == m.role } }
            if !others.isEmpty {
                Divider()
                ForEach(others) { m in Button(m.name) { window()?.go(.id(m.id)) } }
            }
        }
        Divider()
        Button("Go to Mailbox or Label…") { window()?.openPicker(.go) }
    }
}

/// The Message menu's triage items beyond Done and Read, with the key each has in the window.
struct MessageMenuItems: View {
    var body: some View {
        Button("Star  S") { MacWindow.forMenu?.act(.star) }
        Button("Snooze…  H") { MacWindow.forMenu?.openSnooze() }
        Button("Label…  L") { MacWindow.forMenu?.openPicker(.label) }
        Button("Move…  V") { MacWindow.forMenu?.openPicker(.move) }
        Button("Move to Split…  M") { MacWindow.forMenu?.openSplitPicker() }
        Button("Not Done  ⇧E") { MacWindow.forMenu?.act(.inbox) }
        Button("Delete  #") { MacWindow.forMenu?.act(.trash) }
        Divider()
        Button("Mark as Spam  !") { MacWindow.forMenu?.act(.spam) }
    }
}

/// Window › Mail (⌘0): brings the mail window back after it was closed.
struct MainWindowCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Mail") {
            if let w = MacWindow.active?.window { w.makeKeyAndOrderFront(nil) } else { openWindow(id: "main") }
        }
        .keyboardShortcut("0")
    }
}
