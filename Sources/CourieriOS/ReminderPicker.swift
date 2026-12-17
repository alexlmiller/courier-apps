#if os(iOS)
import MailUI
import SwiftUI

/// The same return times as the Mac's Snooze picker. Only a custom time needs confirmation.
struct ReminderPicker: View {
    let count: Int
    let selectedCount: Int
    let choose: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var custom = SnoozeTime.tomorrow.date(after: .now) ?? Date.now.addingTimeInterval(3600)

    var body: some View {
        NavigationStack {
            TimelineView(.everyMinute) { clock in
                Form {
                    Section {
                        ForEach(SnoozeTime.shown(now: clock.date), id: \.self) { preset in
                            if let date = preset.date(after: clock.date) {
                                presetButton(preset, date)
                            }
                        }
                        NavigationLink {
                            customPicker
                        } label: {
                            Label("Choose Date & Time", systemImage: "calendar.badge.clock")
                                .foregroundStyle(Theme.accent)
                        }
                    } header: {
                        if count < selectedCount {
                            Text("\(count) of \(selectedCount) selected in your inbox")
                        } else if count > 1 {
                            Text("\(count) conversations")
                        }
                    } footer: {
                        Text("Back in your inbox then, or sooner if someone replies.")
                    }
                    .listRowBackground(Theme.card)
                }
                .scrollContentBackground(.hidden)
                .background(Theme.ground)
            }
            .navigationTitle("Remind Me")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(440), .large])
        .presentationDragIndicator(.visible)
    }

    private func presetButton(_ preset: SnoozeTime, _ date: Date) -> some View {
        let title = Text(preset.title).foregroundStyle(Theme.ink)
        let time = Text(date, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
            .font(.subheadline).foregroundStyle(Theme.secondary)
        return Button {
            if date > .now { choose(date) }
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack { title; Spacer(minLength: 12); time }
                VStack(alignment: .leading, spacing: 2) { title; time }
            }
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    private var customPicker: some View {
        TimelineView(.everyMinute) { clock in
            Form {
                Section {
                    DatePicker("Date", selection: $custom, in: Calendar.current.startOfDay(for: clock.date)..., displayedComponents: .date)
                    DatePicker("Time", selection: $custom, displayedComponents: .hourAndMinute)
                } footer: {
                    if custom <= clock.date { Text("Choose a future time.").foregroundStyle(Theme.danger) }
                }
                .listRowBackground(Theme.card)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.ground)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Set") { if custom > .now { choose(custom) } }
                        .disabled(custom <= clock.date)
                }
            }
        }
        .navigationTitle("Date & Time")
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
