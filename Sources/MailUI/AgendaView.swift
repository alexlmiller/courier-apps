import MailCore
import SwiftUI

/// The day panel on the Mac (`G B`) and the agenda screen on the iPhone (design.md "What it shows" under
/// Calendar): the next 14 days from the local store, today first with a now line. Join opens a meeting link
/// (launching Zoom or Google Meet directly when installed) on a click; nothing else leaves the device.
public struct AgendaView: View {
    let model: AccountModel

    public init(model: AccountModel) { self.model = model }

    public var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            // One event on several calendars shows once (CalendarGrid.merge), respecting hidden calendars.
            let items = CalendarGrid.merge(model.agenda, calendars: model.calendars, hidden: model.hiddenCalendars).map(\.item)
            let all = Self.days(items, now: context.date)
            let days = model.agendaFocus.map { f in all.filter { $0.day >= Calendar.current.startOfDay(for: f) } } ?? all
            List {
                if days.isEmpty {
                    Text(model.hasCalendar ? "Nothing in the next two weeks." : "No calendar on this server yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(days, id: \.day) { d in
                    Section(Self.title(d.day, now: context.date)) {
                        ForEach(d.items) { item in
                            if Calendar.current.isDate(d.day, inSameDayAs: context.date), let i = d.nowIndex, i == d.items.firstIndex(of: item) {
                                NowLine(time: context.date)
                            }
                            row(item, now: context.date)
                        }
                        if Calendar.current.isDate(d.day, inSameDayAs: context.date), d.nowIndex == nil, !d.items.isEmpty {
                            NowLine(time: context.date)
                        }
                    }
                }
            }
            #if os(macOS)
            .listStyle(.sidebar)
            #else
            .listStyle(.insetGrouped)
            #endif
        }
        .onAppear { model.reloadAgenda() }
    }

    private func row(_ item: CalendarItem, now: Date) -> some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2).fill(Self.color(item.color)).frame(width: 4)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.shownTitle)
                    .fontWeight(.medium)
                    .strikethrough(item.cancelled || item.declined)
                    .foregroundStyle(item.cancelled || item.declined || item.end < now ? .secondary : .primary)
                    .lineLimit(2)
                Text(Self.timeText(item)).font(.caption).foregroundStyle(.secondary)
                if let place = item.location, !place.isEmpty, item.joinURL?.absoluteString != place {
                    Text(place).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if item.myPartstat == "NEEDS-ACTION" { Text("Not answered").font(.caption).foregroundStyle(Theme.warning) }
            }
            Spacer(minLength: 4)
            if let join = item.joinURL, !item.cancelled, item.end > now, item.start.timeIntervalSince(now) < 15 * 60 {
                Button("Join") { MeetingLink.open(join) }
                    .buttonStyle(PrimaryButtonStyle())
                    .controlSize(.small)
                    .help(join.host() ?? "")
            } else if let service = item.joinURL.flatMap(MeetingLink.kind), !item.cancelled, !item.declined {
                MeetingServiceBadge(service: service, size: 14)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    struct Day { var day: Date; var items: [CalendarItem]; var nowIndex: Int? }

    /// Items grouped by local day. A multi-day item shows on each day it covers; all-day items first.
    static func days(_ items: [CalendarItem], now: Date) -> [Day] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        var out: [Date: [CalendarItem]] = [:]
        // The agenda shows 14 days: an event that runs for years (an invite is untrusted) stops at its end.
        let windowEnd = cal.date(byAdding: .day, value: 13, to: today)!
        for item in items {
            // The last day it covers: an item ending at midnight does not show on the next day.
            let lastDay = min(cal.startOfDay(for: item.end > item.start ? item.end.addingTimeInterval(-1) : item.start), windowEnd)
            var day = max(cal.startOfDay(for: item.start), today)
            while day <= lastDay {
                out[day, default: []].append(item)
                day = cal.date(byAdding: .day, value: 1, to: day)!
            }
        }
        return out.keys.sorted().map { d in
            let list = out[d]!.sorted { ($0.allDay ? 0 : 1, $0.start) < ($1.allDay ? 0 : 1, $1.start) }
            let nowIndex = list.firstIndex { !$0.allDay && $0.start > now }
            return Day(day: d, items: list, nowIndex: nowIndex)
        }
    }

    static func title(_ day: Date, now: Date) -> String {
        let cal = Calendar.current
        if cal.isDate(day, inSameDayAs: now) { return "Today" }
        if let t = cal.date(byAdding: .day, value: 1, to: now), cal.isDate(day, inSameDayAs: t) { return "Tomorrow" }
        return day.formatted(.dateTime.weekday(.wide).month().day())
    }

    static func timeText(_ item: CalendarItem) -> String {
        if item.allDay { return "All day" }
        return "\(item.start.formatted(date: .omitted, time: .shortened)) – \(item.end.formatted(date: .omitted, time: .shortened))"
    }

    /// `#RRGGBB` or `#RRGGBBAA` from the calendar, or the accent color.
    nonisolated public static func color(_ hex: String?) -> Color {
        let v = CalendarText.rgb(hex)
        return Swatch(v, v).color
    }
}

struct NowLine: View {
    let time: Date
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Theme.alarm).frame(width: 7, height: 7)
            Rectangle().fill(Theme.alarm).frame(height: 1)
            Text(time.formatted(date: .omitted, time: .shortened)).font(.caption2).foregroundStyle(Theme.danger)
        }
        .accessibilityLabel("Now")
    }
}
