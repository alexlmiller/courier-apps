import MailCore
import SwiftUI

/// The card over an invitation email (MacDayPanel artboard): the stored event with that UID, what it overlaps, who is
/// invited, and Yes, Maybe, No. It reads the local store only.
struct InvitationCard: View {
    let invitation: Invitation
    let model: AccountModel
    var onOpenCalendar: ((CalendarItem) -> Void)? = nil
    @State private var scope: EventScope = .all

    var body: some View {
        if let item = invitation.item {
            HStack(alignment: .top, spacing: 14) {
                Button { onOpenCalendar?(item) } label: {
                    dayTile(item.start)
                }
                .buttonStyle(.plain)
                .disabled(onOpenCalendar == nil)
                .help(onOpenCalendar != nil ? "Open in Calendar" : "")
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.shownTitle).scaledFont(15, weight: .semibold).foregroundStyle(Theme.ink)
                        Spacer(minLength: 4)
                        if let join = item.joinURL, !item.cancelled, invitation.method != "CANCEL" {
                            Button { MeetingLink.open(join) } label: {
                                Label("Join", systemImage: "video.fill")
                                    .scaledFont(12, weight: .semibold)
                            }
                            .buttonStyle(PrimaryButtonStyle())
                            .controlSize(.small)
                            .help(join.host() ?? "Join meeting")
                        }
                    }
                    Button { onOpenCalendar?(item) } label: {
                        Text(Self.when(item) + (item.location.map { " · \($0)" } ?? "") + (invitation.from.map { " · from \($0)" } ?? ""))
                            .scaledFont(13).foregroundStyle(onOpenCalendar != nil ? Theme.accent : Theme.ink).lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)
                    .disabled(onOpenCalendar == nil)
                    if item.cancelled || invitation.method == "CANCEL" {
                        Text("Canceled").scaledFont(13).foregroundStyle(Theme.danger)
                    } else if let c = invitation.conflicts.first {
                        Text("Overlaps \(c.summary), \(Self.times(c))" + (invitation.conflicts.count > 1 ? " and \(invitation.conflicts.count - 1) more" : ""))
                            .scaledFont(13).foregroundStyle(Theme.danger).lineLimit(1)
                    }
                    if !invitation.people.isEmpty {
                        Text(Self.people(invitation.people) + " · on your \(item.calendarName) calendar")
                            .scaledFont(13).foregroundStyle(Theme.secondary).lineLimit(2)
                    }
                    if invitation.answerable {
                        HStack(spacing: 6) {
                            answer("Yes", "ACCEPTED", key: "⌥Y", item)
                            answer("Maybe", "TENTATIVE", key: "⌥M", item)
                            answer("No", "DECLINED", key: "⌥N", item)
                            if !item.recurrenceId.isEmpty {
                                Menu {
                                    Button("This event") { scope = .this }
                                    Button("This & following") { scope = .following }
                                    Button("All events") { scope = .all }
                                } label: {
                                    HStack(spacing: 3) {
                                        Text(scopeLabel)
                                        Image(systemName: "chevron.down").scaledFont(9)
                                    }
                                    .scaledFont(12).foregroundStyle(Theme.secondary)
                                    .padding(.horizontal, 8).frame(minHeight: Self.answerHeight)
                                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.edge))
                                }
                                .buttonStyle(.plain)
                                .help("Applies to recurring series scope")
                            }
                        }
                        .padding(.top, 8)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.edge, lineWidth: 1))
            .padding(.vertical, 6)
        }
    }

    private var scopeLabel: String {
        switch scope {
        case .this: "This event"
        case .following: "Following"
        case .all: "All events"
        }
    }

    private func dayTile(_ d: Date) -> some View {
        VStack(spacing: 0) {
            Text(d.formatted(.dateTime.weekday(.abbreviated)).uppercased()).font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.alarm)
            Text(d.formatted(.dateTime.day())).font(.system(size: 22, weight: .medium)).foregroundStyle(Theme.ink)
        }
        .frame(width: 52, height: 46)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 8))
    }

    #if os(iOS)
    private static let answerHeight: CGFloat = 44
    #else
    private static let answerHeight: CGFloat = 28
    #endif

    private func answer(_ title: String, _ partstat: String, key: String, _ item: CalendarItem) -> some View {
        let on = invitation.myAnswer == partstat
        let effectiveScope: EventScope = item.recurrenceId.isEmpty ? .all : scope
        return Button { Task { await model.respond(item, scope: effectiveScope, partstat: partstat) } } label: {
            HStack(spacing: 6) {
                Text(title).scaledFont(13, weight: .medium)
                #if os(macOS)
                Text(key).scaledFont(10.5).padding(.horizontal, 4).padding(.vertical, 1)
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(on ? Theme.onPrimary.opacity(0.35) : Theme.edge))
                #endif
            }
            .foregroundStyle(on ? Theme.onPrimary : Theme.ink)
            .padding(.horizontal, 10).padding(.vertical, 4).frame(minHeight: Self.answerHeight)
            .background(on ? Theme.primary : Theme.ground, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? .clear : Theme.edge))
        }
        .buttonStyle(.plain)
    }

    /// "Today · 2:00 – 3:00 PM", "Thu, Dec 10 · all day".
    static func when(_ i: CalendarItem, now: Date = Date()) -> String {
        let cal = Calendar.current
        let day = cal.isDateInToday(i.start) ? "Today" : cal.isDateInTomorrow(i.start) ? "Tomorrow"
            : i.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        return i.allDay ? "\(day) · all day" : "\(day) · \(times(i))"
    }

    static func times(_ i: CalendarItem) -> String {
        let f = DateIntervalFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f.string(from: i.start, to: i.end)
    }

    /// "Priya Raman, you, Dana Whitlock", the organizer first; long lists end "and 4 more".
    static func people(_ list: [String?]) -> String {
        let names = list.map { $0 ?? "you" }
        return names.count > 4 ? names.prefix(3).joined(separator: ", ") + " and \(names.count - 3) more" : names.joined(separator: ", ")
    }
}
