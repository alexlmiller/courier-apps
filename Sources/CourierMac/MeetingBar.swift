import AppKit
import Carbon.HIToolbox
import MailCore
import MailUI
import SwiftUI

// The menu bar item (MacMenuBar artboard, spec › Mac › Menu bar): the next meeting with a countdown in the bar, and a
// panel with Join, quick add, Today and Tomorrow. The app delegate owns it, so it stays with the window closed. The title
// and join rules are `MeetingAgenda`, ported from the work app's `Sources/MeetingBar.swift`.

/// Ticks the bar's countdown. One per app.
@MainActor @Observable final class MeetingClock {
    var now = Date()
    @ObservationIgnored private var timer: Timer?

    init() {
        let t = Timer(timeInterval: 15, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.now = Date() } }
        t.tolerance = 2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}

/// The status item and its popover. Shown while the current account has a calendar and View › Show in Menu Bar is on.
@MainActor final class MeetingBar: NSObject {
    static let shared = MeetingBar()
    static let preference = "showMeetingBar"
    var app: AppState?
    private var calendarOwner: AccountModel? {
        guard let app, let model = app.current else { return nil }
        return app.inboxOwner(for: model)
    }
    let clock = MeetingClock()
    private var item: NSStatusItem?
    private let popover = NSPopover()

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: preference) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: preference); shared.refresh() }
    }

    func start() {
        popover.behavior = .transient
        popover.animates = false
        popover.appearance = nil
        refresh()
    }

    /// Shows or hides the item and sets its title, then again whenever what they read changes.
    func refresh() {
        withObservationTracking {
            let model = calendarOwner
            let visible = Self.enabled && model?.hasCalendar == true
            setVisible(visible)
            guard visible, let model, let button = item?.button else { return }
            let now = clock.now
            let title = MeetingAgenda(MeetingBarPanel.items(model), now: now).title(at: now)
            let text = title.isEmpty ? "" : " " + title
            if button.title != text { button.title = text }
        } onChange: {
            Task { @MainActor in MeetingBar.shared.refresh() }
        }
    }

    private func setVisible(_ visible: Bool) {
        guard visible != (item != nil) else { return }
        if !visible {
            popover.close()
            MeetingHotKey.shared.unregister()
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "calendar", accessibilityDescription: "Meetings")
        item.button?.imagePosition = .imageLeading
        item.button?.target = self
        item.button?.action = #selector(clicked)
        self.item = item
        MeetingHotKey.shared.register()
    }

    @objc private func clicked() { toggle(typing: false) }

    /// The popover under the item; `typing` puts the cursor in quick add.
    func toggle(typing: Bool) {
        if popover.isShown, !typing { popover.close(); return }
        guard let model = calendarOwner, let button = item?.button else { return }
        if !popover.isShown {
            popover.appearance = NSApp.appearance
            popover.contentViewController = NSHostingController(rootView: MeetingBarPanel(model: model, clock: clock, typing: typing))
            NSApp.activate()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        } else {
            NotificationCenter.default.post(name: MeetingHotKey.pressed, object: nil)
        }
        popover.contentViewController?.view.window?.makeKey()
    }

    func close() { popover.close() }

    /// Opens a mail window when none is open. The menu bar's commands live for the whole run, so the View menu's
    /// toggle hands it over.
    fileprivate(set) static var openWindow: OpenWindowAction?
    static func openMain() { openWindow?(id: "main") }

    #if DEBUG
    var panelWindow: NSWindow? { popover.isShown ? popover.contentViewController?.view.window : nil }
    #endif
}

/// View › Show in Menu Bar.
struct MeetingBarToggle: View {
    @AppStorage(MeetingBar.preference) private var on = true
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let _ = { MeetingBar.openWindow = openWindow }()
        Toggle("Show in Menu Bar", isOn: Binding(get: { on }, set: { MeetingBar.enabled = $0 }))
    }
}

struct MeetingBarPanel: View {
    let model: AccountModel
    let clock: MeetingClock
    @State private var line = ""
    /// What Return just added, in the field until the next keystroke.
    @State private var added: String?
    @FocusState private var typing: Bool

    init(model: AccountModel, clock: MeetingClock, typing: Bool = false) {
        self.model = model
        self.clock = clock
        startTyping = typing
    }
    private let startTyping: Bool

    /// The account's agenda, one entry per event, respecting hidden calendars.
    static func items(_ model: AccountModel) -> [CalendarItem] {
        CalendarGrid.merge(model.agenda, calendars: model.calendars, hidden: model.hiddenCalendars).map(\.item)
    }

    var body: some View {
        let now = clock.now
        let a = MeetingAgenda(Self.items(model), now: now)
        VStack(alignment: .leading, spacing: 0) {
            if let m = a.current ?? a.next { header(m, now: now, join: a.joinTarget) }
            quickAdd
            Divider()
            section("Today", a.today, now: now, focus: a.current ?? a.next)
            if !a.tomorrow.isEmpty {
                Divider()
                section("Tomorrow", a.tomorrow, now: now, focus: nil)
            }
            Divider()
            Button { show { $0.openCalendar() } } label: {
                Text("Open calendar").font(.system(size: 12)).foregroundStyle(Theme.secondary)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14).padding(.vertical, 9)
        }
        .frame(width: 340)
        .foregroundStyle(Theme.ink)
        .background(Theme.ground)
        .onAppear { model.syncHiddenCalendarsFromDefaults(); model.reloadAgenda(); clock.now = Date(); if startTyping { typing = true } }
        .onReceive(NotificationCenter.default.publisher(for: MeetingHotKey.pressed)) { _ in typing = true }
    }

    private func header(_ m: CalendarItem, now: Date, join: CalendarItem?) -> some View {
        let range = Self.clock(m.start) + " – " + Self.clock(m.end)
        let when = m.start > now ? "In \(Self.countdown(m.start.timeIntervalSince(now)))" : "Now · \(MeetingAgenda.minutes(m.end.timeIntervalSince(now))) left"
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(when + " · " + range).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.accent)
                Text(m.shownTitle).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let join, let url = join.joinURL, join.id == m.id {
                Button { MeetingLink.open(url); MeetingBar.shared.close() } label: {
                    Text("Join \(EventDetailsCard.host(url))").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.onPrimary)
                        .padding(.horizontal, 14).frame(height: 30)
                        .background(Theme.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("j")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var quickAdd: some View {
        HStack(spacing: 8) {
            Image(systemName: "plus").font(.system(size: 13)).foregroundStyle(Theme.secondary)
            TextField(added ?? "New event", text: $line)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($typing)
                .onSubmit(add)
                .onChange(of: line) { if !line.isEmpty { added = nil } }
            KeyCap(key: "⌃⌥C")
        }
        .padding(.horizontal, 14).frame(height: 36)
    }

    private func section(_ name: String, _ items: [CalendarItem], now: Date, focus: CalendarItem?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(name).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary)
                .padding(.horizontal, 14).padding(.top, 9).padding(.bottom, 4)
            if items.isEmpty {
                Text("No meetings").font(.system(size: 13)).foregroundStyle(Theme.secondary).padding(.horizontal, 14).padding(.bottom, 6)
            }
            ForEach(items) { item in row(item, now: now, focused: item.id == focus?.id) }
        }
        .padding(.bottom, 4)
    }

    private func row(_ item: CalendarItem, now: Date, focused: Bool) -> some View {
        let answer = item.myPartstat == "NEEDS-ACTION"
        let past = item.end <= now
        let color = AgendaView.color(item.color)
        return HStack(spacing: 8) {
            Text(Self.clock(item.start)).font(.system(size: 13).monospacedDigit()).foregroundStyle(Theme.secondary)
                .frame(width: 44, alignment: .trailing)
            Circle().strokeBorder(color, lineWidth: 1.5).background(Circle().fill(answer ? .clear : color)).frame(width: 7, height: 7)
            Text(item.shownTitle)
                .font(.system(size: 13, weight: focused ? .semibold : .regular))
                .foregroundStyle(past ? Theme.secondary : Theme.ink)
                .lineLimit(1)
            Spacer(minLength: 6)
            if answer {
                Text("RSVP").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.emphasis)
            } else if let url = item.joinURL, !past {
                Button { MeetingLink.open(url); MeetingBar.shared.close() } label: {
                    HStack(spacing: 4) {
                        if let service = MeetingLink.kind(url) { MeetingServiceBadge(service: service, size: 13) }
                        Text(EventDetailsCard.host(url).replacingOccurrences(of: "Google ", with: ""))
                    }
                }
                .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Theme.secondary)
            }
        }
        .padding(.horizontal, 14).frame(height: 26)
        .background(focused ? Theme.selection : .clear)
        .contentShape(Rectangle())
        .onTapGesture {
            show { w in
                w.openCalendar()
                w.calendar.goTo(item.start)
                w.calendar.selected = item.id
            }
        }
    }

    /// Return: a line that names a title and a time is added here; anything else (an unclear guest, no time) opens in
    /// the calendar's quick add.
    private func add() {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        let r = model.quickAddParser().parse(text)
        if CalendarLookup.makesEvent(r), !r.guests.contains(where: \.isAmbiguous), let f = EventFields(r),
           let target = model.quickAddCalendar(named: r.calendar) {
            line = ""
            Task {
                if await model.addEvent(f, calendar: target.href) != nil {
                    added = "Added " + r.title + ", " + f.start.formatted(.dateTime.weekday(.abbreviated).hour().minute())
                }
            }
        } else {
            line = ""
            show { w in
                w.openCalendar()
                w.calendar.openQuickAdd(text)
            }
        }
    }

    /// The mail window in front, opened if it was closed, then `act` on it.
    private func show(_ act: @escaping @MainActor (MacWindow) -> Void) {
        MeetingBar.shared.close()
        NSApp.activate()
        if let w = MacWindow.active, let nw = w.window, nw.isVisible {
            nw.makeKeyAndOrderFront(nil)
            act(w)
        } else {
            MacWindow.pending = act
            MeetingBar.openMain()
        }
    }

    /// "9:00", "12:30", "2:00": the bar's times have no AM or PM.
    static func clock(_ d: Date) -> String {
        CalendarText.clock(d)
    }

    /// "12 min", "1 hr 5 min".
    static func countdown(_ seconds: TimeInterval) -> String {
        let m = Int((seconds / 60).rounded(.up))
        return m < 60 ? "\(m) min" : "\(m / 60) hr" + (m % 60 == 0 ? "" : " \(m % 60) min")
    }
}

/// `⌃⌥C` from any app while the item shows: its panel, with the cursor in quick add. A Carbon hot key needs no
/// Accessibility permission.
@MainActor final class MeetingHotKey {
    static let pressed = Notification.Name("courier.meetingHotKey")
    static let shared = MeetingHotKey()
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?

    func register() {
        guard ref == nil else { return }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { MeetingHotKey.open() } }
                return noErr
            }, 1, &spec, nil, &handler)
        }
        let id = EventHotKeyID(signature: OSType(0x43524352), id: 1) // "CRCR"
        RegisterEventHotKey(UInt32(kVK_ANSI_C), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &ref)
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
    }

    static func open() { MeetingBar.shared.toggle(typing: true) }
}
