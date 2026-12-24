import MailCore
import SwiftUI

/// Opening a linked email must never select, fetch, or mark its entire conversation read.
/// Keep the normal message renderer, remote-image policy and attachment controls.
struct OrderMessageReader: View {
    let model: AccountModel
    let item: OrderRollup
    let event: PurchaseOrder.Message
    @Environment(AppState.self) private var app
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var message: MessageSummary?
    @State private var content: MessageBody?
    @State private var images = false
    @State private var expanded = true
    @State private var loading = true
    @State private var contact: Contact?
    private struct Contact: Identifiable {
        let address: EmailAddress
        var id: String { address.email }
    }

    // The sheet may outlive the snapshot that opened it. Follow live read, archive and Trash changes.
    private var current: OrderRollup? {
        model.orders.first { $0.id == item.id && $0.emailIds.contains(event.emailId) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { dismiss() } label: {
                    Label(item.order.displaySeller, systemImage: "chevron.left").lineLimit(1)
                }
                Spacer(minLength: 10)
                if message != nil, model.access.mayMarkRead, let current, !current.trashEmailIds.contains(event.emailId) {
                    let unread = current.unreadEmailIds.contains(event.emailId)
                    Button(unread ? "Mark as read" : "Mark as unread") {
                        model.setOrderMessage(event, read: unread)
                        dismiss()
                    }
                }
            }
            .buttonStyle(.plain)
            .scaledFont(OrderSize.body, weight: .medium).foregroundStyle(Theme.accent)
            .frame(minHeight: OrderSize.hit).padding(.horizontal, 22).padding(.vertical, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(event.subject.isEmpty ? "(no subject)" : event.subject)
                        .scaledFont(22, weight: .semibold, design: Theme.titleDesign).textSelection(.enabled)
                        .padding(.horizontal, 22)
                    if let message {
                        MessageView(message: message, content: content, images: images, open: expanded,
                                    me: model.myAddresses, blocked: !images && content?.html.map(RemoteContent.hasRemoteImages) == true,
                                    loadImages: { images = true },
                                    unsubscribe: { alternative in
                                        if let url = alternative.web, Links.action(url) == .browser(url) { openURL(url) }
                                        else if let mail = alternative.mail { app.compose(mailto: mail) }
                                    },
                                    oneClick: { await model.context.unsubscribe(emailId: event.emailId) },
                                    contact: { contact = Contact(address: $0) },
                                    toggle: { expanded.toggle() }) {
                            if let files = content?.attachments, !files.isEmpty {
                                AttachmentChips(model: model, items: files)
                            }
                            if content?.truncated == true {
                                Label("Message shortened", systemImage: "scissors").font(.caption)
                            }
                            if content == nil && !loading {
                                Label("Rest of message when online", systemImage: "wifi.slash").font(.caption)
                            }
                        }
                        #if os(macOS)
                        .padding(.horizontal, 22)
                        #endif
                    } else if !loading {
                        ContentUnavailableView("Email unavailable", systemImage: "envelope")
                    }
                    if loading { ProgressView().frame(maxWidth: .infinity) }
                }
                .padding(.bottom, 20)
            }
        }
        .background(Theme.ground)
        .foregroundStyle(Theme.ink)
        #if os(macOS)
        .frame(minWidth: 540, idealWidth: 680, minHeight: 420, idealHeight: 600)
        #endif
        .modifier(AttachmentPresenter(model: model))
        .sheet(item: $contact) { person in
            ContactView(model: model, address: person.address) { contact = nil }
        }
        .task(id: event.emailId) { await load() }
    }

    private func load() async {
        defer { loading = false }
        let context = model.context, id = event.emailId, thread = event.threadId
        guard let (summary, cached) = await Task.detached(priority: .userInitiated, operation: {
            try? context.mail.read { db in
                (try db.messages(inThread: thread).first { $0.id == id }, try db.body(id))
            }
        }).value, let summary, summary.orderId == item.id, let current, !Task.isCancelled else { return }
        message = summary
        if !summary.seen, current.unreadEmailIds.contains(id), !current.trashEmailIds.contains(id) {
            model.setOrderMessage(event, read: true, automatic: true)
        }
        content = await Task.detached { cached?.decode() }.value
        guard cached?.isCurrent != true, !Task.isCancelled else { return }
        try? await context.fetchBody(id)
        if !Task.isCancelled, let fetched = await Task.detached(operation: {
            try? context.mail.read { try $0.body(id) }?.decode()
        }).value { content = fetched }
    }
}
