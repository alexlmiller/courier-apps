import Foundation
import MailCore
import SwiftUI

enum SharedNotePresentation {
    /// Member IDs are directory identifiers. Never infer authors from the body of a comment.
    static func author(_ actor: String, me: String?, showKey: Bool = true) -> String {
        let parts = actor.split(separator: ":")
        guard parts.count >= 2 else { return actor == "server" ? "Courier" : actor }
        let person = String(parts[1])
        if parts[0] == "member" { return person == me ? "You" : person.capitalized }
        guard parts[0] == "agent" else { return actor }
        let owner = person == me ? "Your agent" : "\(person.capitalized)’s agent"
        if showKey, parts.count == 4, parts[2] == "key" { return owner + " · " + parts[3] }
        return owner
    }

    // draftBy identifies who saved the current version, which can change on every edit.
    static func draft(_ actor: String, me: String?) -> String {
        author(actor, me: me, showKey: false) + " saved the latest draft"
    }

    /// Only a standalone @member can tag someone. Pasted email addresses are ordinary text.
    static func mentions(in body: String, members: [String]) -> [String] {
        let words = body.split { $0.isWhitespace || ",;!?()[]{}".contains($0) }
        let tags = words.compactMap { word -> String? in
            guard word.first == "@" else { return nil }
            var name = word.dropFirst()
            if name.last == "." || name.last == ":" { name = name.dropLast() }
            return name.lowercased()
        }
        return Set(tags).intersection(members).sorted()
    }

    static func attention(_ thread: CollaborationThread, compact: Bool) -> String? {
        if thread.needsYou { return compact ? "Tagged you" : "You’re tagged" }
        if thread.unseenByAnyone { return compact ? "Unseen" : "No one has seen the latest message" }
        return nil
    }
}

struct SharedRowAttention: View, Equatable {
    let model: AccountModel
    let threadId: String

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.threadId == rhs.threadId
    }

    var body: some View {
        if let thread = model.collaboration[threadId] {
            if let text = SharedNotePresentation.attention(thread, compact: true) {
                Text(text).fontWeight(.semibold).foregroundStyle(Theme.label)
                    .lineLimit(1).fixedSize()
                    .accessibilityLabel(SharedNotePresentation.attention(thread, compact: false) ?? text)
            } else if thread.replyBy != nil {
                Image(systemName: "arrowshape.turn.up.left").foregroundStyle(Theme.secondary)
                    .accessibilityLabel("Replied")
            } else if !thread.notes.isEmpty {
                Image(systemName: "note.text").foregroundStyle(Theme.secondary)
                    .accessibilityLabel("Internal notes")
            }
        }
    }
}

/// Kept outside the external compose view. The parent keys this editor by local account and thread.
struct SharedThreadNotes: View {
    let model: AccountModel
    let threadId: String
    @State private var text = ""
    @State private var expanded: Bool?
    @State private var working = false
    @State private var error: String?

    private var thread: CollaborationThread? { model.collaboration[threadId] }
    private var notes: [CollaborationNote] { thread?.notes ?? [] }
    private var me: String? { model.access.collaborationMemberId }
    private var open: Bool { expanded ?? (thread?.needsYou == true || notes.contains(where: { $0.failed })) }
    private var tags: [String] { SharedNotePresentation.mentions(in: text, members: model.collaborationMembers) }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var tooLong: Bool { trimmed.utf8.count > 4096 || tags.count > 16 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let thread {
                if let attention = SharedNotePresentation.attention(thread, compact: false) {
                    Text(attention).fontWeight(.semibold).foregroundStyle(Theme.label)
                }
                if let actor = thread.replyBy {
                    Label(SharedNotePresentation.author(actor, me: me, showKey: false) + " replied",
                          systemImage: "arrowshape.turn.up.left")
                }
                if let actor = thread.draftBy {
                    Label(SharedNotePresentation.draft(actor, me: me), systemImage: "pencil")
                }
            }
            Button {
                expanded = !open
            } label: {
                HStack {
                    Image(systemName: "lock")
                    Text("Internal notes").fontWeight(.semibold)
                    if !notes.isEmpty { Text(String(notes.count) + (thread?.hasOlderNotes == true ? "+" : "")) }
                    Spacer()
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                if thread?.hasOlderNotes == true {
                    Button("Show earlier notes") {
                        perform("Couldn’t load earlier notes.") { try await model.loadOlderNotes(threadId: threadId) }
                    }.disabled(working)
                }
                ForEach(notes) { note in noteRow(note) }
                if model.access.canPostNote { editor }
                if let error { Text(error).foregroundStyle(Theme.danger) }
            } else if let note = notes.last {
                Text(SharedNotePresentation.author(note.author, me: me, showKey: false) + " · " + note.body)
                    .foregroundStyle(Theme.secondary).lineLimit(1)
            }
        }
        .scaledFont(14).foregroundStyle(Theme.ink).padding(14)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 12))
        #if os(iOS)
        .padding(.horizontal, 20)
        #endif
        .onChange(of: thread?.latestMentionId) { _, newValue in
            if newValue != nil { expanded = true }
        }
    }

    private func noteRow(_ note: CollaborationNote) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider()
            HStack {
                Text(SharedNotePresentation.author(note.author, me: me)).fontWeight(.semibold)
                Spacer()
                Text(Date(timeIntervalSince1970: Double(note.at) / 1000), format: .dateTime.month().day().hour().minute())
                    .font(.caption).foregroundStyle(Theme.secondary)
            }
            Text(verbatim: note.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if !note.mentions.isEmpty {
                Text("Tagged " + note.mentions.map { "@" + $0 }.joined(separator: ", "))
                    .font(.caption).foregroundStyle(Theme.label)
            }
            if note.pending { Text("Waiting to sync").font(.caption).foregroundStyle(Theme.secondary) }
            if note.failed {
                HStack {
                    Text("Couldn’t post").foregroundStyle(Theme.danger)
                    if model.access.canPostNote {
                        Button("Retry") { perform("Couldn’t retry.") { try await model.retryNote(note) } }
                    }
                    Button("Discard") { perform("Couldn’t discard.") { try await model.discardNote(note) } }
                }
                .disabled(working)
            }
        }
    }

    private var mentionQuery: String? {
        guard let last = text.split(omittingEmptySubsequences: false, whereSeparator: \.isWhitespace).last,
              last.hasPrefix("@") else { return nil }
        return String(last.dropFirst()).lowercased()
    }

    private var mentionCandidates: [String] {
        guard let q = mentionQuery else { return [] }
        return model.collaborationMembers.filter { member in
            !tags.contains(member) && (q.isEmpty || member.lowercased().hasPrefix(q))
        }
    }

    private func insertMention(_ member: String) {
        if let at = text.lastIndex(of: "@") {
            text = String(text[..<at]) + "@\(member) "
        } else {
            if !text.isEmpty, text.last?.isWhitespace != true { text += " " }
            text += "@\(member) "
        }
    }

    private func submitNote() {
        guard !trimmed.isEmpty, !tooLong, !working else { return }
        let body = trimmed, members = tags
        perform("Couldn’t save this note. Check the mentions and try again.") {
            try await model.postNote(threadId: threadId, body: body, mentions: members)
            text = ""
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Add an internal note", text: $text, axis: .vertical)
                .lineLimit(1...6).textFieldStyle(.plain).scaledFont(16)
                .padding(10).background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.edge, lineWidth: 1))
                #if os(macOS)
                .onKeyPress(.return) {
                    if NSEvent.modifierFlags.contains(.command) {
                        submitNote()
                        return .handled
                    }
                    return .ignored
                }
                #endif
            if !mentionCandidates.isEmpty {
                HStack(spacing: 6) {
                    ForEach(mentionCandidates.prefix(6), id: \.self) { member in
                        Button("@" + member) { insertMention(member) }
                            .buttonStyle(.plain)
                            .scaledFont(12, weight: .medium)
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    }
                }
            }
            if !tags.isEmpty {
                Text("Tagging " + tags.map { "@" + $0 }.joined(separator: ", "))
                    .foregroundStyle(Theme.label).font(.caption)
            }
            if tooLong { Text("Use up to 4,096 bytes and 16 tags.").foregroundStyle(Theme.danger) }
            HStack {
                if !model.collaborationMembers.isEmpty {
                    Menu {
                        ForEach(model.collaborationMembers, id: \.self) { id in
                            Button("@" + id) {
                                if !text.isEmpty, text.last?.isWhitespace != true { text += " " }
                                text += "@" + id + " "
                            }.disabled(tags.contains(id))
                        }
                    } label: { Label("Mention", systemImage: "at").foregroundStyle(Theme.secondary) }
                        .fixedSize()
                }
                Spacer()
                Button(action: submitNote) {
                    HStack(spacing: 6) {
                        Text("Post note")
                        #if os(macOS)
                        ButtonKey("⌘↩", dark: true)
                        #endif
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(trimmed.isEmpty || tooLong)
            }
        }.disabled(working)
    }

    private func perform(_ failure: String, action: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        working = true
        error = nil
        Task { @MainActor in
            defer { working = false }
            do { try await action() }
            catch { self.error = failure }
        }
    }
}
