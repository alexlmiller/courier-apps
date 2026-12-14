#if os(iOS)
import Intents
import MailCore
import UIKit
import UserNotifications

/// The alert's avatar (design.md "Push"): drawn here with Core Graphics, then handed to iOS as the sender of a
/// communication notification, which shows it round with the app icon as a badge. Without the communication
/// entitlement (a Simulator build, or a profile without the capability) `updating(from:)` fails and the alert shows
/// as it was.
enum AlertArt {
    static let side: CGFloat = 120

    static func png(_ avatar: AlertAvatar) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let image = UIGraphicsImageRenderer(size: rect.size, format: format).image { ctx in
            let cg = ctx.cgContext
            switch avatar {
            case .monogram(let letters, let color):
                cg.setFillColor(Self.color(color).cgColor)
                cg.fillEllipse(in: rect)
                draw(letters, size: letters.count > 1 ? 46 : 54, weight: .semibold, center: CGPoint(x: rect.midX, y: rect.midY))
            case .dateTile(let weekday, let day, let color, let cancelled):
                // iOS draws the sender round: the tile's words sit within the circle.
                cg.setFillColor(Self.color(color).cgColor)
                cg.fillEllipse(in: rect)
                draw(weekday, size: 20, weight: .bold, center: CGPoint(x: rect.midX, y: 36), alpha: 0.85, kern: 1)
                draw(day, size: 50, weight: .semibold, center: CGPoint(x: rect.midX, y: 74))
                if cancelled {
                    cg.setStrokeColor(UIColor.white.cgColor)
                    cg.setLineWidth(5)
                    cg.setLineCap(.round)
                    cg.move(to: CGPoint(x: 30, y: 90))
                    cg.addLine(to: CGPoint(x: 90, y: 30))
                    cg.strokePath()
                }
            }
        }
        return image.pngData()
    }

    private static func draw(_ text: String, size: CGFloat, weight: UIFont.Weight, center: CGPoint, alpha: CGFloat = 1, kern: CGFloat = 0) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: UIColor.white.withAlphaComponent(alpha),
            .kern: kern,
        ]
        let s = NSAttributedString(string: text, attributes: attrs)
        let b = s.size()
        s.draw(at: CGPoint(x: center.x - b.width / 2, y: center.y - b.height / 2))
    }

    static func color(_ rgb: UInt32) -> UIColor {
        UIColor(red: CGFloat((rgb >> 16) & 0xff) / 255, green: CGFloat((rgb >> 8) & 0xff) / 255, blue: CGFloat(rgb & 0xff) / 255, alpha: 1)
    }

    /// The content as a communication notification from `avatar`, shown under `name` (the alert's own title, so the
    /// line iOS puts first reads as the server wrote it). A real sender is donated, so their mail can be suggested
    /// in Share; a code or calendar avatar isn't. On any failure, the content as it was.
    static func communicate(_ content: UNMutableNotificationContent, avatar: AlertAvatar, name: String, email: String?,
                            person: Bool) -> UNNotificationContent {
        guard let data = png(avatar) else { return content }
        let image = INImage(imageData: data)
        let handle = INPersonHandle(value: email ?? avatar.key, type: email == nil ? .unknown : .emailAddress)
        // Keyed by the address where there is one: two senders with the same initials and color are two people.
        let sender = INPerson(personHandle: handle, nameComponents: nil, displayName: name, image: image,
                              contactIdentifier: nil, customIdentifier: email ?? avatar.key)
        let intent = INSendMessageIntent(recipients: nil, outgoingMessageType: .outgoingMessageText, content: content.body,
                                         speakableGroupName: nil, conversationIdentifier: content.threadIdentifier,
                                         serviceName: nil, sender: sender, attachments: nil)
        intent.setImage(image, forParameterNamed: \.sender)
        if person {
            let interaction = INInteraction(intent: intent, response: nil)
            interaction.direction = .incoming
            // Done before the extension hands the alert back, which may end its process; at most a second.
            let done = DispatchSemaphore(value: 0)
            interaction.donate { _ in done.signal() }
            _ = done.wait(timeout: .now() + 1)
        }
        return (try? content.updating(from: intent)) ?? content
    }
}
#endif
