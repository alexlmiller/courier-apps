import MailCore
import SwiftUI

/// Shared by Open With, the document picker and calendar drops. Only confirmation writes to an account.
struct CalendarImportReview: View {
    let app: AppState
    let item: IncomingItem
    @Environment(\.dismiss) private var dismiss
    @State private var accountID: String?
    @State private var calendarHref: String?
    @State private var name = ""
    @State private var selectedIndices: Set<Int>
    @State private var useDefaultAlert = true
    @State private var saving = false
    @State private var failure: String?

    init(app: AppState, item: IncomingItem) {
        self.app = app
        self.item = item
        let owner = app.current.map { app.inboxOwner(for: $0) }
        let first = app.loginModels.first { !$0.record.isMailOnly }
        _accountID = State(initialValue: owner?.record.isMailOnly == false ? owner?.id : first?.id)
        if case .subscription(let url) = item { _name = State(initialValue: url.host ?? "") }
        if case .events(let events) = item {
            _selectedIndices = State(initialValue: Set(events.indices))
        } else {
            _selectedIndices = State(initialValue: [])
        }
    }

    private var accounts: [AccountModel] { app.loginModels.filter { !$0.record.isMailOnly } }
    private var model: AccountModel? { accounts.first { $0.id == accountID } }
    private var calendars: [CalendarInfo] { model?.calendars.filter { !$0.readOnly } ?? [] }
    private var destination: CalendarInfo? {
        guard let href = calendarHref ?? model?.defaultCalendar else { return nil }
        return calendars.first { $0.href == href }
    }

    private var title: String {
        switch item {
        case .events(let events): events.count == 1 ? "Import Event" : "Import \(events.count) Events"
        case .subscription: "Subscribe to Calendar"
        default: "Couldn’t Open Item"
        }
    }

    private var action: String? {
        switch item {
        case .events(let events):
            events.count > 1 ? "Import \(selectedIndices.count)" : "Import"
        case .subscription: "Subscribe"
        default: nil
        }
    }

    private var unavailable: String? {
        guard let model else { return "Add an account with a calendar first." }
        switch item {
        case .events:
            if selectedIndices.isEmpty { return "Select at least one event to import." }
            return destination == nil ? "Choose a writable calendar to import events." : nil
        case .subscription:
            guard let limits = model.feedLimits else { return "This account doesn’t support calendar subscriptions." }
            return model.calendarFeeds.count >= limits.maxFeeds ? "This account has reached its subscription limit." : nil
        default: return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
            }
            .padding()
            Divider()
            Form {
                if case .problem(let text) = item {
                    Text(text)
                } else {
                    Section {
                        if accounts.count > 1 {
                            Picker("Account", selection: $accountID) {
                                ForEach(accounts, id: \.id) { Text($0.record.name).tag(Optional($0.id)) }
                            }
                            .onChange(of: accountID) { calendarHref = nil }
                        } else if let model {
                            LabeledContent("Account", value: model.record.name)
                        }
                        if case .events = item, !calendars.isEmpty {
                            Picker("Calendar", selection: Binding(get: { destination?.href }, set: { calendarHref = $0 })) {
                                if destination == nil { Text("Choose a calendar").tag(nil as String?) }
                                ForEach(calendars) { Text($0.name).tag(Optional($0.href)) }
                            }
                        }
                        if let unavailable { Text(unavailable).foregroundStyle(.secondary) }
                    }
                    switch item {
                    case .events(let events):
                        Section {
                            let mins = model?.calendarSettings.defaultAlertMinutes ?? CalendarSettings.defaultAlertMinutesStandard
                            Toggle("Add default \(mins)m alert", isOn: $useDefaultAlert)
                                .tint(Theme.switchOn)
                        }
                        Section {
                            if events.count > 1 {
                                HStack {
                                    Text("\(selectedIndices.count) of \(events.count) selected")
                                        .font(.caption).foregroundStyle(Theme.secondary)
                                    Spacer()
                                    Button(selectedIndices.count == events.count ? "Deselect All" : "Select All") {
                                        selectedIndices = selectedIndices.count == events.count ? [] : Set(events.indices)
                                    }
                                    .buttonStyle(.plain).font(.caption).foregroundStyle(Theme.accent)
                                }
                            }
                            ForEach(events.indices, id: \.self) { index in
                                if events.count > 1 {
                                    Button {
                                        if selectedIndices.contains(index) { selectedIndices.remove(index) } else { selectedIndices.insert(index) }
                                    } label: {
                                        HStack(alignment: .top, spacing: 10) {
                                            Image(systemName: selectedIndices.contains(index) ? "checkmark.circle.fill" : "circle")
                                                .foregroundStyle(selectedIndices.contains(index) ? Theme.accent : Theme.secondary)
                                                .padding(.top, 2)
                                            eventRow(events[index])
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                } else {
                                    eventRow(events[index])
                                }
                            }
                        } footer: {
                            Text("Adds personal copies without guests. No invitations will be sent.")
                        }
                    case .subscription(let url):
                        Section {
                            LabeledContent("Source", value: url.host ?? "")
                            TextField("Calendar name", text: $name)
                        } footer: {
                            Text("Your Courier server will fetch this calendar over HTTPS and keep it up to date. Alerts are off.")
                        }
                    default: EmptyView()
                    }
                    if let failure { Text(failure).foregroundStyle(Theme.danger) }
                }
            }
            .formStyle(.grouped)
            .disabled(saving)
            Divider()
            HStack {
                Button(action == nil ? "Close" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let action {
                    Button(action, action: confirm)
                        .buttonStyle(.borderedProminent)
                        .disabled(unavailable != nil)
                }
            }
            .padding()
            .disabled(saving)
        }
        .interactiveDismissDisabled(saving)
        #if os(macOS)
        .frame(width: 460, height: action == nil ? 235 : 460)
        #else
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
    }

    private func eventRow(_ event: EventFields) -> some View {
        let last = event.allDay ? event.end.addingTimeInterval(-1) : event.end
        let interval = (event.start..<last).formatted(.interval.day().month(.abbreviated).year()
            .hour(.defaultDigits(amPM: .abbreviated)).minute())
        return VStack(alignment: .leading, spacing: 4) {
            Text(event.summary).font(.headline)
            if event.allDay {
                Text((event.start..<last).formatted(.interval.day().month(.abbreviated).year()) + " · All day")
            } else {
                Text(interval + " · " + (TimeZone.current.abbreviation(for: event.start) ?? TimeZone.current.identifier))
            }
            if let location = event.location, !location.isEmpty { Text(location).foregroundStyle(.secondary) }
            if let rule = event.recurrence {
                Label(CalendarText.repeats.first { $0.1 == rule }?.0 ?? "Repeating event", systemImage: "repeat")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
        .padding(.vertical, 3)
    }

    private func confirm() {
        guard !saving, unavailable == nil, let model else { return }
        let calendar = destination
        saving = true
        Task {
            defer { saving = false }
            do {
                switch item {
                case .events(let events):
                    let chosen = events.enumerated().filter { selectedIndices.contains($0.offset) }.map(\.element)
                    guard let calendar, let first = chosen.first else { return }
                    try await model.context.importEvents(chosen, calendar: calendar.href, useDefaultAlert: useDefaultAlert)
                    if app.switchAccount(to: model.id) { model.importedEventDay = first.start }
                    model.showCalendarToast(chosen.count == 1 ? "Imported to \(calendar.name)" : "Imported \(chosen.count) events to \(calendar.name)")
                case .subscription(let url):
                    let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    try await model.context.addCalendarFeed(url: url.absoluteString, name: label.isEmpty ? url.host ?? "Calendar" : label,
                                                            color: nil, alerts: false)
                    app.current?.show(notice: "Subscription added to \(model.record.name)")
                default: return
                }
                dismiss()
            } catch {
                failure = "Couldn’t save to this calendar. Check the account and try again."
            }
        }
    }
}
