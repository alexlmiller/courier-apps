import MailCore
import SwiftUI

/// Drafts kept on this device with no server copy yet, at the top of Drafts, so every draft is in one list: those
/// with a server copy are the mailbox's own rows. A row opens the draft; the trash deletes it, with Undo.
public struct LocalDraftsList: View {
    let model: AccountModel
    /// Opens a draft in the composer. Passed in: the iPhone hosts this in a list cell, outside the app's environment.
    let open: (Draft) -> Void

    public init(model: AccountModel, open: @escaping (Draft) -> Void) {
        self.model = model
        self.open = open
    }

    public var body: some View {
        VStack(spacing: 0) {
            ForEach(model.localDrafts) { d in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Button { open(d) } label: { row(d) }
                        .buttonStyle(.plain)
                    Button { model.deleteDraft(d) } label: {
                        Image(systemName: "trash").scaledFont(13).foregroundStyle(Theme.secondary)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete draft")
                    #if os(macOS)
                    .help("Delete draft")
                    #endif
                }
                .contextMenu {
                    Button("Delete Draft", systemImage: "trash", role: .destructive) { model.deleteDraft(d) }
                }
                Rectangle().fill(Theme.rowRule).frame(height: 1)
            }
        }
    }

    private func row(_ d: Draft) -> some View {
        let to = d.to.map(ComposerSession.firstName).joined(separator: ", ")
        let text = d.body.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix(">") }
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(to.isEmpty ? "No recipients" : to).scaledFont(15, weight: .semibold).foregroundStyle(Theme.ink).lineLimit(1)
                Spacer(minLength: 8)
                Text(RowDate.format(d.updatedAt)).scaledFont(13).foregroundStyle(Theme.secondary)
            }
            Text("\(Text(d.subject.isEmpty ? "(no subject)" : d.subject).foregroundStyle(Theme.ink))  \(Text(text.map(String.init) ?? "").foregroundStyle(Theme.secondary))")
                .scaledFont(14).lineLimit(1)
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
