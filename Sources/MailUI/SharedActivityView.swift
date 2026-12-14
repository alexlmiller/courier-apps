import MailCore
import SwiftUI

public struct SharedAccessLabel: View {
    let model: AccountModel
    public init(model: AccountModel) { self.model = model }
    public var body: some View {
        VStack(alignment: .leading) {
            Text(model.access.canSend ? "Shared • Can send" : model.access.writable ? "Shared • Can organize" : "Shared • Read")
            if let primary = model.access.primary { Text("From \(primary)").foregroundStyle(.secondary) }
        }
    }
}

struct SharedActivityFeed {
    let rows: [SharedActivity]
    let folderCount: Int

    init(_ history: [SharedActivity], showFolders: Bool = false) {
        folderCount = history.count { $0.kind == "Mailbox" }
        rows = history.reversed().filter { showFolders || $0.kind != "Mailbox" }
    }
}

public struct SharedActivityView: View {
    let model: AccountModel
    @State private var showFolders = false

    public init(model: AccountModel) { self.model = model }

    public var body: some View {
        let history = model.activity
        let feed = SharedActivityFeed(history, showFolders: showFolders)
        List {
            SharedAccessLabel(model: model)
            if feed.folderCount > 0 {
                Toggle("Show folder changes (\(feed.folderCount))", isOn: $showFolders)
            }
            if feed.rows.isEmpty {
                Text(history.isEmpty ? "No recent activity" : "No recent message activity").foregroundStyle(.secondary)
            }
            ForEach(feed.rows) { row in
                let previous = history.last { $0.seq < row.seq && $0.item == row.item && $0.kind == row.kind }
                let author = row.displayActor(in: history)
                DisclosureGroup {
                    LabeledContent(row.kind == "Mailbox" ? "Folder ID" : (row.kind == "EmailSubmission" ? "Submission ID" : "Message ID"), value: row.item)
                    if let old = row.previousDraftID { LabeledContent("Previous message ID", value: old) }
                    if let message = row.detail?.email_id { LabeledContent("Message ID", value: message) }
                    if author.hasPrefix("agent:") { LabeledContent("Agent", value: author) }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.summary(after: previous))
                        if let title = title(for: row) { Text(verbatim: title).lineLimit(2) }
                        Text(SharedNotePresentation.author(author, me: model.access.collaborationMemberId, showKey: false))
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text(Date(timeIntervalSince1970: Double(row.at) / 1000), format: .dateTime.month().day().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func title(for row: SharedActivity) -> String? {
        if row.kind == "Mailbox" {
            return model.mailboxes.first { $0.id == row.item }?.displayName(among: model.mailboxes)
        }
        guard row.kind == "Email", row.detail?.keywords?.contains("$draft") == true else { return nil }
        return model.drafts.first {
            $0.serverEmailId == row.item && $0.syncedRevision == $0.revision && !$0.subject.isEmpty
        }?.subject
    }
}
