import MailCore
import SwiftUI

/// The calendar's settings (`CalendarSettings`): working hours, the default length, lengths by word, the video link
/// and a second time zone. Each change saves at once, here and then for the other devices. The Mac's Settings window
/// and the iPhone's Settings both show it.
public struct CalendarSettingsView: View {
    let model: AccountModel
    @State private var link = ""
    @State private var newWord = ""
    @State private var feedURL = ""
    @State private var feedName = ""
    @State private var feedColor = Self.feedColors[0].hex
    @State private var feedAlerts = false
    @FocusState private var linkFocused: Bool
    @State private var removingFeed: CalendarFeed?

    public init(model: AccountModel) { self.model = model }

    private var s: CalendarSettings { model.calendarSettings }

    private func change(_ edit: (inout CalendarSettings) -> Void) {
        var next = s
        edit(&next)
        if next != s { model.saveCalendarSettings(next) }
    }

    public var body: some View {
        Form {
            if let problem = model.calendarSettingsProblem {
                Section { SettingsProblem(problem.text, retry: problem.retry) }
            }
            Section("Working Hours") {
                ForEach(Self.weekdays, id: \.self) { day in workDay(day) }
            }
            Section("Events") {
                defaultCalendarPicker
                Picker("Default Length", selection: Binding(get: { s.defaultLength }, set: { v in change { $0.defaultLength = v } })) {
                    ForEach(Self.lengthChoices(including: s.defaultLength), id: \.self) { Text(Self.length($0)).tag($0) }
                }
                Picker("Default Alert", selection: Binding(get: { s.defaultAlertMinutes }, set: { v in change { $0.defaultAlertMinutes = v } })) {
                    ForEach(CalendarText.alertChoices(including: s.defaultAlertMinutes), id: \.0) { Text($0.0).tag($0.1) }
                }
                TextField("Video Link", text: $link, prompt: Text("https://example.com/meet"))
                    .textContentTypeURL()
                    .focused($linkFocused)
                    .onSubmit(saveLink)
                    .onChange(of: linkFocused) { if !linkFocused { saveLink() } }
                zonePicker
            }
            Section("Lengths by Word") {
                ForEach(s.lengths.keys.sorted(), id: \.self) { word in
                    Picker(word, selection: Binding(get: { s.lengths[word] ?? s.defaultLength }, set: { v in change { $0.lengths[word] = v } })) {
                        ForEach(Self.lengthChoices(including: s.lengths[word] ?? 30), id: \.self) { Text(Self.length($0)).tag($0) }
                    }
                    .contextMenu { Button("Remove", role: .destructive) { change { $0.lengths[word] = nil } } }
                    #if os(iOS)
                    .swipeActions { Button("Remove", role: .destructive) { change { $0.lengths[word] = nil } } }
                    #endif
                }
                HStack {
                    TextField("Word", text: $newWord, prompt: Text("standup"))
                        .onSubmit(addWord)
                    Button("Add", action: addWord).disabled(Self.word(newWord) == nil)
                }
            }
            if let limits = model.feedLimits {
                ForEach(model.calendarFeeds) { feed in feedSection(feed, limits) }
                addFeedSection(limits)
            }
        }
        .formStyle(.grouped)
        .onAppear { link = s.videoLink ?? "" }
        .confirmationDialog("Remove “\(removingFeed?.name ?? "")”?", isPresented: Binding(
            get: { removingFeed != nil }, set: { if !$0 { removingFeed = nil } }), titleVisibility: .visible, presenting: removingFeed) { f in
            Button("Remove Calendar", role: .destructive) { model.removeCalendarFeed(f.id) }
        } message: { _ in
            Text("Its events leave the calendar. Adding it again needs its address.")
        }
    }

    @ViewBuilder private var defaultCalendarPicker: some View {
        let writable = model.calendars.filter { !$0.readOnly }
        if let first = writable.first {
            Picker("Default Calendar", selection: Binding(get: { s.defaultCalendarHref }, set: { href in
                change { $0.defaultCalendarHref = href }
            })) {
                if let href = s.defaultCalendarHref, model.defaultCalendar == nil {
                    Text("Unavailable").tag(Optional(href)).disabled(true)
                }
                Text("Automatic (\(first.name))").tag(nil as String?)
                ForEach(writable) { Text($0.name).tag(Optional($0.href)) }
            }
        } else {
            LabeledContent("Default Calendar", value: "No writable calendars")
        }
    }

    private func saveLink() {
        let saved = CalendarSettings.link(link)
        link = saved ?? ""
        change { $0.videoLink = saved }
    }

    private func addWord() {
        guard let w = Self.word(newWord) else { return }
        change { $0.lengths[w] = $0.lengths[w] ?? 60 }
        newWord = ""
    }

    static func word(_ typed: String) -> String? {
        let w = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return w.isEmpty || w.contains(" ") ? nil : w
    }

    // MARK: Outside calendars

    private func feedSection(_ f: CalendarFeed, _ limits: FeedLimits) -> some View {
        Section {
            HStack(spacing: 10) {
                Circle().fill(AgendaView.color(f.color)).frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.name)
                    Text([f.urlHost, f.status()].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                }
            }
            if f.refused == nil {
                Picker("Update Every", selection: Binding(get: { f.intervalMinutes ?? limits.minIntervalMinutes },
                                                          set: { model.updateCalendarFeed(f.id, intervalMinutes: $0) })) {
                    ForEach(Self.intervals(limits, including: f.intervalMinutes), id: \.self) { Text(Self.length($0)).tag($0) }
                }
                Toggle("Alerts", isOn: Binding(get: { f.alerts ?? false }, set: { model.updateCalendarFeed(f.id, alerts: $0) }))
            }
            Button("Remove…", role: .destructive) { removingFeed = f }
        }
    }

    private func addFeedSection(_ limits: FeedLimits) -> some View {
        Section("Outside Calendar") {
            TextField("Address", text: $feedURL, prompt: Text("webcal://…"))
                .textContentTypeURL()
            TextField("Name", text: $feedName, prompt: Text(Self.feedAddress(feedURL)?.host ?? "Holidays"))
            // A menu picker draws its items' icons as monochrome templates on the Mac, so the swatch sits beside it.
            LabeledContent("Color") {
                HStack(spacing: 6) {
                    Circle().fill(AgendaView.color(feedColor)).frame(width: 10, height: 10)
                    Picker("Color", selection: $feedColor) {
                        ForEach(Self.feedColors, id: \.hex) { c in Text(c.name).tag(c.hex) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
            Toggle("Alerts", isOn: $feedAlerts)
            Button("Add Calendar", action: addFeed)
                .disabled(Self.feedAddress(feedURL) == nil || model.calendarFeeds.count >= limits.maxFeeds)
        }
    }

    private func addFeed() {
        guard let url = Self.feedAddress(feedURL) else { return }
        let name = feedName.trimmingCharacters(in: .whitespacesAndNewlines)
        model.addCalendarFeed(url: url.absoluteString, name: name.isEmpty ? (url.host ?? "Calendar") : name, color: feedColor, alerts: feedAlerts)
        feedURL = ""
        feedName = ""
        feedAlerts = false
    }

    /// A pasted feed address: `https:`, `webcal:` or `webcals:` (sent as `https:`), with a host.
    nonisolated static func feedAddress(_ typed: String) -> URL? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        if lower.hasPrefix("webcals://") { text = "https://" + text.dropFirst("webcals://".count) }
        else if lower.hasPrefix("webcal://") { text = "https://" + text.dropFirst("webcal://".count) }
        guard let url = URL(string: text), url.scheme?.lowercased() == "https", let host = url.host, host.contains("."),
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    static func intervals(_ limits: FeedLimits, including v: Int?) -> [Int] { Array(Set(limits.intervals + [v].compactMap { $0 })).sorted() }

    static let feedColors: [(name: String, hex: String)] = [
        ("Blue", "#3B82F6"), ("Green", "#10B981"), ("Orange", "#F59E0B"), ("Red", "#EF4444"), ("Purple", "#8B5CF6"), ("Gray", "#6B7280"),
    ]

    // MARK: Working hours

    /// Sunday first, as the week is drawn.
    static let weekdays = Array(1...7)

    @ViewBuilder private func workDay(_ day: Int) -> some View {
        let hours = s.workingHours[day]
        let name = Calendar.current.standaloneWeekdaySymbols[day - 1]
        let toggleBinding = Binding(get: { hours != nil }, set: { on in
            change { $0.workingHours[day] = on ? (CalendarSettings.standard.workingHours[2] ?? .init(start: 9, end: 17.5)) : nil }
        })
        if let hours {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Toggle(name, isOn: toggleBinding).fixedSize()
                    Spacer(minLength: 8)
                    timePicker(hours.start, range: 0..<hours.end) { v in change { $0.workingHours[day]?.start = v } }
                        .frame(minWidth: Self.timeWidth, alignment: .trailing)
                    Text("–").foregroundStyle(.secondary)
                    timePicker(hours.end, range: hours.start + 0.5..<24.5) { v in change { $0.workingHours[day]?.end = v } }
                        .frame(minWidth: Self.timeWidth, alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(name, isOn: toggleBinding)
                    HStack(spacing: 8) {
                        timePicker(hours.start, range: 0..<hours.end) { v in change { $0.workingHours[day]?.start = v } }
                        Text("–").foregroundStyle(.secondary)
                        timePicker(hours.end, range: hours.start + 0.5..<24.5) { v in change { $0.workingHours[day]?.end = v } }
                        Spacer(minLength: 0)
                    }
                }
            }
        } else {
            HStack(spacing: 8) {
                Toggle(name, isOn: toggleBinding).fixedSize()
                Spacer(minLength: 8)
                Text("Off").foregroundStyle(Theme.secondary)
            }
        }
    }

    #if os(iOS)
    static let timeWidth: CGFloat = 104
    #else
    static let timeWidth: CGFloat = 112
    #endif

    private func timePicker(_ value: Double, range: Range<Double>, set: @escaping @Sendable @MainActor (Double) -> Void) -> some View {
        Picker("", selection: Binding(get: { value }, set: { v in MainActor.assumeIsolated { set(v) } })) {
            ForEach(Array(stride(from: range.lowerBound.rounded(.down), to: range.upperBound, by: 0.5)), id: \.self) { h in
                Text(Self.clock(h)).tag(h)
            }
        }
        .labelsHidden()
        .fixedSize()
    }

    /// 9.5 → "9:30 AM", in the device's style.
    static func clock(_ hours: Double) -> String {
        let midnight = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 86_400 * 3))
        if hours >= 24 { return "Midnight" }
        return midnight.addingTimeInterval(hours * 3600).formatted(date: .omitted, time: .shortened)
    }

    // MARK: Lengths

    static func lengthChoices(including v: Int) -> [Int] { Array(Set([15, 30, 45, 60, 90, 120, v])).sorted() }

    /// 30 → "30 min", 90 → "1 hr 30 min".
    static func length(_ minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }

    // MARK: Second time zone

    private var zonePicker: some View {
        NavigationLink {
            ZoneList(selected: s.secondZone) { v in change { $0.secondZone = v } }
        } label: {
            LabeledContent("Second Time Zone", value: s.secondZone.map(Self.zoneName) ?? "None")
        }
    }

    static let zones = TimeZone.knownTimeZoneIdentifiers.filter { $0.contains("/") && !$0.hasPrefix("Etc/") }.sorted()

    /// "America/New_York" → "New York (America)".
    static func zoneName(_ id: String) -> String {
        let parts = id.split(separator: "/")
        let city = (parts.last.map(String.init) ?? id).replacingOccurrences(of: "_", with: " ")
        return parts.count > 1 ? "\(city) (\(parts[0]))" : city
    }
}

/// The second time zone: a search over every zone, with None, this device's zone and the chosen one first.
private struct ZoneList: View {
    let selected: String?
    let pick: (String?) -> Void
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    private var top: [String] {
        var out = [TimeZone.current.identifier]
        if let selected, !out.contains(selected) { out.insert(selected, at: 0) }
        return out
    }

    private var matches: [String] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return CalendarSettingsView.zones }
        return CalendarSettingsView.zones.filter { CalendarSettingsView.zoneName($0).localizedCaseInsensitiveContains(q) || $0.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        List {
            if query.isEmpty {
                Section {
                    row(nil, "None")
                    ForEach(top, id: \.self) { row($0, CalendarSettingsView.zoneName($0)) }
                }
            }
            Section {
                ForEach(matches, id: \.self) { row($0, CalendarSettingsView.zoneName($0)) }
            }
        }
        .searchable(text: $query, prompt: "City or region")
        .navigationTitle("Second Time Zone")
    }

    private func row(_ id: String?, _ name: String) -> some View {
        Button {
            pick(id)
            dismiss()
        } label: {
            HStack {
                Text(name).foregroundStyle(Theme.ink)
                Spacer()
                if id == selected { Image(systemName: "checkmark").foregroundStyle(Theme.accent).accessibilityLabel("Chosen") }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private extension View {
    func textContentTypeURL() -> some View {
        #if os(iOS)
        self.textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        self
        #endif
    }
}
