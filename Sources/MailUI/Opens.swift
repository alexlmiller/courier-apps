import MailCore
import SwiftUI

/// How opens read (mail-refresh.md "Read status and Recent opens").
public enum OpenTime {
    /// "just now", "36 min ago", "today", "yesterday", "Dec 4".
    public static func relative(_ date: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "just now" }
        if seconds < 3_600 { return "\(Int(seconds / 60)) min ago" }
        if cal.isDate(date, inSameDayAs: now) { return "today" }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(date, inSameDayAs: y) { return "yesterday" }
        return day.string(from: date)
    }

    /// "Today, 9:02 AM", "Yesterday, 4:40 PM", "Dec 4, 4:12 PM".
    public static func detail(_ date: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if cal.isDate(date, inSameDayAs: now) { return "Today, \(time)" }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(date, inSameDayAs: y) { return "Yesterday, \(time)" }
        return "\(day.string(from: date)), \(time)"
    }

    /// "Opened by Dana yesterday", or "Opened yesterday" for a group message.
    public static func line(_ status: ReadStatus, now: Date = Date()) -> String {
        guard let last = status.opens.first else { return "" }
        let who = status.opener.map { " by " + ComposerSession.firstName($0) } ?? ""
        return "Opened\(who) \(relative(last.at, now: now))"
    }

    /// "Opened 2 times", "Opened once" or "Unopened".
    public static func count(_ n: Int) -> String {
        switch n {
        case 0: "Unopened"
        case 1: "Opened once"
        default: "Opened \(n) times"
        }
    }

    /// "Phone", "Tablet" or "Computer", or nil when the server couldn't tell.
    public static func device(_ device: String?) -> String? {
        switch device {
        case "phone": "Phone"
        case "tablet": "Tablet"
        case "desktop": "Computer"
        default: nil
        }
    }

    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMd")
        return f
    }()
}

/// Superhuman's read mark: two checks, drawn beside a sent message's date once it was opened.
struct DoubleCheck: View {
    var size: CGFloat = 11

    var body: some View {
        ZStack {
            Image(systemName: "checkmark").offset(x: -size * 0.28)
            Image(systemName: "checkmark").offset(x: size * 0.28)
        }
        .font(.system(size: size, weight: .semibold))
        .frame(width: size * 1.6)
        .foregroundStyle(Theme.secondary)
        .accessibilityLabel("Opened")
    }
}

/// Under a sent, tracked message (design.md "Layout", R4MacMessageOpens): one quiet line, "Opened 2 times" or
/// "Unopened". A click or tap expands it to each open with its time and device, and Remind Me If No Reply.
struct OpenedLine: View {
    #if os(iOS)
    static let lineHeight: CGFloat = 44
    #else
    static let lineHeight: CGFloat = 28
    #endif

    let status: ReadStatus?
    var remind: ((ReminderTime) -> Void)? = nil
    @State private var expanded = false

    private var count: Int { status?.opens.count ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.snappy(duration: 0.18)) { expanded.toggle() } } label: {
                HStack(spacing: 7) {
                    Circle().fill(count > 0 ? Theme.good : Theme.tertiary).frame(width: 6, height: 6)
                    Text(OpenTime.count(count)).scaledFont(12.5).foregroundStyle(Theme.secondary)
                    Image(systemName: "chevron.down").scaledFont(9, weight: .semibold).foregroundStyle(Theme.tertiary)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .frame(minHeight: Self.lineHeight).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OpenTime.count(count))
            .accessibilityHint(expanded ? "Hides the opens" : "Shows each open")
            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    if let opener = status?.opener, count > 0 {
                        Text("By \(opener.displayName)").scaledFont(12.5, weight: .medium).foregroundStyle(Theme.ink)
                    }
                    ForEach(Array((status?.opens ?? []).enumerated()), id: \.offset) { _, open in
                        HStack(spacing: 14) {
                            Text(OpenTime.detail(open.at)).scaledFont(12.5).foregroundStyle(Theme.ink)
                            if let device = OpenTime.device(open.device) {
                                Text(device).scaledFont(12.5).foregroundStyle(Theme.secondary)
                            }
                        }
                    }
                    if count == 0 { Text("Not opened yet.").scaledFont(12.5).foregroundStyle(Theme.secondary) }
                    if let remind {
                        Menu {
                            ForEach(ReminderTime.allCases, id: \.self) { t in
                                Button(t.title.prefix(1).uppercased() + t.title.dropFirst()) { remind(t) }
                            }
                        } label: {
                            Label("Remind Me If No Reply", systemImage: "bell").scaledFont(12.5, weight: .medium)
                                .foregroundStyle(Theme.ink)
                        }
                        .menuStyle(.button).buttonStyle(.plain).fixedSize()
                        .padding(.top, 2)
                    }
                }
                .padding(.leading, 13)
                .transition(.opacity)
            }
        }
        .padding(.top, 6)
    }
}

/// Recent opens, newest first: who opened which conversation and when. A line opens its conversation.
public struct RecentOpensView: View {
    let model: AccountModel
    let close: () -> Void

    public init(model: AccountModel, close: @escaping () -> Void) {
        self.model = model
        self.close = close
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Recent opens").scaledFont(Self.title, weight: .semibold)
                Spacer()
                #if os(macOS)
                PanelClose(action: close)
                #else
                Button("Done", action: close).fontWeight(.semibold).foregroundStyle(Theme.ink)
                #endif
            }
            .padding(.horizontal, Self.inset).padding(.top, Self.top).padding(.bottom, 12)
            if model.recentOpens.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No tracked opens yet").scaledFont(Self.name, weight: .semibold).foregroundStyle(Theme.ink)
                    Text("Opens appear here when recipients view messages sent with tracking on.")
                        .scaledFont(Self.detail).foregroundStyle(Theme.secondary)
                }
                .padding(.horizontal, Self.inset).padding(.top, 12)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Self.gap) {
                        ForEach(model.recentOpens) { o in
                            Button {
                                model.openThread(o.threadId)
                                close()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(Text(o.opener?.displayName ?? "Someone").fontWeight(.semibold)) opened")
                                        .scaledFont(Self.name).foregroundStyle(Theme.ink).lineLimit(1)
                                    Text("\(o.subject.isEmpty ? "(no subject)" : o.subject) · \(OpenTime.relative(o.at))")
                                        .scaledFont(Self.detail).foregroundStyle(Theme.secondary).lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, Self.inset).padding(.bottom, 20)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.ground)
        .onAppear { model.reloadRecentOpens() }
    }

    #if os(macOS)
    static let title: CGFloat = 14.5, name: CGFloat = 13, detail: CGFloat = 12, gap: CGFloat = 14, inset: CGFloat = 18, top: CGFloat = 20
    #else
    static let title: CGFloat = 20, name: CGFloat = 16, detail: CGFloat = 14, gap: CGFloat = 18, inset: CGFloat = 20, top: CGFloat = 18
    #endif
}

/// The panel's close button (Mac).
struct PanelClose: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").scaledFont(12, weight: .medium).foregroundStyle(Theme.secondary)
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .help("Close")
    }
}

/// When Remind Me If No Reply brings a thread back: 9 AM on a later day.
/// Snooze's presets (`H`), numbered 1 to 4 in the picker. Later Today shows only before 6 PM, This Weekend only on
/// a weekday.
public enum SnoozeTime: String, CaseIterable, Sendable {
    case laterToday, tomorrow, weekend, nextWeek

    public var title: String {
        switch self {
        case .laterToday: "Later Today"
        case .tomorrow: "Tomorrow"
        case .weekend: "This Weekend"
        case .nextWeek: "Next Week"
        }
    }

    public static func shown(now: Date = Date(), calendar: Calendar = .current) -> [SnoozeTime] {
        allCases.filter { $0.date(after: now, calendar: calendar) != nil }
    }

    /// Later today is three hours on, on the hour; the rest are 8 AM.
    public func date(after now: Date, calendar: Calendar = .current) -> Date? {
        let today = calendar.startOfDay(for: now)
        func at8(_ days: Int) -> Date? {
            calendar.date(byAdding: .day, value: days, to: today).flatMap { calendar.date(bySettingHour: 8, minute: 0, second: 0, of: $0) }
        }
        let weekday = calendar.component(.weekday, from: now)   // 1 Sunday … 7 Saturday
        switch self {
        case .laterToday:
            guard calendar.component(.hour, from: now) < 18, let hour = calendar.dateInterval(of: .hour, for: now)?.start else { return nil }
            return calendar.date(byAdding: .hour, value: 3, to: hour)
        case .tomorrow: return at8(1)
        case .weekend: return weekday == 1 || weekday == 7 ? nil : at8(7 - weekday)
        case .nextWeek: return at8((9 - weekday - 1) % 7 + 1)
        }
    }
}

public enum ReminderTime: String, CaseIterable, Sendable {
    case tomorrow, threeDays, nextWeek

    public var title: String {
        switch self {
        case .tomorrow: "Tomorrow"
        case .threeDays: "in 3 Days"
        case .nextWeek: "in a Week"
        }
    }

    public func date(after now: Date, calendar: Calendar = .current) -> Date {
        let days = switch self { case .tomorrow: 1; case .threeDays: 3; case .nextWeek: 7 }
        let day = calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: now))!
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day)!
    }
}
