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
    let onOpenThread: ((String) -> Void)?
    @State private var showFolders = false

    public init(model: AccountModel, onOpenThread: ((String) -> Void)? = nil) {
        self.model = model
        self.onOpenThread = onOpenThread
    }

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
                let threadId = threadId(for: row)
                DisclosureGroup {
                    if let threadId, let onOpenThread {
                        Button("Open conversation") { onOpenThread(threadId) }
                            .foregroundStyle(Theme.accent)
                    }
                    LabeledContent(row.kind == "Mailbox" ? "Folder ID" : (row.kind == "EmailSubmission" ? "Submission ID" : "Message ID"), value: row.item)
                    if let old = row.previousDraftID { LabeledContent("Previous message ID", value: old) }
                    if let message = row.detail?.email_id { LabeledContent("Message ID", value: message) }
                    if author.hasPrefix("agent:") { LabeledContent("Agent", value: author) }
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.summary(after: previous))
                            if let title = title(for: row) { Text(verbatim: title).lineLimit(2) }
                            Text(SharedNotePresentation.author(author, me: model.access.collaborationMemberId, showKey: false))
                                .font(.subheadline).foregroundStyle(.secondary)
                            Text(Date(timeIntervalSince1970: Double(row.at) / 1000), format: .dateTime.month().day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        if let threadId, let onOpenThread {
                            Button {
                                onOpenThread(threadId)
                            } label: {
                                Image(systemName: "arrow.up.right.square")
                                    .foregroundStyle(Theme.accent)
                            }
                            .buttonStyle(.plain)
                            .help("Open conversation")
                            .accessibilityLabel("Open conversation")
                        }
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

    private func threadId(for row: SharedActivity) -> String? {
        let emailId: String? = row.detail?.email_id ?? (row.kind == "Email" ? row.item : nil)
        guard let emailId, !emailId.isEmpty else { return nil }
        return (try? model.context.mail.read { db in
            try String.fetchOne(db, sql: "SELECT thread_id FROM email WHERE id = ?", arguments: [emailId])
        }) ?? nil
    }
}
