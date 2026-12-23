import AppKit
import MailCore
import MailUI
import SwiftUI

/// The day panel beside the mail (`G B`, mockup `MacDayPanel`): one day as a timeline from the local store, today first,
/// `‹` `›` within the agenda's 14 days. Quick add over the mail (`B`, `⇧B`) moves it to the event's day and draws the
/// event there. A click on an event opens it in the full calendar.
struct DayPanel: View {
    @Bindable var model: AccountModel
    let screen: CalendarScreen
    let open: (CalendarItem) -> Void
    /// The quarter hours being dragged on empty time, start and end, before quick add opens for them.
    @State private var drawing: (from: Int, to: Int)?

    static let hourHeight: CGFloat = 44
    static let rail: CGFloat = 46

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { tl in
            let now = tl.date, cal = Calendar.current
            let ghost = screen.quickAddEvent.flatMap { $0.allDay ? nil : $0 }
            let day = cal.startOfDay(for: ghost?.start ?? model.agendaFocus ?? now)
            let items = CalendarGrid.merge(model.agenda, calendars: model.calendars, hidden: screen.hidden)
            let layout = CalendarGrid.layout(items, days: [day], calendar: cal, order: model.calendars.map(\.href))
            VStack(spacing: 0) {
                header(day, now: now)
                if !layout.banners.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(layout.banners) { b in
                            Text(b.item.item.shownTitle).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                .foregroundStyle(CalendarText.ink(b.item.item.color))
                                .padding(.horizontal, 7).frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 4).fill(CalendarText.fill(b.item.item.color)))
                                .onTapGesture { open(b.item.item) }
                        }
                    }
                    .padding(.horizontal, 12).padding(.bottom, 6)
                }
                Rectangle().fill(Theme.hairline).frame(height: 1)
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        timeline(day, layout: layout, ghost: ghost, now: now)
                    }
                    .onAppear { scroll(proxy, day, ghost: ghost, now: now) }
                    .onChange(of: day) { scroll(proxy, day, ghost: ghost, now: Date()) }
                    .onChange(of: ghost?.start) { scroll(proxy, day, ghost: ghost, now: Date()) }
                }
            }
        }
        .onAppear { model.reloadAgenda() }
    }

    private func header(_ day: Date, now: Date) -> some View {
        let cal = Calendar.current, today = cal.startOfDay(for: now)
        let offset = cal.dateComponents([.day], from: today, to: day).day ?? 0
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button { model.agendaFocus = nil } label: {
                Text(cal.isDate(day, inSameDayAs: now) ? "Today" : day.formatted(.dateTime.weekday(.wide)))
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ink)
            }
            .buttonStyle(.plain)
            .help("Today").accessibilityLabel(spokenLabel("Today"))
            Text(day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                .font(.system(size: 12)).foregroundStyle(Theme.secondary)
            Spacer()
            Button { model.agendaFocus = cal.date(byAdding: .day, value: -1, to: day) } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.plain).disabled(offset <= 0).accessibilityLabel("Previous Day")
            Button { model.agendaFocus = cal.date(byAdding: .day, value: 1, to: day) } label: { Image(systemName: "chevron.right") }
                .buttonStyle(.plain).disabled(offset >= 13).accessibilityLabel("Next Day")
        }
        .foregroundStyle(Theme.secondary)
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 8)
    }

    private func timeline(_ day: Date, layout: CalendarGrid.Layout, ghost: EventFields?, now: Date) -> some View {
        let hh = Self.hourHeight, cal = Calendar.current
        let off = CalendarGrid.offHours([day], calendar: cal, settings: model.calendarSettings).first ?? []
        return HStack(alignment: .top, spacing: 0) {
            HourRail(hourHeight: hh, now: cal.isDate(day, inSameDayAs: now) ? now : nil).frame(width: Self.rail)
            GeometryReader { geo in
                let col = geo.size.width - 8
                ZStack(alignment: .topLeading) {
                    Canvas { ctx, size in
                        for r in off {
                            ctx.fill(Path(CGRect(x: 0, y: 8 + CGFloat(r.lowerBound) * hh, width: size.width, height: CGFloat(r.upperBound - r.lowerBound) * hh)),
                                     with: .color(CalendarStyle.off))
                        }
                        for h in 0...24 {
                            ctx.fill(Path(CGRect(x: 0, y: 8 + CGFloat(h) * hh, width: size.width, height: 1)), with: .color(Theme.hairline))
                        }
                    }
                    .contentShape(Rectangle())
                    // A drag on empty time: quick add over the mail for that range, the title typed after it.
                    .gesture(DragGesture(minimumDistance: 6).onChanged { g in
                        guard screen.model.calendars.contains(where: { !$0.readOnly }) else { return }
                        let a = Self.quarter(g.startLocation.y), b = Self.quarter(g.location.y)
                        drawing = (min(a, b), max(a, b) + 1)
                    }.onEnded { _ in
                        defer { drawing = nil }
                        guard let d = drawing, let start = cal.date(byAdding: .minute, value: d.from * 15, to: day),
                              let end = cal.date(byAdding: .minute, value: d.to * 15, to: day) else { return }
                        screen.openQuickAdd(start: start, end: end)
                    })
                    ForEach(layout.blocks) { b in
                        let w = col / CGFloat(b.columns)
                        block(b.item.item, height: CGFloat(b.bottom - b.top) * hh, now: now)
                            .frame(width: max(w - 3, 8), height: max(CGFloat(b.bottom - b.top) * hh - 2, 10))
                            .offset(x: CGFloat(b.column) * w + 2, y: 8 + CGFloat(b.top) * hh + 1)
                    }
                    if let d = drawing {
                        ghostBlock("New event", top: Double(d.from) / 4, bottom: Double(d.to) / 4, col: col, hh: hh)
                    } else if let g = ghost, cal.isDate(g.start, inSameDayAs: day) {
                        let top = CalendarGrid.clockHours(g.start, on: day, calendar: cal)
                        let bottom = max(top + CalendarGrid.minHours, top + g.end.timeIntervalSince(g.start) / 3600)
                        ghostBlock(g.summary.isEmpty ? "New event" : g.summary, top: top, bottom: bottom, col: col, hh: hh)
                    }
                    if cal.isDate(day, inSameDayAs: now) {
                        let y = 8 + CGFloat(CalendarGrid.clockHours(now, on: now, calendar: cal)) * hh
                        Rectangle().fill(Theme.alarm).frame(width: geo.size.width, height: 1.5).offset(y: y - 0.75).allowsHitTesting(false)
                        Circle().fill(Theme.alarm).frame(width: 8, height: 8).offset(x: -4, y: y - 4).allowsHitTesting(false)
                    }
                }
            }
        }
        .frame(height: hh * 24 + 16)
    }

    /// The quarter hour under a y in the timeline.
    static func quarter(_ y: CGFloat) -> Int { min(max(Int(((y - 8) / hourHeight * 4).rounded(.down)), 0), 95) }

    /// The event being drawn, or the one quick add would make.
    private func ghostBlock(_ title: String, top: Double, bottom: Double, col: CGFloat, hh: CGFloat) -> some View {
        Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.onAccent)
            .padding(.horizontal, 6).padding(.vertical, 4)
            .frame(width: col - 3, height: max(CGFloat(bottom - top) * hh - 2, 14), alignment: .topLeading)
            .background(Theme.accent, in: RoundedRectangle(cornerRadius: 5))
            .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
            .offset(x: 2, y: 8 + CGFloat(top) * hh + 1)
            .allowsHitTesting(false)
    }

    private func block(_ i: CalendarItem, height: CGFloat, now: Date) -> some View {
        let color = CalendarStyle.color(i.color), crossed = i.cancelled || i.declined
        let pending = i.myPartstat == "NEEDS-ACTION"
        return HStack(alignment: .top, spacing: 4) {
            VStack(alignment: .leading, spacing: 1) {
                Text(i.shownTitle).font(.system(size: 12, weight: .semibold))
                    .strikethrough(crossed).lineLimit(height >= 40 ? 2 : 1)
                if height >= 34 { Text(CalendarStyle.line(i)).font(.system(size: 10.5)).lineLimit(1).opacity(0.85) }
            }
            Spacer(minLength: 0)
            if pending, height >= 20 {
                Text("RSVP").font(.system(size: 9.5, weight: .semibold)).padding(.horizontal, 4).padding(.vertical, 1)
                    .overlay(Capsule().strokeBorder(color))
            } else if let join = i.joinURL, !i.cancelled, i.end > now, i.start.timeIntervalSince(now) < 15 * 60 {
                Button("Join") { MeetingLink.open(join) }.buttonStyle(.borderedProminent).tint(Theme.accent).controlSize(.mini)
            } else if let service = i.joinURL.flatMap(MeetingLink.kind), !crossed, height >= 18 {
                MeetingServiceBadge(service: service, size: height >= 28 ? 14 : 11)
                    .padding(.top, height >= 28 ? 1 : 0)
            }
        }
        .foregroundStyle(crossed ? Theme.secondary : CalendarText.ink(i.color))
        .padding(.horizontal, 6).padding(.vertical, height >= 24 ? 4 : 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: 5).fill(crossed ? Theme.fill : pending ? Theme.ground : CalendarText.fill(i.color))
        }
        .overlay {
            if pending, !crossed { RoundedRectangle(cornerRadius: 5).strokeBorder(color, style: StrokeStyle(lineWidth: 1.2, dash: [4, 3])) }
        }
        .opacity(i.end <= now ? 0.55 : 1)
        .contentShape(Rectangle())
        .onTapGesture { open(i) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(i.shownTitle), \(i.start.formatted(date: .omitted, time: .shortened))")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open(i) }
    }

    /// An hour before now on today, the event being added, else the start of work.
    private func scroll(_ proxy: ScrollViewProxy, _ day: Date, ghost: EventFields?, now: Date) {
        let h: Double
        if let g = ghost, Calendar.current.isDate(g.start, inSameDayAs: day) { h = max(0, CalendarGrid.clockHours(g.start, on: day) - 1.5) }
        else { h = CalendarGrid.openingHour([day], now: now, settings: model.calendarSettings) }
        proxy.scrollTo(HourRail.anchor(Int(h.rounded(.down))), anchor: .top)
    }
}
