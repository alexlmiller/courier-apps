import Foundation
import MailCore
import OSLog
import UserNotifications

/// The extension and the running Mac authenticate the same envelope. Never take
/// actions, routing IDs or preview text from outside the encrypted payload.
public struct PushEnvelope: Hashable, Sendable {
    private let recipient: String
    private let ephemeral: String
    private let sealed: String
    private static let log = Logger(subsystem: CourierBuild.baseID, category: "PushEnvelope")

    public static func isWrapped(_ info: [AnyHashable: Any]) -> Bool {
        info["recipient"] != nil || info["ephemeral"] != nil || info["sealed"] != nil
    }

    public init?(_ info: [AnyHashable: Any]) {
        guard let recipient = info["recipient"] as? String, let ephemeral = info["ephemeral"] as? String,
              let sealed = info["sealed"] as? String else { return nil }
        self.recipient = recipient
        self.ephemeral = ephemeral
        self.sealed = sealed
    }

    public var userInfo: [String: String] { ["recipient": recipient, "ephemeral": ephemeral, "sealed": sealed] }

    public func isRecent(for account: String, delivered: Date, now: Date = Date()) -> Bool {
        (0...120).contains(now.timeIntervalSince(delivered)) && recipient == PushCrypto.recipient(account)
    }

    public func open(into content: UNMutableNotificationContent, directory: PushDirectory) -> Bool {
        open(into: content, directory: directory) { id in
            try PushCrypto.open(userInfo, service: CourierBuild.baseID, account: id)
        }
    }

    func open(into content: UNMutableNotificationContent, directory: PushDirectory,
              decrypt: (String) throws -> [String: Any]) -> Bool {
        let matches = directory.accounts.filter { PushCrypto.recipient($0.id) == recipient }
        guard !directory.unreadable, matches.count == 1, let entry = matches.first,
              entry.retiredUntil == nil, entry.alerts else {
            Self.log.notice("No unique enabled push recipient")
            return false
        }
        guard var info = try? decrypt(entry.id) else {
            Self.log.error("Unable to open encrypted push")
            return false
        }
        guard info["accountId"] as? String == entry.serverAccountId,
              let device = info["deviceId"] as? String, !device.isEmpty, entry.deviceId == device,
              !Self.isWrapped(info),
              let aps = info["aps"] as? [String: Any], let text = aps["alert"] as? [String: String] else {
            Self.log.notice("Invalid push payload or stale registration")
            return false
        }
        info["localAccountId"] = entry.id
        info["test"] = nil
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
        return true
    }

    /// Match the current registration again before granting any mailbox actions.
    public static func place(_ payload: AlertPayload, in content: UNMutableNotificationContent, directory: PushDirectory,
                             access: MailboxAccess? = nil) -> Bool {
        let entries = directory.entries(for: payload)
        guard entries.count == 1, let entry = entries.first, entry.alerts, entry.retiredUntil == nil,
              payload.localAccountId == nil || payload.localAccountId == entry.id else { return false }
        content.categoryIdentifier = entry.category(for: payload, access: access)
        content.threadIdentifier = payload.group(local: entry.id)
        var info = content.userInfo
        info["localAccountId"] = entry.id
        content.userInfo = info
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
        }
        return true
    }
}
