#if os(iOS) || os(macOS)
import Foundation
import MailCore
import PushCrypto
import UserNotifications

/// The Notification Service extension (design.md "Push"): fetches the one message an alert push names and rewrites the
/// alert with its sender, subject and preview, or its sign-in code or link. It never opens the database, and never
/// refreshes a grant. If the fetch fails or time runs out, the server's generic text shows.
@objc(NotificationService)
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private struct Pending {
        var content: UNMutableNotificationContent
        var payload: AlertPayload
        var deliver: (UNNotificationContent) -> Void
        var work: Task<Void, Never>?
    }

    /// The system may call `didReceive` and `serviceExtensionTimeWillExpire` on different threads.
    private let lock = NSLock()
    private var pending: Pending?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else { return contentHandler(request.content) }
        if content.userInfo["recipient"] != nil || content.userInfo["sealed"] != nil || content.userInfo["ephemeral"] != nil {
            let directory = PushDirectory.load()
            guard let recipient = content.userInfo["recipient"] as? String, !directory.unreadable,
                  let entry = directory.accounts.first(where: { PushCrypto.recipient($0.id) == recipient }),
                  entry.retiredUntil == nil, entry.alerts,
                  let info = try? PushCrypto.open(content.userInfo, service: CourierBuild.baseID, account: entry.id),
                  info["accountId"] as? String == entry.serverAccountId,
                  let device = info["deviceId"] as? String, entry.deviceId == device,
                  let aps = info["aps"] as? [String: Any], let text = aps["alert"] as? [String: String] else {
                // An invalid or retired envelope must never supply actions, previews or deep links.
                let generic = UNMutableNotificationContent()
                generic.title = "Courier"
                generic.body = "Open Courier to see what’s new."
                return contentHandler(generic)
            }
            content.userInfo = info
            content.title = text["title"] ?? "Courier"
            content.subtitle = text["subtitle"] ?? ""
            content.body = text["body"] ?? ""
            content.badge = aps["badge"] as? NSNumber
            switch aps["interruption-level"] as? String {
            case "passive": content.interruptionLevel = .passive
            case "time-sensitive": content.interruptionLevel = .timeSensitive
            default: content.interruptionLevel = .active
            }
            content.categoryIdentifier = aps["category"] as? String ?? ""
            content.threadIdentifier = aps["thread-id"] as? String ?? ""
            if let sound = aps["sound"] as? String {
                content.sound = sound == "default" ? .default : UNNotificationSound(named: UNNotificationSoundName(rawValue: sound))
            } else { content.sound = nil }
        }
        if let event = EventAlertPayload(userInfo: content.userInfo) {
            return receiveEvent(event, content: content, deliver: contentHandler)
        }
        guard let payload = AlertPayload(userInfo: content.userInfo) else {
            // From the server but not readable here (ids it had to drop for size): no account to check, so nothing
            // of it shows and it has no buttons.
            if content.userInfo["accountId"] != nil {
                content.categoryIdentifier = ""
                Self.redact(content, kind: .other)
            }
            return contentHandler(content)
        }
        let directory = PushDirectory.load()
        let entries = directory.entries(for: payload)
        let placed = entries.count == 1 && entries[0].alerts
        // Buttons and content only on an alert placed in one account with alerts on.
        content.categoryIdentifier = placed ? entries[0].category(for: payload) : ""
        guard placed else {
            Self.redact(content, kind: payload.kind)
            return contentHandler(content)
        }
        let entry = entries[0]
        content.threadIdentifier = payload.group(local: entry.id)
        var info = content.userInfo
        info["localAccountId"] = entry.id
        content.userInfo = info
        // When the server already populated the notification with sender, subject, preview, and any sure code/link,
        // deliver immediately without needing a JMAP fetch or an unexpired OAuth access token.
        if payload.enriched {
            let account = directory.accounts.filter { $0.retiredUntil == nil }.count > 1 ? entry.name : nil
            if payload.kind == .invite {
                let t = AlertText.invitation(title: content.title, subtitle: content.subtitle, body: content.body, payload: payload,
                                             account: account)
                // The long-press card shows the event's title on its own line.
                content.userInfo["eventTitle"] = content.subtitle
                content.subtitle = t.subtitle
                content.body = t.body
            } else if let account {
                content.subtitle = content.subtitle.isEmpty ? account : "\(account) · \(content.subtitle)"
            }
            return contentHandler(Self.decorated(content, payload))
        }
        lock.withLock { pending = Pending(content: content, payload: payload, deliver: contentHandler) }
        let work = Task { [weak self] in
            let filled = await Self.fill(payload)
            self?.finish(filled)
        }
        // Expired already: nothing will cancel the work but this.
        let live = lock.withLock { () -> Bool in
            guard pending != nil else { return false }
            pending?.work = work
            return true
        }
        if !live { work.cancel() }
    }

    #if os(iOS)
    /// The alert with its avatar: the sender's monogram, or for an invitation the event's date tile.
    static func decorated(_ content: UNMutableNotificationContent, _ payload: AlertPayload) -> UNNotificationContent {
        if payload.kind == .invite, let start = payload.inviteStart {
            return AlertArt.communicate(content, avatar: .dateTile(start: start, color: nil), name: content.title, email: nil, person: false)
        }
        guard payload.from != nil || payload.fromName != nil else { return content }
        // A code or link alert isn't from a person: no address for Contacts to match and rename it by, no donation.
        let person = payload.kind != .code && payload.kind != .link
        return AlertArt.communicate(content, avatar: .monogram(name: payload.fromName, email: payload.from), name: content.title,
                                    email: person ? payload.from : nil, person: person)
    }

    /// An event alert with the event's date tile in its calendar's color.
    static func decorated(_ content: UNMutableNotificationContent, _ payload: EventAlertPayload) -> UNNotificationContent {
        AlertArt.communicate(content, avatar: .dateTile(start: payload.start, color: payload.calendarColor), name: content.title,
                             email: nil, person: false)
    }

    #else
    static func decorated(_ content: UNMutableNotificationContent, _ payload: AlertPayload) -> UNNotificationContent { content }
    static func decorated(_ content: UNMutableNotificationContent, _ payload: EventAlertPayload) -> UNNotificationContent { content }
    #endif

    private static func redact(_ content: UNMutableNotificationContent, kind: AlertKind) {
        content.title = switch kind {
        case .code: "Sign-in code"
        case .link: "Sign-in link"
        case .invite: "Invitation"
        default: "New mail"
        }
        content.subtitle = ""
        content.body = ""
        content.threadIdentifier = ""
        content.userInfo = Self.bare(content.userInfo)
    }

    /// Only what says which account an alert is for: nothing of the message or event stays.
    static func bare(_ info: [AnyHashable: Any]) -> [AnyHashable: Any] {
        info.filter { ["accountId", "kind", "deviceId"].contains($0.key as? String ?? "") }
    }

    override func serviceExtensionTimeWillExpire() {
        finish(nil)
        finishEvent(nil)
    }

    // MARK: Event alerts

    private struct PendingEvent {
        var content: UNMutableNotificationContent
        var payload: EventAlertPayload
        var deliver: (UNNotificationContent) -> Void
        var work: Task<Void, Never>?
    }

    private var pendingEvent: PendingEvent?

    /// An event alert (calendar.md "Event alerts"): the one resource it names, fetched over CalDAV, gives the title,
    /// time, place and Join. Buttons only on an alert placed in one account with alerts on.
    private func receiveEvent(_ payload: EventAlertPayload, content: UNMutableNotificationContent, deliver: @escaping (UNNotificationContent) -> Void) {
        let directory = PushDirectory.load()
        let entries = directory.entries(for: payload)
        let placed = entries.count == 1 && entries[0].alerts
        content.categoryIdentifier = placed ? AlertCategory.event : ""
        guard placed else {
            content.title = "Event"
            content.subtitle = ""
            content.body = ""
            content.threadIdentifier = ""
            content.userInfo = Self.bare(content.userInfo)
            return deliver(content)
        }
        var info = content.userInfo
        info["localAccountId"] = entries[0].id
        content.userInfo = info
        content.threadIdentifier = "\(entries[0].id)/calendar"
        // A newer server writes the whole alert: only the local time is added, and nothing is fetched.
        if payload.title != nil {
            let account = directory.accounts.filter { $0.retiredUntil == nil }.count > 1 ? entries[0].name : nil
            let text = EventAlertText.served(payload, subtitle: content.subtitle, body: content.body, account: account)
            content.title = text.title
            content.subtitle = text.subtitle
            content.body = text.body
            content.categoryIdentifier = EventAlertPayload.category(join: payload.join, location: payload.location)
            return deliver(Self.decorated(content, payload))
        }
        lock.withLock { pendingEvent = PendingEvent(content: content, payload: payload, deliver: deliver) }
        let work = Task { [weak self] in
            let filled = await Self.fill(payload)
            self?.finishEvent(filled)
        }
        let live = lock.withLock { () -> Bool in
            guard pendingEvent != nil else { return false }
            pendingEvent?.work = work
            return true
        }
        if !live { work.cancel() }
    }

    private func finishEvent(_ filled: (text: EventAlertText, payload: EventAlertPayload)?) {
        let taken = lock.withLock { () -> PendingEvent? in
            defer { pendingEvent = nil }
            return pendingEvent
        }
        guard let taken else { return }
        taken.work?.cancel()
        let content = taken.content
        if let (text, payload) = filled {
            content.title = text.title
            content.subtitle = text.subtitle
            content.body = text.body
            content.categoryIdentifier = EventAlertPayload.category(join: payload.join, location: payload.location)
            var info = content.userInfo
            for (k, v) in payload.userInfo { info[k] = v }
            content.userInfo = info
            return taken.deliver(Self.decorated(content, payload))
        } else if !Self.placed(taken.payload) {
            content.categoryIdentifier = ""
        }
        taken.deliver(content)
    }

    static func placed(_ payload: EventAlertPayload) -> Bool {
        let entries = PushDirectory.load().entries(for: payload)
        return entries.count == 1 && entries[0].alerts
    }

    static func fill(_ payload: EventAlertPayload) async -> (text: EventAlertText, payload: EventAlertPayload)? {
        let directory = PushDirectory.load()
        let entries = directory.entries(for: payload)
        guard entries.count == 1, let entry = entries.first, entry.alerts, !Task.isCancelled,
              let cred = PushDirectory.credential(for: entry.id) else { return nil }
        let transport = URLSessionTransport()
        defer { transport.invalidate() }
        guard let events = try? await entry.calDAV(credential: cred, transport: transport).resource(payload.eventHref),
              let event = EventAlertEvent.pick(events, for: payload) else { return nil }
        let now = PushDirectory.load().entries(for: payload)
        guard now.count == 1, now[0].id == entry.id, now[0].alerts, !Task.isCancelled else { return nil }
        let text = EventAlertText(event: event, account: directory.accounts.filter { $0.retiredUntil == nil }.count > 1 ? entry.name : nil)
        var p = payload
        p.enriched = true
        p.localAccountId = entry.id
        p.join = event.join
        p.location = event.location
        p.end = event.end
        return (text, p)
    }

    private func finish(_ filled: (text: AlertText, payload: AlertPayload)?) {
        let taken = lock.withLock { () -> Pending? in
            defer { pending = nil }
            return pending
        }
        guard let taken else { return }
        taken.work?.cancel()
        let content = taken.content
        if let (text, payload) = filled {
            content.title = text.title
            content.subtitle = text.subtitle
            content.body = text.body
            if let local = payload.localAccountId {
                content.threadIdentifier = payload.group(local: local)
            }
            var info = content.userInfo
            for (k, v) in payload.userInfo { info[k] = v }
            content.userInfo = info
            return taken.deliver(Self.decorated(content, payload))
        } else if !Self.placed(taken.payload) {
            // The list changed while the message was fetched: the generic alert can't be placed, so it has no buttons.
            content.categoryIdentifier = ""
        }
        taken.deliver(content)
    }

    /// The one account the push is for: the registration it names, or the only account whose server uses its
    /// account id. When two could be, it can't be told which (their servers may share message ids too), so the
    /// server's generic text shows and the alert names no account.
    /// Whether the push is surely one account's, with its alerts on.
    static func placed(_ payload: AlertPayload) -> Bool {
        let entries = PushDirectory.load().entries(for: payload)
        return entries.count == 1 && entries[0].alerts
    }

    static func fill(_ payload: AlertPayload) async -> (text: AlertText, payload: AlertPayload)? {
        let directory = PushDirectory.load()
        let entries = directory.entries(for: payload)
        // One with alerts off counts toward the match, so its late push is never filled in as another's.
        guard entries.count == 1 else { return nil }
        for entry in entries where entry.alerts {
            guard !Task.isCancelled, let cred = PushDirectory.credential(for: entry.credentialId) else { continue }
            let transport = URLSessionTransport()
            defer { transport.invalidate() }
            let client = entry.client(credential: cred, transport: transport)
            guard let message = try? await client.alertMessage(emailId: payload.emailId) else { continue }
            // The list as it is now: alerts turned off, the account removed or another added meanwhile shows nothing
            // of the message.
            let now = PushDirectory.load().entries(for: payload)
            guard now.count == 1, now[0].id == entry.id, now[0].alerts, !Task.isCancelled else { return nil }
            let text = AlertText(kind: payload.kind, message: message, account: directory.accounts.filter { $0.retiredUntil == nil }.count > 1 ? entry.name : nil)
            var p = payload
            p.code = text.code
            p.link = text.link
            p.enriched = true
            p.localAccountId = entry.id
            p.from = message.from?.email
            p.fromName = message.from?.name
            return (text, p)
        }
        return nil
    }
}
#endif
