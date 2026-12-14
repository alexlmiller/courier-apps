#if os(iOS)
import MailCore
import SwiftUI
import UIKit
import UserNotifications
import UserNotificationsUI

/// The long-press card (design.md "Push"): courier's own drawing of the alert above its buttons, in place of iOS's
/// copy of the text. Like the service extension it never opens the database: a mail card fetches its one message with
/// the stored token, and shows the alert's own text when that fails.
@objc(NotificationViewController)
final class NotificationViewController: UIViewController, UNNotificationContentExtension {
    private let card = CardModel()
    private var host: UIHostingController<CardView>?

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: CardView(model: card))
        host.view.backgroundColor = .clear
        host.sizingOptions = [.preferredContentSize]
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        self.host = host
    }

    override func preferredContentSizeDidChange(forChildContentContainer container: any UIContentContainer) {
        super.preferredContentSizeDidChange(forChildContentContainer: container)
        preferredContentSize = CGSize(width: view.bounds.width, height: container.preferredContentSize.height)
    }

    private var fetch: Task<Void, Never>?

    /// iOS can call this again on a card already showing, when another alert of its group arrives: the earlier fetch
    /// is cancelled and its result, keyed by request, never lands on the newer card.
    func didReceive(_ notification: UNNotification) {
        let c = notification.request.content
        let request = notification.request.identifier
        fetch?.cancel()
        card.show(Card(content: c, date: notification.date), request: request)
        guard let payload = AlertPayload(userInfo: c.userInfo), EventAlertPayload(userInfo: c.userInfo) == nil,
              payload.kind != .code, payload.kind != .link, payload.kind != .invite, !payload.isTest else { return }
        fetch = Task { [card] in
            guard let full = await Self.fetch(payload), !Task.isCancelled else { return }
            card.fill(full, request: request)
        }
    }

    /// The message from its one account with alerts on, with the token as stored; nil on any doubt, including the
    /// account's alerts turned off, removed or made ambiguous while the fetch ran.
    static func fetch(_ payload: AlertPayload) async -> AlertCard? {
        func entry() -> PushDirectory.Entry? {
            let entries = PushDirectory.load().entries(for: payload)
            guard entries.count == 1, let entry = entries.first, entry.alerts,
                  payload.localAccountId == nil || payload.localAccountId == entry.id else { return nil }
            return entry
        }
        guard let before = entry(), let cred = PushDirectory.credential(for: before.credentialId) else { return nil }
        let transport = URLSessionTransport()
        defer { transport.invalidate() }
        let full = try? await before.client(credential: cred, transport: transport).alertCard(emailId: payload.emailId)
        guard let after = entry(), after.id == before.id else { return nil }
        return full
    }
}

/// What the card draws, from the alert itself until the message arrives.
struct Card {
    enum Kind: Equatable { case mail, code(String), link(URL?), event, invite }
    var kind: Kind
    var title: String
    var subtitle: String
    var body: String
    var sender: String?
    var address: String?
    var text: String?
    var attachments: [String] = []
    var facts: [KeyFactDTO] = []
    var start: Date?
    var end: Date?
    var color: UInt32 = AlertAvatar.calendarDefault
    var conflicts: [(title: String, start: Date)] = []
    var arrived: Date


    /// The event's own title, for an invitation (the service extension keeps it; the subtitle has more in it).
    var eventTitle: String?

    init(content c: UNNotificationContent, date: Date) {
        title = c.title
        subtitle = c.subtitle
        body = c.body
        arrived = date
        eventTitle = c.userInfo["eventTitle"] as? String
        if let e = EventAlertPayload(userInfo: c.userInfo) {
            kind = .event
            start = e.start
            end = e.end
            color = e.calendarColor.flatMap(AlertAvatar.rgb) ?? AlertAvatar.calendarDefault
            return
        }
        let p = AlertPayload(userInfo: c.userInfo)
        // As the alert names the sender: a display name passing as another address shows the address.
        if let from = p?.from {
            sender = EmailAddress(name: p?.fromName, email: from).displayName
        } else {
            sender = p?.fromName.flatMap { $0.contains("@") ? nil : $0 }
        }
        address = p?.from
        switch p?.kind {
        // A code alert whose code the push didn't carry reads as mail, not its title in the code's type.
        case .code: kind = p?.code.map { .code($0) } ?? .mail
        case .link: kind = .link(p?.link)
        case .invite:
            kind = .invite
            start = p?.inviteStart
            end = p?.inviteEnd
            conflicts = p?.conflicts ?? []
        default: kind = .mail
        }
    }
}

@MainActor @Observable
final class CardModel {
    var card: Card?
    private var request: String?

    func show(_ c: Card, request: String) {
        card = c
        self.request = request
    }

    func fill(_ full: AlertCard, request: String) {
        guard request == self.request, var c = card else { return }
        c.sender = full.from?.displayName ?? c.sender
        c.address = full.from?.email ?? c.address
        c.text = full.text.isEmpty ? nil : full.text
        c.attachments = full.attachments
        c.facts = full.keyFacts.filter { $0.confidence == nil && ["date", "total", "tracking", "order", "deadline", "amount"].contains($0.kind) }
        card = c
    }
}

/// One column on a compact width; two on a regular one (the open Duo, if iOS gives the card the inner screen's width).
struct CardView: View {
    let model: CardModel
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        Group {
            if let card = model.card {
                if sizeClass == .regular, Self.hasSide(card) {
                    HStack(alignment: .top, spacing: 20) {
                        main(card).frame(maxWidth: .infinity, alignment: .leading)
                        side(card).frame(width: 260, alignment: .leading)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        main(card)
                        side(card)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The side column has something to show: no empty 260 pt column beside the text.
    static func hasSide(_ c: Card) -> Bool {
        switch c.kind {
        case .event, .invite: c.start != nil
        case .mail: !c.facts.isEmpty
        default: false
        }
    }

    @ViewBuilder private func main(_ c: Card) -> some View {
        switch c.kind {
        case .code(let code):
            VStack(alignment: .leading, spacing: 6) {
                Text(SignInCode.spaced(code)).font(.system(size: 40, weight: .semibold, design: .monospaced)).minimumScaleFactor(0.5).lineLimit(1)
                Text([c.sender, c.arrived.formatted(date: .omitted, time: .shortened)].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        case .link(let url):
            VStack(alignment: .leading, spacing: 6) {
                Text(url?.host() ?? c.title).font(.title2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.6)
                if let url { Text(url.absoluteString).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(3) }
                Text(c.title).font(.subheadline).foregroundStyle(.secondary)
            }
        case .event, .invite:
            VStack(alignment: .leading, spacing: 4) {
                Text(c.kind == .invite ? c.eventTitle ?? c.subtitle : c.title)
                    .font(.headline)
                if c.kind == .invite { Text(c.title).font(.subheadline).foregroundStyle(.secondary) }
                if let start = c.start {
                    Text(EventAlertText.day(start, c.end)).font(.subheadline)
                }
                Text(c.body).font(.subheadline).foregroundStyle(.secondary)
            }
        case .mail:
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(c.sender ?? c.title).font(.headline).lineLimit(1)
                    if let a = c.address { Text(a).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                // With no preview the alert's subject is its body: kept as the subject once the text arrives.
                let subject = c.subtitle.isEmpty ? (c.text == nil ? "" : c.body) : c.subtitle
                if !subject.isEmpty { Text(subject).font(.subheadline.weight(.semibold)) }
                Text(c.text ?? c.body).font(.subheadline).lineLimit(15).fixedSize(horizontal: false, vertical: true)
                if !c.attachments.isEmpty {
                    Label(c.attachments.joined(separator: ", "), systemImage: "paperclip")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    @ViewBuilder private func side(_ c: Card) -> some View {
        switch c.kind {
        case .event, .invite:
            if let start = c.start { DayStrip(start: start, end: c.end, color: c.color, conflicts: c.conflicts) }
        case .mail where !c.facts.isEmpty:
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(c.facts.prefix(4).enumerated()), id: \.offset) { _, f in
                    Text(f.value).font(.caption.weight(.medium)).padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color(.secondarySystemFill), in: Capsule())
                }
            }
        default:
            EmptyView()
        }
    }
}

/// Three hours of the day around the event: the event in its calendar's color, anything it overlaps in red.
struct DayStrip: View {
    let start: Date
    let end: Date?
    let color: UInt32
    let conflicts: [(title: String, start: Date)]

    private var from: Date {
        let cal = Calendar.current
        let hour = cal.dateInterval(of: .hour, for: start)?.start ?? start
        return hour.addingTimeInterval(-3600)
    }

    private let hourHeight: CGFloat = 36
    private let span: TimeInterval = 3 * 3600
    private func y(_ d: Date) -> CGFloat { CGFloat(d.timeIntervalSince(from) / 3600) * hourHeight }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(0..<4, id: \.self) { i in
                let t = from.addingTimeInterval(Double(i) * 3600)
                HStack(spacing: 6) {
                    Text(t.formatted(.dateTime.hour())).font(.caption2).foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
                    Rectangle().fill(Color(.separator)).frame(height: 0.5)
                }
                .offset(y: CGFloat(i) * hourHeight - 6)
            }
            let e = min(end ?? start.addingTimeInterval(1800), from.addingTimeInterval(span))
            RoundedRectangle(cornerRadius: 5).fill(Color(rgb: color).opacity(0.85))
                .frame(height: max(14, y(e) - y(start)))
                .padding(.leading, 42)
                .offset(y: y(start))
            ForEach(Array(conflicts.prefix(2).enumerated()), id: \.offset) { _, c in
                RoundedRectangle(cornerRadius: 5).strokeBorder(.red, lineWidth: 1.5)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color(.systemBackground)).overlay(RoundedRectangle(cornerRadius: 5).fill(.red.opacity(0.12))))
                    .overlay(alignment: .leading) { Text(c.title).font(.caption2).foregroundStyle(.red).padding(.leading, 6) }
                    .frame(height: 18)
                    .padding(.leading, 70)
                    // One that began before the strip, or starts after it, sits at its edge instead of out of sight.
                    .offset(y: min(max(0, y(c.start)), 3 * hourHeight - 18))
            }
        }
        .padding(.top, 8)
        .frame(height: 3 * hourHeight + 12, alignment: .top)
        .clipped()
        .accessibilityHidden(true)
    }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(red: Double((rgb >> 16) & 0xff) / 255, green: Double((rgb >> 8) & 0xff) / 255, blue: Double(rgb & 0xff) / 255)
    }
}
#endif
