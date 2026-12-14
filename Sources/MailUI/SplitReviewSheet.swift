import MailCore
import SwiftUI

/// The card deliberately omits the server's prediction. The first score is frozen on delivery.
struct SplitReviewSheet: View {
    let context: AccountContext?
    @Environment(\.dismiss) private var dismiss
    @State private var batch: SplitReview?
    @State private var selected: SplitReview.Choice?
    @State private var important: Bool?
    @State private var saving = false
    @State private var loading = false
    @State private var pending = 0
    @State private var conflicts = 0
    @State private var problem: String?
    @State private var completed = 0
    @State private var expanded = false

    init(context: AccountContext?, sample: SplitReview? = nil) {
        self.context = context
        _batch = State(initialValue: sample)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let problem { Text(problem).font(.callout).foregroundStyle(.secondary) }
                    if conflicts > 0 {
                        Text("\(conflicts) answers couldn’t be applied because the mail or split changed. Refresh to review again.")
                            .font(.callout)
                    }
                    if pending > 0 { Label("\(pending) waiting to sync", systemImage: "icloud").font(.caption) }
                    if let batch {
                        if let item = batch.items.first {
                            card(item, batch: batch).disabled(saving || loading)
                        } else if loading {
                            ProgressView()
                        } else {
                            Label("You’re caught up", systemImage: "checkmark.circle")
                                .font(.headline)
                            Text("New samples appear after each UTC day ends.").foregroundStyle(.secondary)
                        }
                        Divider()
                        NavigationLink {
                            ReviewScore(batch: batch)
                        } label: {
                            HStack {
                                Label("Last 21 days", systemImage: "chart.bar")
                                Spacer()
                                Text(score(batch.stats)).monospacedDigit()
                                Image(systemName: "chevron.right").font(.caption)
                            }
                        }.buttonStyle(.plain)
                    } else if loading {
                        ProgressView()
                    }
                }
                .frame(maxWidth: 590, alignment: .leading).padding(20)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Daily review")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                        .disabled(loading || saving || context == nil)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 470, idealWidth: 550, minHeight: 560, idealHeight: 660)
        #endif
        .task {
            guard let context else { return }
            batch = try? await context.cachedReview()
            await refresh()
        }
    }

    @ViewBuilder private func card(_ item: SplitReview.Item, batch: SplitReview) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(item.cohort == "random" ? "Random sample" : "Practice · unscored")
                Spacer()
                Text("\(completed + 1) of \(completed + batch.items.count)").monospacedDigit()
            }.font(.subheadline).foregroundStyle(.secondary)
            ProgressView(value: Double(completed), total: Double(completed + batch.items.count))
            VStack(alignment: .leading, spacing: 7) {
                Text(item.sender).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                Text(item.subject.isEmpty ? "(No subject)" : item.subject).font(.title3.weight(.semibold))
                if !item.preview.isEmpty {
                    Text(item.preview).lineLimit(expanded ? nil : 4).foregroundStyle(.secondary)
                        .onTapGesture { expanded.toggle() }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
                .padding(16).background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
            Picker("Priority", selection: $important) {
                Text("Unrated").tag(nil as Bool?)
                Text("Normal").tag(false as Bool?)
                Text("Important").tag(true as Bool?)
            }.pickerStyle(.segmented).labelsHidden()
            if let selected {
                HStack {
                    Text(selected.name).font(.headline)
                    Spacer()
                    Button("Change split") { self.selected = nil }.buttonStyle(.borderless)
                }
                if selected.category == "newsletter" {
                    Text("Moving eligible Inbox mail to Newsletters can forward, archive or trash it according to your server’s routing rules. Confirming an existing newsletter won’t resend it.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Choose Newsletters") { submit(selected.category) }.buttonStyle(.borderedProminent)
                } else {
                    grid {
                        ForEach(selected.groups) { group in
                            choice(group.name) { submit(selected.category, group: group.id, rated: true) }
                        }
                        choice("No roll-up") { submit(selected.category, rated: true) }
                    }
                    Button("Skip roll-up") { submit(selected.category) }.buttonStyle(.borderless)
                }
            } else {
                Text("Which split?").font(.headline)
                grid {
                    ForEach(batch.choices) { option in
                        choice(option.name) {
                            if option.groups.isEmpty && option.category != "newsletter" {
                                submit(option.category)
                            } else { selected = option }
                        }
                    }
                }
            }
            Button("Skip message") { submit(nil) }.buttonStyle(.borderless)
                .frame(maxWidth: .infinity, minHeight: 36)
        }
    }

    private func grid<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 134), spacing: 10)], spacing: 10) { content() }
    }

    private func choice(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.body.weight(.medium)).frame(maxWidth: .infinity, minHeight: 44)
                .padding(.horizontal, 5)
                .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 11))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func resetCard() { important = nil; selected = nil; expanded = false }

    private func submit(_ category: String?, group: String? = nil, rated: Bool = false) {
        guard !saving, !loading, let batch, let item = batch.items.first else { return }
        saving = true
        let answer = ReviewAnswer(accountId: batch.accountId, item: item, category: category, groupId: group,
                                  groupRated: rated, important: category == nil ? nil : important)
        Task {
            defer { saving = false }
            do {
                try await context?.queueReviewAnswer(answer)
                self.batch?.items.removeFirst()
                completed += 1
                resetCard()
                pending = (try? await context?.reviewPendingCount()) ?? 0
                if batch.items.count == 1 { await refresh() }
            } catch {
                problem = "Couldn’t save this answer. Refresh to try again."
            }
        }
    }

    private func refresh() async {
        guard let context, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            if let next = try await context.refreshReview() {
                if next.items.first?.revision != batch?.items.first?.revision || next.choices != batch?.choices { resetCard() }
                batch = next
                completed = 0
            }
            problem = nil
        } catch {
            problem = batch == nil ? "Couldn’t load the review. Try again when connected." :
                "Showing saved mail. Your answers will sync when connected."
        }
        pending = (try? await context.reviewPendingCount()) ?? 0
        conflicts += (try? await context.takeReviewConflicts()) ?? 0
    }
}

private func score(_ stats: SplitReview.Stats) -> String {
    guard stats.reviewed > 0 else { return "No scores yet" }
    let rate = Double(stats.correct) / Double(stats.reviewed)
    return "\(stats.correct)/\(stats.reviewed) · \(rate.formatted(.percent.precision(.fractionLength(1))))"
}

private struct ReviewScore: View {
    let batch: SplitReview
    private var stats: SplitReview.Stats { batch.stats }
    var body: some View {
        List {
            Section {
                LabeledContent("First split correct", value: score(stats))
                LabeledContent("Random checks answered", value: "\(stats.reviewed) of \(stats.sampled)")
                LabeledContent("Skipped checks", value: "\(stats.skipped)")
                LabeledContent("Practice answers", value: "\(stats.practice)")
            } footer: {
                Text("Up to 15 random conversations each day. Only answered random checks count toward accuracy. Up to 5 extra practice messages help teach recurring patterns.")
            }
            Section("Mistakes") {
                LabeledContent("Missed Important", value: "\(stats.missedImportant) of \(stats.importanceRated) rated")
                LabeledContent("Wrong roll-up", value: "\(stats.wrongGroups) of \(stats.groupsRated) rated")
                LabeledContent("False newsletters", value: "\(stats.falseNewsletters)")
                LabeledContent("Incorrect forwards", value: "\(stats.wrongForwards)")
                LabeledContent("Incorrect removals", value: "\(stats.wrongDisposals)")
            }
            Section("Personalized sorting") {
                LabeledContent("Split patterns", value: batch.gate.active ? "Active" : "Testing")
                LabeledContent("Gains / regressions", value: "\(batch.gate.wins) / \(batch.gate.losses)")
                if let groups = batch.groupGate {
                    LabeledContent("Roll-up patterns", value: groups.active ? "Active" : "Testing")
                    LabeledContent("Gains / regressions", value: "\(groups.wins) / \(groups.losses)")
                    LabeledContent("Split / roll-up checks", value: "\(batch.gate.total) / \(groups.total)")
                }
                Text("Each activates independently after 30 checks across 3 days with the current settings, at least 6 gains and no regressions.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            breakdown("By split", stats.bySplit)
            breakdown("By sender", stats.bySender)
            breakdown("By model", stats.byModel)
        }.navigationTitle("Last 21 days")
    }

    @ViewBuilder private func breakdown(_ title: String, _ rows: [SplitReview.Breakdown]) -> some View {
        if !rows.isEmpty {
            Section(title) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    LabeledContent(row.name ?? "Unavailable", value: "\(row.correct) / \(row.total)")
                }
            }
        }
    }
}

#if DEBUG
public struct SplitReviewPreview: View {
    public init() {}
    public var body: some View { SplitReviewSheet(context: nil, sample: .sample) }
}
#endif
