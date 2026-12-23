import AppKit
import MailCore
import MailUI
import SwiftUI

/// The full calendar (`G C`, MacWeek artboard): a sidebar with the month and the calendars, a header with the range and
/// the views, and the grid of days, the month, or the schedule. Reads only the local store (`AccountModel.calendarItems`).
struct CalendarView: View {
    @Bindable var screen: CalendarScreen

    var body: some View {
        HStack(spacing: 0) {
            if screen.sidebar {
                CalendarSidebar(screen: screen)
                    .frame(width: CalendarSidebar.width)
                    .background(Theme.fill.opacity(0.55))
                    .transition(.move(edge: .leading))
                Rectangle().fill(Theme.hairline).frame(width: 1)
            }
            VStack(spacing: 0) {
                CalendarHeader(screen: screen)
                switch screen.mode {
                case .day, .week: WeekGrid(screen: screen)
                case .month: MonthGrid(screen: screen)
                case .schedule: ScheduleList(screen: screen)
                }
            }
            .overlayPreferenceValue(DetailsAnchorKey.self) { anchor in
                GeometryReader { geo in
                    if let anchor, let id = screen.detailsFor, let item = screen.model.calendarItems.first(where: { $0.id == id }) {
                        let r = geo[anchor], w: CGFloat = 340
                        let x = r.maxX + 10 + w <= geo.size.width ? r.maxX + 10 : max(r.minX - 10 - w, 8)
                        EventDetailsCard(screen: screen, item: item)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxHeight: geo.size.height - 24, alignment: .top)
                            .offset(x: x, y: max(12, min(r.minY - 20, max(12, geo.size.height - 420))))
                            .transition(.opacity)
                    }
                }
            }
            .overlay(alignment: .bottom) { UndoToast(model: screen.model).padding(.bottom, 84) }
        }
        .overlay {
            if screen.editor != nil || screen.ask != nil {
                Theme.scrim.opacity(0.12).ignoresSafeArea()
                    .onTapGesture { if screen.ask != nil { screen.cancelAsk() } else { screen.escapeEditor() } }
            }
        }
        .overlay(alignment: .top) {
            if screen.quickAdd != nil { QuickAddPanel(screen: screen).padding(.top, 96).transition(.opacity) }
        }
        .overlay {
            if screen.editor != nil { EventEditorCard(screen: screen) }
            if screen.ask != nil { CalendarAskCard(screen: screen) }
        }
        .animation(.snappy(duration: 0.18), value: screen.model.calendarToast)
        .animation(.snappy(duration: 0.15), value: screen.detailsFor)
        .animation(.snappy(duration: 0.2), value: screen.sidebar)
        .background(Theme.ground)
        .calendarFileDropTarget()
        .onAppear { screen.load() }
        .onChange(of: screen.model.calendars) { screen.load() }
    }
}

// MARK: - Colors and text

enum CalendarStyle {
    static func color(_ hex: String?) -> Color { AgendaView.color(hex) }
    /// A block's dark text in its calendar's color.
    /// Shaded hours outside work, and weekends.
    static var off: Color { Theme.offHours }

    /// "10", "12:30", "1" by a 12-hour clock without AM or PM, as the blocks write times.
    static func short(_ d: Date, _ cal: Calendar = .current) -> String { CalendarText.short(d, cal) }

    /// "10 – 11", "12:30 – 1:30"; with the place after a dot.
    static func line(_ i: CalendarItem) -> String {
        let time = "\(short(i.start)) – \(short(i.end))"
        guard let p = i.location, !p.isEmpty, !p.hasPrefix("http") else { return time }
        return time + " · " + p
    }

    /// "9 AM", "Noon", "1 PM".
    static func hour(_ h: Int) -> String { CalendarText.hour(h) }
}

/// A key shown on a button, like the mockups' `T` and `C`.
struct KeyCap: View {
    let key: String
    var body: some View {
        Text(key).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.secondary)
            .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16)
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Theme.chipEdge))
    }
}

// MARK: - Header

/// A small spinner beside a header's title while a refresh the user asked for (⇧⌘R) runs. Routine syncs show nothing.
struct RefreshMark: View {
    let model: AccountModel

    var body: some View {
        ZStack {
            if model.refreshing {
                ProgressView().controlSize(.mini).transition(.opacity)
            }
        }
        .frame(width: 14, height: 14)
        .animation(.easeOut(duration: 0.15), value: model.refreshing)
        .accessibilityLabel(model.refreshing ? "Refreshing" : "")
    }
}

/// The calendar in the mail's frame (design.md "Layout", R3MacCalendar): the range with Previous, Next and Today at the
/// left, Day, Week and Month as tabs at the right, as roomy as the split tabs, over a hairline. New events come from
/// `C` or the capsule's Compose.
struct CalendarHeader: View {
    let screen: CalendarScreen

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Button { withAnimation(.snappy(duration: 0.2)) { screen.sidebar.toggle() } } label: {
                    Image(systemName: "sidebar.left").font(.system(size: 14)).foregroundStyle(Theme.secondary)
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(screen.sidebar ? "Hide the Sidebar  ⌃⌘S" : "Show the Sidebar  ⌃⌘S")
                .accessibilityLabel(screen.sidebar ? "Hide the Sidebar" : "Show the Sidebar")
                Text(screen.title()).font(.system(size: 20, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                    .fixedSize()
                HStack(spacing: 2) {
                    Button { screen.step(-1) } label: { Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold)).frame(width: 26, height: 26).contentShape(Rectangle()) }
                        .buttonStyle(.plain).help("Previous  K").accessibilityLabel(spokenLabel("Previous  K"))
                    Button { screen.step(1) } label: { Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).frame(width: 26, height: 26).contentShape(Rectangle()) }
                        .buttonStyle(.plain).help("Next  J").accessibilityLabel(spokenLabel("Next  J"))
                }
                .foregroundStyle(Theme.ink)
                Button { screen.today() } label: {
                    Text("Today").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink)
                        .padding(.horizontal, 12).frame(height: 26).background(Theme.fill, in: Capsule())
                }
                .buttonStyle(.plain).help("Today  T").accessibilityLabel(spokenLabel("Today  T"))
                RefreshMark(model: screen.model)
                Spacer(minLength: 12)
                HStack(spacing: 24) {
                    ForEach(CalendarScreen.Mode.allCases, id: \.self) { m in
                        let on = screen.mode == m
                        Button { screen.show(m) } label: {
                            ZStack {
                                Text(m.rawValue).font(.system(size: 15, weight: .semibold)).hidden()
                                Text(m.rawValue).font(.system(size: 15, weight: on ? .semibold : .regular))
                                    .foregroundStyle(on ? Theme.ink : Theme.secondary)
                            }
                            .frame(height: 46)
                            .overlay(alignment: .bottom) { if on { Rectangle().fill(Theme.ink).frame(height: 2) } }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("\(m.rawValue)  ⌘\((CalendarScreen.Mode.allCases.firstIndex(of: m) ?? 0) + 1)")
                    }
                }
            }
            .padding(.leading, Metrics.gutter + 10).padding(.trailing, 38).padding(.top, 52)
            Rectangle().fill(Theme.hairline).frame(height: 1)
        }
    }
}

// MARK: - Sidebar

/// The calendar's left sidebar (R6MacCalendar), shown by default and remembered (`⌃⌘S` or the header's button): the
/// month, where a click or a drag picks the days shown, then the calendars by account with checkboxes that show or
/// hide them.
struct CalendarSidebar: View {
    let screen: CalendarScreen

    static let width: CGFloat = 252

    var body: some View {
        let model = screen.model
        let own = model.calendars.filter { !$0.readOnly }, subscribed = model.calendars.filter(\.readOnly)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                MiniMonthView(screen: screen)
                if !own.isEmpty { group(Self.accountName(model), own) }
                if !subscribed.isEmpty { group("Subscribed · read-only", subscribed) }
            }
            .padding(.horizontal, 14).padding(.top, 52).padding(.bottom, 14)
        }
        .scrollIndicators(.never)
    }

    /// The account's domain ("example.test" for mail.example.test), else its name.
    static func accountName(_ model: AccountModel) -> String {
        guard let host = model.record.sessionURL.host() else { return model.record.name }
        let parts = host.split(separator: ".")
        return parts.count > 2 ? parts.dropFirst().joined(separator: ".") : host
    }

    private func group(_ title: String, _ calendars: [CalendarInfo]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.secondary).padding(.bottom, 2)
            ForEach(calendars) { c in
                let shown = !screen.hidden.contains(c.href), color = CalendarStyle.color(c.color)
                Button { screen.toggle(c.href) } label: {
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(shown ? color : .clear)
                            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(shown ? color : Theme.chipEdge, lineWidth: 1.2))
                            .overlay { if shown { Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(CalendarText.onSolid(c.color)) } }
                            .frame(width: 13, height: 13)
                        Text(c.name).font(.system(size: 13)).foregroundStyle(Theme.ink).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(height: 22)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(c.name)
                .accessibilityValue(shown ? "Shown" : "Hidden")
            }
        }
    }
}

/// The sidebar's month: a click shows that day's week; a drag across days shows exactly those days, up to 14, the band
/// following the pointer (spec "Drag across the mini month").
struct MiniMonthView: View {
    let screen: CalendarScreen
    @State private var dragFrom: Date?
    @State private var dragBand: CalendarSpan?

    /// Seven columns across the sidebar, inside its 14 pt margins.
    static let cell: CGFloat = (CalendarSidebar.width - 28) / 7

    var body: some View {
        let cal = screen.calendar, rows = MiniMonth.rows(screen.month, cal), now = Date()
        let band = dragBand ?? (screen.mode == .month ? nil : screen.span)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(screen.month.formatted(.dateTime.month(.wide).year())).font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { screen.turnMonth(-1) } label: { Image(systemName: "chevron.left").frame(width: 18, height: 18) }
                    .buttonStyle(.plain).help("Previous month  ⌥↑").accessibilityLabel(spokenLabel("Previous month  ⌥↑"))
                Button { screen.turnMonth(1) } label: { Image(systemName: "chevron.right").frame(width: 18, height: 18) }
                    .buttonStyle(.plain).help("Next month  ⌥↓").accessibilityLabel(spokenLabel("Next month  ⌥↓"))
            }
            .foregroundStyle(Theme.ink)
            .padding(.leading, 4)
            HStack(spacing: 0) {
                ForEach(Array(MiniMonth.weekdays(cal).enumerated()), id: \.offset) { _, d in
                    Text(d).font(.system(size: 10.5)).foregroundStyle(Theme.secondary).frame(width: Self.cell)
                }
            }
            VStack(spacing: 0) {
                ForEach(rows, id: \.first) { row in
                    ZStack(alignment: .leading) {
                        // The days shown, as one band per row.
                        if let band, let a = row.firstIndex(where: { band.contains($0, cal) }), let b = row.lastIndex(where: { band.contains($0, cal) }) {
                            Capsule().fill(Theme.tabOn)
                                .frame(width: CGFloat(b - a + 1) * Self.cell, height: Self.cell - 3)
                                .offset(x: CGFloat(a) * Self.cell)
                        }
                        HStack(spacing: 0) {
                            ForEach(row, id: \.self) { day in
                                let today = cal.isDate(day, inSameDayAs: now)
                                let inMonth = cal.isDate(day, equalTo: screen.month, toGranularity: .month)
                                Text("\(cal.component(.day, from: day))")
                                    .font(.system(size: 11.5, weight: today ? .semibold : .regular))
                                    .monospacedDigit()
                                    .foregroundStyle(today ? Theme.ground : inMonth ? Theme.ink : Theme.tertiary)
                                    .frame(width: 20, height: 20)
                                    .background(today ? Circle().fill(Theme.ink) : nil)
                                    .frame(width: Self.cell, height: Self.cell)
                            }
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                guard let d = day(at: g.location, rows) else { return }
                if dragFrom == nil { dragFrom = day(at: g.startLocation, rows) ?? d }
                if let from = dragFrom, !cal.isDate(from, inSameDayAs: d) { dragBand = MiniMonth.span(from: from, to: d, cal) }
            }.onEnded { g in
                defer { dragFrom = nil; dragBand = nil }
                guard let from = dragFrom else { return }
                let to = day(at: g.location, rows) ?? from
                if cal.isDate(from, inSameDayAs: to) { screen.showWeek(from) } else { screen.showSpan(MiniMonth.span(from: from, to: to, cal)) }
            })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(screen.month.formatted(.dateTime.month(.wide).year()))
        }
    }

    private func day(at p: CGPoint, _ rows: [[Date]]) -> Date? {
        let r = Int(p.y / Self.cell), c = Int(p.x / Self.cell)
        guard rows.indices.contains(r), (0..<7).contains(c) else { return nil }
        return rows[r][c]
    }
}

// MARK: - The week grid

struct WeekGrid: View {
    let screen: CalendarScreen
    @State private var pinchBase: CGFloat?
    @State private var width: CGFloat = 0
    @State private var swipe: CGFloat = 0
    @State private var monitor: Any?

    static let rail: CGFloat = 56
    /// The rail's width: wider with a second time zone's hours beside the local ones.
    static func rail(_ screen: CalendarScreen) -> CGFloat { screen.secondZone == nil ? rail : rail + 44 }

    var body: some View {
        let cal = screen.calendar
        let days = screen.span.dayStarts(cal), items = screen.items
        let layout = CalendarGrid.layout(items, days: days, calendar: cal, order: screen.model.calendars.map(\.href))
        let next = CalendarGrid.next(in: items)?.id
        TimelineView(.periodic(from: .now, by: 30)) { tl in
            let now = tl.date
            VStack(spacing: 0) {
                DayHeaders(screen: screen, days: days, now: now)
                AllDayRow(screen: screen, days: days, layout: layout, now: now)
                Rectangle().fill(Theme.hairline).frame(height: 1)
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        HStack(alignment: .top, spacing: 0) {
                            if let zone = screen.secondZone {
                                ZoneRail(hourHeight: screen.hourHeight, zone: zone, day: days.first ?? now).frame(width: Self.rail(screen) - Self.rail)
                            }
                            HourRail(hourHeight: screen.hourHeight, now: days.contains { cal.isDate($0, inSameDayAs: now) } ? now : nil)
                                .frame(width: Self.rail)
                            DayColumns(screen: screen, days: days, layout: layout, now: now, next: next)
                        }
                        .frame(height: screen.hourHeight * 24 + 16)
                    }
                    .onAppear { scroll(proxy, days, now) }
                    .onChange(of: screen.scrollRequest) { scroll(proxy, days, Date()) }
                }
                .gesture(MagnifyGesture().onChanged { g in
                    let base = pinchBase ?? screen.hourHeight
                    pinchBase = base
                    screen.hourHeight = min(max(base * g.magnification, CalendarScreen.zoomRange.lowerBound), CalendarScreen.zoomRange.upperBound)
                }.onEnded { _ in pinchBase = nil })
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onAppear { installSwipe() }
        .onDisappear { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }

    /// Opens scrolled to now on today, else to the start of work (spec "Opens where it matters").
    private func scroll(_ proxy: ScrollViewProxy, _ days: [Date], _ now: Date) {
        let h = CalendarGrid.openingHour(days, now: now, calendar: screen.calendar, settings: screen.model.calendarSettings)
        proxy.scrollTo(HourRail.anchor(Int(h.rounded(.down))), anchor: .top)
    }

    /// A two-finger sideways swipe moves the days one at a time as the fingers travel a column's width (spec "Swipe to
    /// scroll days").
    private func installSwipe() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
            guard e.hasPreciseScrollingDeltas, abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY), MacWindow.active?.calendarOpen == true,
                  e.momentumPhase == [] else {
                if e.phase == .ended || e.phase == .cancelled { swipe = 0 }
                return e
            }
            let column = max((width - Self.rail(screen)) / CGFloat(max(screen.span.days, 1)), 40)
            swipe += e.scrollingDeltaX
            while abs(swipe) >= column {
                let n = swipe > 0 ? -1 : 1
                swipe -= CGFloat(-n) * column
                screen.moveDays(n)
            }
            if e.phase == .ended || e.phase == .cancelled { swipe = 0 }
            return nil
        }
    }
}

struct DayHeaders: View {
    let screen: CalendarScreen
    let days: [Date]
    let now: Date

    var body: some View {
        let cal = screen.calendar
        HStack(spacing: 0) {
            if let zone = screen.secondZone {
                Text(zone.abbreviation(for: days.first ?? now) ?? "").font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                    .frame(width: WeekGrid.rail(screen) - WeekGrid.rail - 4, alignment: .trailing).padding(.trailing, 4)
            }
            Text(TimeZone.current.abbreviation() ?? "").font(.system(size: 10)).foregroundStyle(Theme.secondary)
                .frame(width: WeekGrid.rail - 8, alignment: .trailing).padding(.trailing, 8)
            ForEach(days, id: \.self) { d in
                let today = cal.isDate(d, inSameDayAs: now)
                HStack(spacing: 5) {
                    Text(d.formatted(.dateTime.weekday(.abbreviated))).foregroundStyle(today ? Theme.ink : Theme.secondary)
                        .fontWeight(today ? .semibold : .regular)
                    Text("\(cal.component(.day, from: d))")
                        .fontWeight(.semibold)
                        .foregroundStyle(today ? Theme.ground : Theme.ink)
                        .padding(.horizontal, today ? 5 : 0)
                        .background(today ? Capsule().fill(Theme.ink).frame(height: 19) : nil)
                }
                .font(.system(size: 13))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 8)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { screen.showDay(d) }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(d.formatted(.dateTime.weekday(.wide).month(.wide).day()))
            }
        }
        .frame(height: 30)
    }
}

/// All-day events and ones of a day or more, in lanes; past three lanes a day says "+2", and a click shows them all.
struct AllDayRow: View {
    let screen: CalendarScreen
    let days: [Date]
    let layout: CalendarGrid.Layout
    let now: Date

    static let lane: CGFloat = 23

    var body: some View {
        let lanes = screen.allDayOpen ? layout.lanes : min(layout.lanes, CalendarGrid.shownLanes)
        let more = screen.allDayOpen ? [:] : layout.more
        let height = CGFloat(max(lanes, 1)) * Self.lane + (more.isEmpty ? 6 : Self.lane) + 4
        GeometryReader { geo in
            let rail = WeekGrid.rail(screen), col = (geo.size.width - rail) / CGFloat(max(days.count, 1))
            ZStack(alignment: .topLeading) {
                Text("all-day").font(.system(size: 10)).foregroundStyle(Theme.secondary)
                    .frame(width: rail - 8, alignment: .trailing).offset(y: 4)
                ForEach(layout.banners.filter { $0.lane < lanes }) { b in
                    BannerView(screen: screen, banner: b, now: now)
                        .frame(width: col * CGFloat(b.last - b.first + 1) - 4, height: Self.lane - 3)
                        .offset(x: rail + col * CGFloat(b.first) + 2, y: CGFloat(b.lane) * Self.lane + 2)
                }
                ForEach(more.sorted { $0.key < $1.key }, id: \.key) { day, n in
                    Button { screen.allDayOpen = true } label: {
                        Text("+\(n) more").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.secondary)
                    }
                    .buttonStyle(.plain)
                    .offset(x: rail + col * CGFloat(day) + 8, y: CGFloat(lanes) * Self.lane + 4)
                }
            }
        }
        .frame(height: height)
    }
}

struct BannerView: View {
    let screen: CalendarScreen
    let banner: CalendarGrid.Banner
    let now: Date

    var body: some View {
        let i = banner.item.item, color = CalendarStyle.color(i.color), on = screen.selected == i.id
        Text(i.shownTitle)
            .font(.system(size: 12, weight: .medium))
            .strikethrough(i.cancelled || i.declined)
            .foregroundStyle(i.cancelled || i.declined ? Theme.secondary : CalendarText.ink(i.color))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 4).fill(i.cancelled || i.declined ? Theme.fill : CalendarText.fill(i.color)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(on ? color : .clear, lineWidth: 1.5))
            .opacity(i.end <= now ? 0.55 : 1)
            .contentShape(Rectangle())
            .anchorPreference(key: DetailsAnchorKey.self, value: .bounds) { screen.detailsFor == i.id ? $0 : nil }
            .onTapGesture { if screen.selected == i.id { screen.openDetails() } else { screen.selected = i.id } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(EventBlock.spoken(banner.item, screen: screen))
            .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

/// The hours down the left, with the now line's time in red in place of the nearest hour label (spec "Time rail").
struct HourRail: View {
    let hourHeight: CGFloat
    let now: Date?

    static func anchor(_ h: Int) -> String { "hour-\(min(max(h, 0), 23))" }

    var body: some View {
        let cal = Calendar.current
        let nowHours = now.map { CalendarGrid.clockHours($0, on: $0, calendar: cal) }
        let skip = nowHours.map { Int($0.rounded()) }
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 0) {
                ForEach(0..<24, id: \.self) { h in
                    Color.clear.frame(height: hourHeight).id(Self.anchor(h))
                }
            }
            .padding(.top, 8)
            ForEach(1..<24, id: \.self) { h in
                if h != skip, hourHeight >= 24 || h % 2 == 0 {
                    Text(CalendarStyle.hour(h)).font(.system(size: 10)).foregroundStyle(Theme.secondary)
                        .padding(.trailing, 8)
                        .offset(y: 8 + CGFloat(h) * hourHeight - 7)
                }
            }
            if let now, let nowHours {
                Text(now.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute()))
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.danger)
                    .padding(.trailing, 8)
                    .offset(y: 8 + CGFloat(nowHours) * hourHeight - 7)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// The second time zone's hours beside the local ones (spec "Every action is a command": second time zone), each
/// at the local hour it falls on, on the first day shown.
struct ZoneRail: View {
    let hourHeight: CGFloat
    let zone: TimeZone
    let day: Date

    var body: some View {
        let cal = Calendar.current, start = cal.startOfDay(for: day)
        ZStack(alignment: .topTrailing) {
            ForEach(1..<24, id: \.self) { h in
                if hourHeight >= 24 || h % 2 == 0 {
                    Text(Self.label(start.addingTimeInterval(TimeInterval(h * 3600)), zone))
                        .font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                        .padding(.trailing, 4)
                        .offset(y: 8 + CGFloat(h) * hourHeight - 7)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityHidden(true)
    }

    /// The time there, "6 PM" on the hour or "6:30 PM" for a zone off by half an hour.
    static func label(_ t: Date, _ zone: TimeZone) -> String {
        var c = Calendar.current
        c.timeZone = zone
        let m = c.component(.minute, from: t)
        var style = Date.FormatStyle.dateTime.hour()
        if m != 0 { style = style.minute() }
        style.timeZone = zone
        return t.formatted(style)
    }
}

struct DayColumns: View {
    let screen: CalendarScreen
    let days: [Date]
    let layout: CalendarGrid.Layout
    let now: Date
    let next: String?

    var body: some View {
        let cal = screen.calendar, hh = screen.hourHeight, off = CalendarGrid.offHours(days, calendar: cal, settings: screen.model.calendarSettings)
        GeometryReader { geo in
            let col = geo.size.width / CGFloat(max(days.count, 1))
            ZStack(alignment: .topLeading) {
                // Shading outside work and on weekends, the hour rules, and the day rules.
                Canvas { ctx, size in
                    for (i, ranges) in off.enumerated() {
                        for r in ranges {
                            ctx.fill(Path(CGRect(x: CGFloat(i) * col, y: 8 + CGFloat(r.lowerBound) * hh, width: col, height: CGFloat(r.upperBound - r.lowerBound) * hh)),
                                     with: .color(CalendarStyle.off))
                        }
                    }
                    for h in 0...24 {
                        let y = 8 + CGFloat(h) * hh
                        ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)), with: .color(Theme.hairline))
                    }
                    for i in 0...days.count {
                        ctx.fill(Path(CGRect(x: CGFloat(i) * col, y: 0, width: 1, height: size.height)), with: .color(Theme.hairline))
                    }
                }
                .contentShape(Rectangle())
                // Double-click or drag on empty time: a new event there (spec "Mac" › Week).
                // One tap gesture that reads the click count: no wait to rule out a second click.
                .gesture(SpatialTapGesture().onEnded { t in
                    if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                        let (d, q) = slot(t.location, col: col)
                        newEvent(day: d, from: q, to: q + 4)
                    } else {
                        screen.selected = nil; screen.closeDetails()
                    }
                })
                .simultaneousGesture(DragGesture(minimumDistance: 6).onChanged { g in
                    let (d, q) = slot(g.startLocation, col: col), (_, q2) = slot(g.location, col: col)
                    screen.drag = GridDrag(kind: .create, id: nil, day: d, quarters: min(q, q2), anchor: max(q, q2) + 1)
                }.onEnded { _ in
                    guard let drag = screen.drag, drag.kind == .create else { return }
                    screen.drag = nil
                    newEvent(day: drag.day, from: drag.quarters, to: max(drag.anchor, drag.quarters + 1))
                })
                ForEach(layout.blocks) { b in
                    let w = col / CGFloat(b.columns)
                    let moving = screen.drag.flatMap { $0.id == b.item.id ? $0 : nil }
                    let baseHeight = CGFloat(b.bottom - b.top) * hh - 2
                    let dy: CGFloat = {
                        guard let moving else { return 0 }
                        if moving.kind == .move { return CGFloat(moving.quarters) * hh / 4 }
                        if moving.kind == .resizeTop { return min(CGFloat(moving.quarters) * hh / 4, max(0, baseHeight - 10)) }
                        return 0
                    }()
                    let dh: CGFloat = {
                        guard let moving else { return 0 }
                        if moving.kind == .resize { return CGFloat(moving.quarters) * hh / 4 }
                        if moving.kind == .resizeTop { return -dy }
                        return 0
                    }()
                    let dx = CGFloat(moving?.kind == .move ? moving!.day : 0) * col
                    EventBlock(screen: screen, block: b, now: now, next: b.item.id == next, hourHeight: hh, column: col)
                        .frame(width: max(moving?.kind == .move ? col - 3 : w - 3, 8), height: max(baseHeight + dh, 10))
                        .offset(x: CGFloat(b.day) * col + (moving?.kind == .move ? 0 : CGFloat(b.column) * w) + 2 + dx, y: 8 + CGFloat(b.top) * hh + 1 + dy)
                        .zIndex(moving == nil ? 0 : 1)
                }
                // The event being drawn, or the one quick add would make.
                if let drag = screen.drag, drag.kind == .create {
                    ghost("New event", day: drag.day, top: Double(drag.quarters) / 4, bottom: Double(drag.anchor) / 4, col: col, hh: hh)
                } else if let f = screen.quickAddEvent ?? screen.editor.map(\.fields), !f.allDay,
                          let d = days.firstIndex(where: { cal.isDate($0, inSameDayAs: f.start) }) {
                    let top = CalendarGrid.clockHours(f.start, on: days[d], calendar: cal)
                    ghost(f.summary.isEmpty ? "New event" : f.summary, day: d, top: top, bottom: max(top + CalendarGrid.minHours, top + f.end.timeIntervalSince(f.start) / 3600), col: col, hh: hh)
                }
                if let i = days.firstIndex(where: { cal.isDate($0, inSameDayAs: now) }) {
                    let y = 8 + CGFloat(CalendarGrid.clockHours(now, on: now, calendar: cal)) * hh
                    Rectangle().fill(Theme.alarm).frame(width: col, height: 1.5).offset(x: CGFloat(i) * col, y: y - 0.75).allowsHitTesting(false)
                    Circle().fill(Theme.alarm).frame(width: 8, height: 8).offset(x: CGFloat(i) * col - 4, y: y - 4).allowsHitTesting(false)
                }
            }
        }
    }

    /// The column and quarter hour under a point.
    private func slot(_ p: CGPoint, col: CGFloat) -> (Int, Int) {
        let d = min(max(Int(p.x / col), 0), days.count - 1)
        let q = min(max(Int(((p.y - 8) / screen.hourHeight * 4).rounded(.down)), 0), 95)
        return (d, q)
    }

    private func newEvent(day: Int, from: Int, to: Int) {
        guard screen.model.calendars.contains(where: { !$0.readOnly }) else { return }
        guard let start = screen.calendar.date(bySettingHour: from / 4, minute: (from % 4) * 15, second: 0, of: days[day]),
              let end = screen.calendar.date(byAdding: .minute, value: (min(to, 96) - from) * 15, to: start) else { return }
        screen.openQuickAdd(start: start, end: end)
    }

    private func ghost(_ title: String, day: Int, top: Double, bottom: Double, col: CGFloat, hh: CGFloat) -> some View {
        Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.onAccent)
            .padding(.horizontal, 6).padding(.vertical, 4)
            .frame(width: col - 3, height: max(CGFloat(bottom - top) * hh - 2, 14), alignment: .topLeading)
            .background(Theme.accent, in: RoundedRectangle(cornerRadius: 5))
            .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
            .offset(x: CGFloat(day) * col + 2, y: 8 + CGFloat(top) * hh + 1)
            .allowsHitTesting(false)
    }
}

/// One event on the grid (spec "Event states"): a tinted block in its calendar's color, dashed while unanswered or
/// tentative, struck through when declined or cancelled, dimmed once past, outlined when it is the next meeting, with a
/// dot per calendar when it is on several. A click selects it, a second click or a double-click opens its details;
/// dragging moves it, its bottom edge changes its end.
struct EventBlock: View {
    let screen: CalendarScreen
    let block: CalendarGrid.Block
    let now: Date
    let next: Bool
    let hourHeight: CGFloat
    let column: CGFloat
    @State private var resizeCursor = false

    private func setResizeCursor(_ inside: Bool) {
        guard inside != resizeCursor else { return }
        resizeCursor = inside
        if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
    }

    var body: some View {
        let g = block.item, i = g.item, color = CalendarStyle.color(i.color), on = screen.selected == i.id
        let crossed = i.cancelled || i.declined
        let pending = i.myPartstat == "NEEDS-ACTION" || i.myPartstat == "TENTATIVE"
        let height = CGFloat(block.bottom - block.top) * screen.hourHeight
        let ink = crossed ? Theme.secondary : CalendarText.ink(i.color)
        let editable = !screen.readOnly(i)
        HStack(alignment: .top, spacing: 4) {
            VStack(alignment: .leading, spacing: 1) {
                Text(i.shownTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .strikethrough(crossed)
                    .lineLimit(height >= 44 ? 3 : 1)
                if height >= 36 {
                    Text(CalendarStyle.line(i)).font(.system(size: 10.5)).lineLimit(1).opacity(0.85)
                }
            }
            if let service = i.joinURL.flatMap(MeetingLink.kind), !crossed, height >= 18 {
                Spacer(minLength: 2)
                MeetingServiceBadge(service: service, size: height >= 28 ? 14 : 11)
                    .padding(.top, height >= 28 ? 1 : 0)
            }
        }
        .foregroundStyle(ink)
        .padding(.horizontal, 6).padding(.vertical, height >= 24 ? 4 : 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: 5).fill(crossed ? Theme.fill : pending ? Theme.ground : CalendarText.fill(i.color))
        }
        .overlay {
            if pending, !crossed {
                RoundedRectangle(cornerRadius: 5).strokeBorder(color, style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
            } else if on || next {
                RoundedRectangle(cornerRadius: 5).strokeBorder(on ? color : Theme.accent, lineWidth: on ? 2 : 1.5)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !g.also.isEmpty, height >= 24 {
                HStack(spacing: 2) {
                    ForEach([i.calendarHref] + g.also, id: \.self) { href in
                        Circle().fill(CalendarStyle.color(screen.model.calendars.first { $0.href == href }?.color)).frame(width: 6, height: 6)
                    }
                }
                .padding(5)
            }
        }
        .overlay(alignment: .top) {
            // The top edge: drag to change the start time.
            if editable, !block.fromBefore {
                Color.clear.frame(height: 6).contentShape(Rectangle())
                    .onHover { setResizeCursor($0) }
                    .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global).onChanged { d in
                        screen.drag = GridDrag(kind: .resizeTop, id: i.id, day: 0, quarters: Int((d.translation.height / hourHeight * 4).rounded()))
                    }.onEnded { d in
                        guard screen.drag?.kind == .resizeTop else { return }
                        screen.drop(i, days: 0, quarters: Int((d.translation.height / hourHeight * 4).rounded()), resize: false, resizeTop: true)
                    })
            }
        }
        .overlay(alignment: .bottom) {
            // The bottom edge: drag to change the end time.
            if editable, !block.untilAfter {
                Color.clear.frame(height: 6).contentShape(Rectangle())
                    .onHover { setResizeCursor($0) }
                    .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global).onChanged { d in
                        screen.drag = GridDrag(kind: .resize, id: i.id, day: 0, quarters: Int((d.translation.height / hourHeight * 4).rounded()))
                    }.onEnded { d in
                        // The end's own translation: the last change can be a step behind the release.
                        guard screen.drag?.kind == .resize else { return }
                        screen.drop(i, days: 0, quarters: Int((d.translation.height / hourHeight * 4).rounded()), resize: true)
                    })
            }
        }
        .onDisappear { setResizeCursor(false) }
        .shadow(color: on ? .black.opacity(0.12) : .clear, radius: 4, y: 1)
        .opacity(i.end <= now && !on ? 0.55 : 1)
        .contentShape(Rectangle())
        .anchorPreference(key: DetailsAnchorKey.self, value: .bounds) { screen.detailsFor == i.id && !block.fromBefore ? $0 : nil }
        .gesture(TapGesture().onEnded {
            if screen.selected == i.id || (NSApp.currentEvent?.clickCount ?? 1) >= 2 { screen.selected = i.id; screen.openDetails() }
            else { screen.selected = i.id }
        })
        .simultaneousGesture(DragGesture(minimumDistance: 4, coordinateSpace: .global).onChanged { d in
            guard editable, screen.drag?.kind != .resize, screen.drag?.kind != .resizeTop else { return }
            let q = Int((d.translation.height / hourHeight * 4).rounded()), days = Int((d.translation.width / column).rounded())
            screen.drag = GridDrag(kind: .move, id: i.id, day: days, quarters: q)
        }.onEnded { d in
            guard editable, screen.drag?.kind == .move else { return }
            screen.selected = i.id
            screen.drop(i, days: Int((d.translation.width / column).rounded()), quarters: Int((d.translation.height / hourHeight * 4).rounded()), resize: false)
        })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spoken(g, screen: screen))
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { screen.selected = i.id; screen.openDetails() }
    }

    /// What VoiceOver reads: title, time, calendars and state.
    static func spoken(_ g: GridEvent, screen: CalendarScreen) -> String {
        let i = g.item
        let names = ([i.calendarHref] + g.also).compactMap { h in screen.model.calendars.first { $0.href == h }?.name }
        let time = i.allDay ? "all day" : "\(i.start.formatted(date: .omitted, time: .shortened)) to \(i.end.formatted(date: .omitted, time: .shortened))"
        var parts = [i.shownTitle, time, names.joined(separator: " and ")]
        if let p = i.location, !p.isEmpty { parts.append(p) }
        if i.cancelled { parts.append("cancelled") } else if i.declined { parts.append("declined") }
        else if i.myPartstat == "NEEDS-ACTION" { parts.append("not answered") } else if i.myPartstat == "TENTATIVE" { parts.append("maybe") }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Month

struct MonthGrid: View {
    let screen: CalendarScreen

    var body: some View {
        let cal = screen.calendar, rows = MiniMonth.rows(screen.month, cal), now = Date()
        let items = screen.items
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(Array(cal.shortStandaloneWeekdaySymbols.enumerated()), id: \.offset) { _, d in
                    Text(d).font(.system(size: 12)).foregroundStyle(Theme.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 8)
                }
            }
            .frame(height: 26)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            ForEach(rows, id: \.first) { row in
                HStack(spacing: 0) {
                    ForEach(row, id: \.self) { day in
                        MonthCell(screen: screen, day: day, items: items.filter { covers($0.item, day, cal) }, now: now)
                    }
                }
                Rectangle().fill(Theme.hairline).frame(height: 1)
            }
        }
    }

    private func covers(_ i: CalendarItem, _ day: Date, _ cal: Calendar) -> Bool {
        let next = cal.date(byAdding: .day, value: 1, to: day)!
        return i.start < next && (i.end > day || (i.start == i.end && i.start >= day))
    }
}

struct MonthCell: View {
    let screen: CalendarScreen
    let day: Date
    let items: [GridEvent]
    let now: Date

    var body: some View {
        let cal = screen.calendar, today = cal.isDate(day, inSameDayAs: now)
        let inMonth = cal.isDate(day, equalTo: screen.month, toGranularity: .month)
        let sorted = items.sorted { ($0.item.allDay ? 0 : 1, $0.item.start) < ($1.item.allDay ? 0 : 1, $1.item.start) }
        GeometryReader { geo in
            let fits = max(Int((geo.size.height - 28) / 18), 0)
            let shown = sorted.count > fits ? max(fits - 1, 0) : fits
            VStack(alignment: .leading, spacing: 2) {
                Text("\(cal.component(.day, from: day))")
                    .font(.system(size: 12, weight: today ? .semibold : .regular))
                    .foregroundStyle(today ? Theme.ground : inMonth ? Theme.ink : Theme.tertiary)
                    .frame(minWidth: 20, minHeight: 20)
                    .background(today ? Circle().fill(Theme.ink) : nil)
                ForEach(sorted.prefix(shown)) { g in
                    let color = CalendarStyle.color(g.item.color)
                    HStack(spacing: 4) {
                        if !g.item.allDay { Circle().fill(color).frame(width: 6, height: 6) }
                        Text(g.item.allDay ? g.item.shownTitle : "\(CalendarStyle.short(g.item.start)) \(g.item.shownTitle)")
                            .strikethrough(g.item.cancelled || g.item.declined)
                            .lineLimit(1)
                        if let service = g.item.joinURL.flatMap(MeetingLink.kind), !g.item.cancelled, !g.item.declined {
                            Spacer(minLength: 2)
                            MeetingServiceBadge(service: service, size: 11)
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(g.item.allDay ? CalendarText.ink(g.item.color) : Theme.ink)
                    .padding(.horizontal, g.item.allDay ? 4 : 0)
                    .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
                    .background(g.item.allDay ? RoundedRectangle(cornerRadius: 3).fill(CalendarText.fill(g.item.color)) : nil)
                    // Selected as in the week: a ring, and a second click opens its details beside it.
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(screen.selected == g.id ? color : .clear, lineWidth: 1.5).padding(-1))
                    .contentShape(Rectangle())
                    .anchorPreference(key: DetailsAnchorKey.self, value: .bounds) { screen.detailsFor == g.id ? $0 : nil }
                    .onTapGesture { if screen.selected == g.id { screen.openDetails() } else { screen.selected = g.id } }
                }
                if sorted.count > shown {
                    Text("+\(sorted.count - shown) more").font(.system(size: 11)).foregroundStyle(Theme.secondary)
                }
            }
            .padding(6)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .background(cal.isDateInWeekend(day) ? CalendarStyle.off : .clear)
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.hairline).frame(width: 1) }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { screen.showDay(day) }
    }
}

// MARK: - Schedule

struct ScheduleList: View {
    let screen: CalendarScreen

    var body: some View {
        let cal = screen.calendar, range = screen.range, now = Date()
        let days = Self.days(screen.items, from: range.start, to: range.end, cal)
        List {
            ForEach(days, id: \.0) { day, items in
                Section {
                    ForEach(items) { g in row(g, now: now) }
                } header: {
                    Text(day.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(cal.isDate(day, inSameDayAs: now) ? Theme.ink : Theme.secondary)
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
    }

    private func row(_ g: GridEvent, now: Date) -> some View {
        let i = g.item, color = CalendarStyle.color(i.color)
        return HStack(spacing: 12) {
            Text(i.allDay ? "All day" : "\(i.start.formatted(date: .omitted, time: .shortened)) – \(i.end.formatted(date: .omitted, time: .shortened))")
                .font(.system(size: 12.5)).foregroundStyle(Theme.secondary).monospacedDigit()
                .frame(width: 150, alignment: .leading)
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 4, height: 18)
            Text(i.shownTitle).font(.system(size: 13, weight: .medium))
                .strikethrough(i.cancelled || i.declined)
                .foregroundStyle(i.cancelled || i.declined ? Theme.secondary : Theme.ink)
            if let service = i.joinURL.flatMap(MeetingLink.kind), !i.cancelled, !i.declined {
                MeetingServiceBadge(service: service, size: 14)
            }
            if let p = i.compactPlace, !p.isEmpty { Text(p).font(.system(size: 12.5)).foregroundStyle(Theme.secondary).lineLimit(1) }
            Spacer()
        }
        .opacity(i.end <= now ? 0.55 : 1)
        .padding(.vertical, 3)
        .listRowBackground(screen.selected == i.id
                           ? AnyView(RoundedRectangle(cornerRadius: 6).fill(Theme.focus).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(color, lineWidth: 1.5)))
                           : AnyView(Color.clear))
        .contentShape(Rectangle())
        .anchorPreference(key: DetailsAnchorKey.self, value: .bounds) { screen.detailsFor == i.id ? $0 : nil }
        .onTapGesture { if screen.selected == i.id { screen.openDetails() } else { screen.selected = i.id } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(EventBlock.spoken(g, screen: screen))
    }

    /// Each day with its events, all-day first; a day without any is left out.
    static func days(_ items: [GridEvent], from: Date, to: Date, _ cal: Calendar) -> [(Date, [GridEvent])] {
        var out: [Date: [GridEvent]] = [:]
        for g in items {
            let i = g.item
            var day = max(cal.startOfDay(for: i.start), cal.startOfDay(for: from))
            let last = cal.startOfDay(for: i.end > i.start ? i.end.addingTimeInterval(-1) : i.start)
            while day <= last, day < to {
                out[day, default: []].append(g)
                day = cal.date(byAdding: .day, value: 1, to: day)!
            }
        }
        return out.keys.sorted().map { d in (d, out[d]!.sorted { ($0.item.allDay ? 0 : 1, $0.item.start) < ($1.item.allDay ? 0 : 1, $1.item.start) }) }
    }
}
