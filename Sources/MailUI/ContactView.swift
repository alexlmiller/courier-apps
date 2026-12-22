import MailCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// One person, from the local store (mail-refresh.md "Contact view"): the Mac's right panel beside an open message,
/// and the iPhone's sheet.
public struct ContactView: View {
    @Environment(AppState.self) private var app
    let model: AccountModel
    let address: EmailAddress
    let close: () -> Void
    /// In the Mac's side panel, which stays open: no close button, and `C` is the window's key, not the view's.
    let inPanel: Bool
    @State private var card: ContactCard?
    @State private var loaded = false

    public init(model: AccountModel, address: EmailAddress, inPanel: Bool = false, close: @escaping () -> Void) {
        self.model = model
        self.address = address
        self.inPanel = inPanel
        self.close = close
    }

    private var shown: EmailAddress { card?.address ?? address }
    private var name: String { shown.name.flatMap { $0.isEmpty ? nil : $0 } ?? shown.email }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                actions.padding(.top, 14)
                if let card { summary(card).padding(.top, 14) }
                if let card, !card.waiting.isEmpty {
                    section("Waiting")
                    ForEach(card.waiting) { c in
                        line(c.subject, "\(firstName) wrote \(OpenTime.detail(c.theirsAt ?? c.latestAt).lowercasedFirst)") {
                            open(c.id)
                        }
                    }
                }
                if let card {
                    let upcoming = card.upcoming.filter {
                        !$0.declined && !$0.cancelled && !model.hiddenCalendars.contains($0.calendarHref)
                    }
                    if !upcoming.isEmpty {
                        section("Coming up")
                        ForEach(upcoming) { e in event(e) }
                    }
                }
                if let card, !card.recent.isEmpty {
                    section("Mail")
                    ForEach(card.recent) { c in line(c.subject, describe(c)) { open(c.id) } }
                }
                if let card, !card.files.isEmpty {
                    section("Files")
                    ForEach(card.files) { f in file(f) }
                }
                Rectangle().fill(Theme.hairline).frame(height: 1).padding(.top, 22)
                HStack {
                    Text("Load images from verified domains").scaledFont(Self.body)
                    Spacer(minLength: 8)
                    Toggle("Load images from verified domains", isOn: Binding(
                        get: { model.alwaysLoadsImages(address.email) },
                        set: { model.setAlwaysLoadImages(address.email, $0) }))
                        .labelsHidden().toggleStyle(.switch).tint(Theme.switchOn)
                        #if os(macOS)
                        .controlSize(.small)
                        #endif
                }
                .padding(.vertical, 10)
                if !model.context.isSample {
                    HStack {
                        Text("Alerts").scaledFont(Self.body)
                        Spacer(minLength: 8)
                        Picker("Alerts", selection: Binding<String>(
                            get: { model.senderAlertMode(for: address.email)?.rawValue ?? "default" },
                            set: { next in
                                let mode: SenderAlertMode? = next == "default" ? nil : SenderAlertMode(rawValue: next)
                                Task { try? await model.setSenderAlertOverride(address: address.email, mode: mode) }
                            }
                        )) {
                            Text("Default").tag("default")
                            Text("VIP (Always Alert)").tag(SenderAlertMode.alert.rawValue)
                            Text("Muted").tag(SenderAlertMode.quiet.rawValue)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        #if os(macOS)
                        .controlSize(.small)
                        #endif
                    }
                    .padding(.vertical, 6)
                }
            }
            .padding(.horizontal, Self.inset).padding(.top, Self.top).padding(.bottom, 24)
        }
        .background(inPanel ? Color.clear : Theme.ground)
        .task(id: address.email) {
            loaded = false
            card = await model.contactCard(address.email)
            loaded = true
        }
    }

    private var firstName: String { ComposerSession.firstName(shown) }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(initials).font(.system(size: Self.avatar * 0.36, weight: .semibold)).foregroundStyle(Theme.ink)
                .frame(width: Self.avatar, height: Self.avatar)
                .background(Theme.fill, in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(name).scaledFont(Self.title, weight: .semibold).lineLimit(1)
                if shown.name != nil {
                    Text(shown.email).scaledFont(Self.detail).foregroundStyle(Theme.secondary).lineLimit(1).textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            #if os(macOS)
            if !inPanel { PanelClose(action: close) }
            #else
            Button("Done", action: close).fontWeight(.semibold).foregroundStyle(Theme.ink)
            #endif
        }
    }

    private var initials: String {
        let words = name.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "@" }).prefix(2)
        return words.compactMap(\.first).map { String($0).uppercased() }.joined()
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button {
                app.edit(model.newDraft(to: [shown]), in: model)
                if !inPanel { close() }
            } label: {
                HStack(spacing: 6) {
                    Text("Email")
                    #if os(macOS)
                    ButtonKey("C", dark: true)
                    #endif
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            #if os(macOS)
            .keyboardShortcut(inPanel ? nil : KeyboardShortcut("c", modifiers: []))
            #endif
            Button(Self.copyLabel) { copy(shown.email) }.buttonStyle(OutlineButtonStyle())
        }
    }

    private func summary(_ c: ContactCard) -> some View {
        var parts: [String] = []
        let since = c.since.map { " since \(Self.monthYear.string(from: $0))" } ?? ""
        parts.append("\(c.conversations) conversation\(c.conversations == 1 ? "" : "s")\(since).")
        if let t = c.replyTime { parts.append("You usually hear back \(Self.within(t)).") }
        if c.verified { parts.append("Verified sender.") }
        return Text(parts.joined(separator: " ")).scaledFont(Self.detail).foregroundStyle(Theme.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func section(_ title: String) -> some View {
        Text(title).scaledFont(Self.small, weight: .semibold).foregroundStyle(Theme.secondary)
            .padding(.top, 20).padding(.bottom, 6)
    }

    private func line(_ title: String, _ detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title.isEmpty ? "(no subject)" : title).scaledFont(Self.body).foregroundStyle(Theme.ink).lineLimit(1)
                Text(detail).scaledFont(Self.small).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func event(_ e: CalendarItem) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2).fill(AgendaView.color(e.color)).frame(width: 8, height: 8)
            Text(e.shownTitle).scaledFont(Self.body).lineLimit(1)
            Spacer(minLength: 8)
            Text(e.allDay ? Self.day(e.start) : Self.when(e.start)).scaledFont(Self.small)
                .foregroundStyle(Theme.secondary)
        }
        .padding(.vertical, 5)
    }

    private func file(_ f: ContactCard.File) -> some View {
        Button { open(f.threadId) } label: {
            HStack(spacing: 8) {
                Image(systemName: "paperclip").scaledFont(12).foregroundStyle(Theme.secondary)
                Text(f.name).scaledFont(Self.body).foregroundStyle(Theme.ink).lineLimit(1)
                Spacer(minLength: 8)
                Text(Self.day(f.at)).scaledFont(Self.small).foregroundStyle(Theme.secondary)
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func describe(_ c: ContactCard.Conversation) -> String {
        var parts = [Self.day(c.latestAt)]
        if c.messageCount > 1 { parts.append("\(c.messageCount) messages") }
        if c.youWrote { parts.append("you wrote") }
        return parts.joined(separator: " · ")
    }

    private func open(_ thread: String) {
        model.openThread(thread)
        if !inPanel { close() }
    }

    private func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    static func within(_ t: TimeInterval) -> String {
        switch t {
        case ..<3_600: "within the hour"
        case ..<(6 * 3_600): "within hours"
        case ..<86_400: "within a day"
        case ..<(7 * 86_400): "within a week"
        default: "in over a week"
        }
    }

    /// "Today", "Yesterday", "Tomorrow", "Dec 9".
    static func day(_ d: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) { return "Today" }
        if let t = cal.date(byAdding: .day, value: 1, to: now), cal.isDate(d, inSameDayAs: t) { return "Tomorrow" }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: y) { return "Yesterday" }
        return d.formatted(.dateTime.month(.abbreviated).day())
    }

    static func when(_ d: Date) -> String { "\(day(d)) \(d.formatted(date: .omitted, time: .shortened))" }

    private static let monthYear: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMyyyy")
        return f
    }()

    #if os(macOS)
    static let copyLabel = "Copy address"
    static let title: CGFloat = 14.5, detail: CGFloat = 12.5, body: CGFloat = 13, small: CGFloat = 11.5, avatar: CGFloat = 44
    static let inset: CGFloat = 18, top: CGFloat = 16
    #else
    static let copyLabel = "Copy"
    static let title: CGFloat = 20, detail: CGFloat = 15, body: CGFloat = 16, small: CGFloat = 13.5, avatar: CGFloat = 56
    static let inset: CGFloat = 20, top: CGFloat = 20
    #endif
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}
