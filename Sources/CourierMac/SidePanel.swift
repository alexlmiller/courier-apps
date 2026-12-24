import MailCore
import MailUI
import SwiftUI

/// The panel at the right of the Mac window (design.md "Layout", R6MacInboxPanel, R6MacThreadContact), 320 pt on the
/// page's ground with a hairline at its left. Beside the list: Recent opens or Today, switched at its top. Beside an
/// open message: its sender, or a person whose name was clicked (`ContactView`). `I` shows and hides it.
struct SidePanel: View {
    @Bindable var window: MacWindow
    @Bindable var model: AccountModel

    static let width: CGFloat = 320

    var body: some View {
        Group {
            if window.place == .thread {
                VStack(spacing: 0) {
                    if window.owner.hasCalendar {
                        threadTabs.padding(.horizontal, 16).padding(.top, 52).padding(.bottom, 8)
                    }
                    if window.threadPanelTab == .today, window.owner.hasCalendar {
                        DayPanel(model: window.owner, screen: window.calendar) { window.showInCalendar($0) }
                    } else if let a = window.panelAddress {
                        ContactView(model: model, address: a, inPanel: true) {}
                            .id(a.email)
                            .padding(.top, window.owner.hasCalendar ? 0 : 40)
                    } else {
                        Color.clear
                    }
                }
            } else if let destination = window.orderDestination {
                OrdersView(model: model, destination: destination) { window.orderDestination = nil }
                    .id(destination)
                    .padding(.top, 48)
            } else {
                VStack(spacing: 0) {
                    if window.owner.hasCalendar {
                        tabs.padding(.horizontal, 16).padding(.top, 52).padding(.bottom, 8)
                    } else {
                        Text("Recent opens").font(.system(size: 14.5, weight: .semibold)).foregroundStyle(Theme.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 18).padding(.top, 56).padding(.bottom, 8)
                    }
                    if window.panelTab == .today, window.owner.hasCalendar {
                        DayPanel(model: window.owner, screen: window.calendar) { window.showInCalendar($0) }
                    } else {
                        OpensList(model: model) { window.open($0, fromAlert: true) }
                    }
                }
            }
        }
        .frame(width: Self.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .background { MacMailPaper(panel: true, showsLandscape: window.orderDestination == nil) }
        .background(Theme.panel)
    }

    /// Contact | Today while reading a thread.
    private var threadTabs: some View {
        HStack(spacing: 2) {
            threadSegment("Contact", .contact)
            threadSegment("Today", .today)
        }
        .padding(2)
        .background(Theme.fill, in: Capsule())
    }

    private func threadSegment(_ title: String, _ tab: MacWindow.ThreadPanelTab) -> some View {
        let on = window.threadPanelTab == tab
        return Button { window.threadPanelTab = tab } label: {
            Text(title).font(.system(size: 12.5, weight: on ? .semibold : .regular))
                .foregroundStyle(on ? Theme.ink : Theme.secondary)
                .frame(maxWidth: .infinity, minHeight: 24)
                .background(on ? Theme.ground : .clear, in: Capsule())
                .shadow(color: on ? .black.opacity(0.08) : .clear, radius: 1, y: 0.5)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Opens | Today, as a segmented control.
    private var tabs: some View {
        HStack(spacing: 2) {
            segment("Opens", .opens)
            segment("Today", .today)
        }
        .padding(2)
        .background(Theme.fill, in: Capsule())
    }

    private func segment(_ title: String, _ tab: MacWindow.PanelTab) -> some View {
        let on = window.panelTab == tab
        return Button { window.panelTab = tab } label: {
            Text(title).font(.system(size: 12.5, weight: on ? .semibold : .regular))
                .foregroundStyle(on ? Theme.ink : Theme.secondary)
                .frame(maxWidth: .infinity, minHeight: 24)
                .background(on ? Theme.ground : .clear, in: Capsule())
                .shadow(color: on ? .black.opacity(0.08) : .clear, radius: 1, y: 0.5)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Recent opens in the panel: each tracked send, newest activity first, with whom it went to, its subject, when, and
/// "Opened N times" or "Unopened". A click opens the conversation.
struct OpensList: View {
    let model: AccountModel
    let open: (String) -> Void

    var body: some View {
        Group {
            if model.recentSends.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No tracked sends yet").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18).padding(.top, 14)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.recentSends) { s in
                            row(s)
                            Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 18)
                        }
                    }
                    .padding(.bottom, 24)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { model.reloadRecentOpens() }
    }

    private func row(_ s: TrackedSendSummary) -> some View {
        Button { open(s.threadId) } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(Self.who(s.recipients)).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                    Spacer(minLength: 6)
                    Text(Self.when(s.at)).font(.system(size: 11.5)).foregroundStyle(Theme.secondary)
                }
                Text(s.subject.isEmpty ? "(no subject)" : s.subject).font(.system(size: 12.5)).foregroundStyle(Theme.secondary).lineLimit(1)
                HStack(spacing: 6) {
                    Circle().fill(s.opens > 0 ? Theme.good : Theme.tertiary).frame(width: 6, height: 6)
                    Text(OpenTime.count(s.opens)).font(.system(size: 12)).foregroundStyle(s.opens > 0 ? Theme.good : Theme.secondary)
                }
                .padding(.top, 1)
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open the conversation")
    }

    /// "Dana Whitlock", "Dana Whitlock and 2 others", or the address when there is no name.
    static func who(_ people: [EmailAddress]) -> String {
        guard let first = people.first else { return "No recipients" }
        let name = first.name.flatMap { $0.isEmpty ? nil : $0 } ?? first.email
        switch people.count {
        case 1: return name
        case 2: return "\(name) and 1 other"
        default: return "\(name) and \(people.count - 1) others"
        }
    }

    /// "9:12 AM" today, "Yesterday", else "Dec 4".
    static func when(_ d: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) { return d.formatted(date: .omitted, time: .shortened) }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: y) { return "Yesterday" }
        return d.formatted(.dateTime.month(.abbreviated).day())
    }
}
