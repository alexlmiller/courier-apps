#if os(iOS) || os(macOS)
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Intents
import MailCore
import os
import OSLog
import UniformTypeIdentifiers
import UserNotifications
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The alert's avatar (design.md "Push"): drawn with Core Graphics and attached to iOS, mirrored watchOS, and macOS
/// notifications via Communication Notifications (`INSendMessageIntent` + `INImage`). Calendar alerts and invitations
/// render a distinct calendar icon instead of Courier's mail icon. Without the communication entitlement (a Simulator
/// build, or a profile without the capability) `updating(from:)` fails and the alert shows as it was.
public enum AlertArt {
    public static let side: CGFloat = 180
    private static let log = Logger(subsystem: CourierBuild.baseID, category: "AlertArt")

    /// Picks the avatar for a mail or invitation alert: calendar icon for invitations, monogram for mail with a sender.
    public static func avatar(for payload: AlertPayload, zone: TimeZone = .current) -> AlertAvatar? {
        if payload.kind == .invite {
            if let start = payload.inviteStart {
                return .dateTile(start: start, color: nil, zone: zone)
            }
            return .calendar()
        }
        guard payload.from != nil || payload.fromName != nil else { return nil }
        return .monogram(name: payload.fromName, email: payload.from)
    }

    /// Picks the calendar icon avatar for an upcoming event alert.
    public static func avatar(for payload: EventAlertPayload, zone: TimeZone = .current) -> AlertAvatar {
        .dateTile(start: payload.start, color: payload.calendarColor, zone: zone)
    }

    /// Renders `avatar` to a 180x180 PNG suitable for `INImage(imageData:)`.
    public static func png(_ avatar: AlertAvatar) -> Data? {
        let pixels = Int(side)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let cg = CGContext(
            data: nil,
            width: pixels,
            height: pixels,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        // Flip to a top-left origin so shapes lay out identically on iOS and macOS.
        cg.translateBy(x: 0, y: side)
        cg.scaleBy(x: 1, y: -1)
        cg.setAllowsAntialiasing(true)
        cg.setShouldAntialias(true)
        cg.setAllowsFontSmoothing(true)

        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        switch avatar {
        case .monogram(let letters, let color):
            cg.setFillColor(cgColor(color))
            cg.fillEllipse(in: rect)
            drawText(
                letters,
                size: letters.count > 1 ? 69 : 81,
                weight: .semibold,
                color: CGColor(red: 1, green: 1, blue: 1, alpha: 1),
                center: CGPoint(x: rect.midX, y: rect.midY),
                in: cg
            )

        case .dateTile(let weekday, let day, let color, let cancelled):
            drawCalendarIcon(
                in: cg,
                rect: rect,
                color: color,
                weekday: weekday,
                day: day,
                cancelled: cancelled
            )

        case .calendar(let color, let cancelled):
            drawCalendarIcon(
                in: cg,
                rect: rect,
                color: color,
                weekday: nil,
                day: nil,
                cancelled: cancelled
            )
        }

        guard let image = cg.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// Draws a calendar page icon inside a circular backdrop so it reads immediately as Calendar at 36-44pt
    /// across iPhone, Apple Watch, and Mac banners in both light and dark appearances.
    private static func drawCalendarIcon(
        in cg: CGContext,
        rect: CGRect,
        color: UInt32,
        weekday: String?,
        day: String?,
        cancelled: Bool
    ) {
        // 1. Sleek dark charcoal circular backdrop matching Courier's icon language, high contrast in light & dark.
        cg.saveGState()
        cg.addEllipse(in: rect)
        cg.clip()
        let bgTop = CGColor(red: 0.175, green: 0.19, blue: 0.225, alpha: 1)
        let bgBottom = CGColor(red: 0.095, green: 0.105, blue: 0.13, alpha: 1)
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [bgTop, bgBottom] as CFArray,
            locations: [0, 1]
        ) {
            cg.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.midX, y: rect.minY),
                end: CGPoint(x: rect.midX, y: rect.maxY),
                options: []
            )
        } else {
            cg.setFillColor(bgTop)
            cg.fill(rect)
        }
        cg.restoreGState()

        // 2. Crisp white calendar page card centered inside the circle.
        let cardRect = CGRect(x: 29, y: 40, width: 122, height: 110)
        let cardRadius: CGFloat = 22
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cardRadius, cornerHeight: cardRadius, transform: nil)
        let headerHeight: CGFloat = 38

        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: -4), blur: 10, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.44))
        cg.setFillColor(CGColor(red: 0.985, green: 0.988, blue: 0.995, alpha: 1))
        cg.addPath(cardPath)
        cg.fillPath()
        cg.restoreGState()

        // 3. Colored calendar top header band clipped to the card's top rounded corners.
        cg.saveGState()
        cg.addPath(cardPath)
        cg.clip()
        let headerRect = CGRect(x: cardRect.minX, y: cardRect.minY, width: cardRect.width, height: headerHeight)
        cg.setFillColor(cgColor(color))
        cg.fill(headerRect)

        // Subtle separator line below the header bar.
        cg.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.14))
        cg.fill(CGRect(x: cardRect.minX, y: headerRect.maxY - 1.5, width: cardRect.width, height: 1.5))
        cg.restoreGState()

        // 4. Two classic calendar binding rings at the top left and top right of the page.
        let ringWidth: CGFloat = 13
        let ringHeight: CGFloat = 25
        let ringY: CGFloat = cardRect.minY - 12
        for cx in [cardRect.minX + 29, cardRect.maxX - 29] {
            let holeRect = CGRect(x: cx - ringWidth / 2 - 2.5, y: cardRect.minY + 3, width: ringWidth + 5, height: 13)
            let holePath = CGPath(roundedRect: holeRect, cornerWidth: 6.5, cornerHeight: 6.5, transform: nil)
            cg.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 0.42))
            cg.addPath(holePath)
            cg.fillPath()

            let ringRect = CGRect(x: cx - ringWidth / 2, y: ringY, width: ringWidth, height: ringHeight)
            let ringPath = CGPath(roundedRect: ringRect, cornerWidth: ringWidth / 2, cornerHeight: ringWidth / 2, transform: nil)
            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: -2), blur: 3, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.3))
            cg.setFillColor(CGColor(red: 0.94, green: 0.955, blue: 0.98, alpha: 1))
            cg.addPath(ringPath)
            cg.fillPath()
            cg.restoreGState()
        }

        // 5. Header label & page body: either weekday + day number, or a clean 3x2 calendar grid when undated.
        if let weekday, let day {
            drawText(
                weekday,
                size: 18,
                weight: .heavy,
                color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.97),
                center: CGPoint(x: cardRect.midX, y: headerRect.minY + headerHeight * 0.62),
                kern: 0.8,
                in: cg
            )
            let bodyCenterY = headerRect.maxY + (cardRect.maxY - headerRect.maxY) * 0.50
            let dayColor = cancelled
                ? CGColor(red: 0.54, green: 0.56, blue: 0.60, alpha: 1)
                : CGColor(red: 0.09, green: 0.10, blue: 0.13, alpha: 1)
            drawText(
                day,
                size: day.count > 2 ? 44 : 56,
                weight: .bold,
                color: dayColor,
                center: CGPoint(x: cardRect.midX, y: bodyCenterY),
                in: cg
            )
        } else {
            // Undated calendar alert: crisp 3x2 calendar day grid.
            let cols = 3
            let rows = 2
            let cell: CGFloat = 17
            let gapX: CGFloat = 14
            let gapY: CGFloat = 13
            let gridW = CGFloat(cols) * cell + CGFloat(cols - 1) * gapX
            let gridH = CGFloat(rows) * cell + CGFloat(rows - 1) * gapY
            let startX = cardRect.midX - gridW / 2
            let startY = headerRect.maxY + (cardRect.maxY - headerRect.maxY - gridH) / 2
            for row in 0..<rows {
                for col in 0..<cols {
                    let dotRect = CGRect(
                        x: startX + CGFloat(col) * (cell + gapX),
                        y: startY + CGFloat(row) * (cell + gapY),
                        width: cell,
                        height: cell
                    )
                    let dotPath = CGPath(roundedRect: dotRect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
                    let highlighted = !cancelled && row == 0 && col == 2
                    cg.setFillColor(highlighted ? cgColor(color) : CGColor(red: 0.22, green: 0.25, blue: 0.30, alpha: cancelled ? 0.35 : 0.72))
                    cg.addPath(dotPath)
                    cg.fillPath()
                }
            }
        }

        // 6. Diagonal strikethrough for cancelled events.
        if cancelled {
            let p1 = CGPoint(x: cardRect.minX + 18, y: cardRect.maxY - 18)
            let p2 = CGPoint(x: cardRect.maxX - 18, y: cardRect.minY + 18)
            cg.saveGState()
            cg.setLineCap(.round)
            cg.setStrokeColor(CGColor(red: 0.985, green: 0.988, blue: 0.995, alpha: 0.92))
            cg.setLineWidth(12.5)
            cg.move(to: p1)
            cg.addLine(to: p2)
            cg.strokePath()
            cg.setStrokeColor(CGColor(red: 0.86, green: 0.16, blue: 0.16, alpha: 1))
            cg.setLineWidth(7.5)
            cg.move(to: p1)
            cg.addLine(to: p2)
            cg.strokePath()
            cg.restoreGState()
        }

        // 7. Subtle outer rim so the dark medallion stays crisp on dark notification banners and OLED Watch screens.
        cg.saveGState()
        cg.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
        cg.setLineWidth(2)
        cg.strokeEllipse(in: rect.insetBy(dx: 1, dy: 1))
        cg.restoreGState()
    }

    private enum FontWeight {
        case semibold, bold, heavy
    }

    private static func font(size: CGFloat, weight: FontWeight) -> CTFont {
        #if os(iOS)
        let uiWeight: UIFont.Weight = switch weight {
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        }
        return UIFont.systemFont(ofSize: size, weight: uiWeight) as CTFont
        #else
        let nsWeight: NSFont.Weight = switch weight {
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        }
        return NSFont.systemFont(ofSize: size, weight: nsWeight) as CTFont
        #endif
    }

    private static func drawText(
        _ text: String,
        size: CGFloat,
        weight: FontWeight,
        color: CGColor,
        center: CGPoint,
        kern: CGFloat = 0,
        in cg: CGContext
    ) {
        let ctFont = font(size: size, weight: weight)
        var attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): ctFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        if kern != 0 {
            attrs[NSAttributedString.Key(kCTKernAttributeName as String)] = kern
        }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let bounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
        cg.saveGState()
        // Flip locally back to Y-up around `center` so CoreText glyphs render upright and optically centered.
        cg.translateBy(x: center.x, y: center.y)
        cg.scaleBy(x: 1, y: -1)
        cg.textMatrix = .identity
        cg.textPosition = CGPoint(x: -bounds.midX, y: -bounds.midY)
        CTLineDraw(line, cg)
        cg.restoreGState()
    }

    static func cgColor(_ rgb: UInt32) -> CGColor {
        CGColor(
            red: CGFloat((rgb >> 16) & 0xff) / 255,
            green: CGFloat((rgb >> 8) & 0xff) / 255,
            blue: CGFloat(rgb & 0xff) / 255,
            alpha: 1
        )
    }

    /// True only when running inside an app or app extension bundle (skips `intentsd` calls in headless test runners).
    private static var isBundledProcess: Bool {
        let ext = Bundle.main.bundleURL.pathExtension.lowercased()
        return ext == "app" || ext == "appex"
    }

    private static func makeIntent(
        content: UNMutableNotificationContent,
        avatar: AlertAvatar,
        name: String,
        email: String?,
        person: Bool
    ) -> INSendMessageIntent? {
        guard let data = png(avatar) else { return nil }
        let image = INImage(imageData: data)
        let id = email ?? avatar.key
        let handle = INPersonHandle(value: id, type: email == nil ? .unknown : .emailAddress)
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Courier" : name
        let sender = INPerson(
            personHandle: handle,
            nameComponents: nil,
            displayName: displayName,
            image: image,
            contactIdentifier: nil,
            customIdentifier: id,
            isMe: false,
            suggestionType: person ? .instantMessageAddress : .none
        )
        let conversation = content.threadIdentifier.isEmpty ? avatar.key : content.threadIdentifier
        let intent = INSendMessageIntent(
            recipients: nil,
            outgoingMessageType: .outgoingMessageText,
            content: content.body,
            speakableGroupName: nil,
            conversationIdentifier: conversation,
            serviceName: nil,
            sender: sender,
            attachments: nil
        )
        #if os(iOS)
        intent.setImage(image, forParameterNamed: \.sender)
        #endif
        return intent
    }

    private static func apply(_ intent: INSendMessageIntent, to content: UNMutableNotificationContent) -> UNNotificationContent {
        do {
            return try content.updating(from: intent)
        } catch {
            log.debug("Communication notification update fell back to default content: \(error.localizedDescription, privacy: .public)")
            return content
        }
    }

    /// Synchronous decoration for background extension code (`NotificationService`) or synchronous recovery paths.
    /// Set `waitForDonation: true` from a background extension thread so the incoming interaction finishes indexing
    /// before the extension exits.
    public static func communicate(
        _ content: UNMutableNotificationContent,
        avatar: AlertAvatar,
        name: String,
        email: String?,
        person: Bool,
        waitForDonation: Bool = false
    ) -> UNNotificationContent {
        guard isBundledProcess, let intent = makeIntent(content: content, avatar: avatar, name: name, email: email, person: person) else {
            return content
        }
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        if waitForDonation && !Thread.isMainThread {
            let done = DispatchSemaphore(value: 0)
            interaction.donate { _ in done.signal() }
            _ = done.wait(timeout: .now() + 0.5)
        } else {
            interaction.donate { _ in }
        }
        return apply(intent, to: content)
    }

    /// Async decoration for in-app notification posting (`AlertCenter`), donating the interaction without blocking
    /// the main actor before updating the notification content.
    public nonisolated(nonsending) static func communicateAsync(
        _ content: UNMutableNotificationContent,
        avatar: AlertAvatar,
        name: String,
        email: String?,
        person: Bool
    ) async -> UNNotificationContent {
        guard isBundledProcess, let intent = makeIntent(content: content, avatar: avatar, name: name, email: email, person: person) else {
            return content
        }
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        await donateWithTimeout(interaction)
        return apply(intent, to: content)
    }

    private nonisolated(nonsending) static func donateWithTimeout(_ interaction: INInteraction) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable () -> Void = {
                let shouldResume = gate.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if shouldResume { continuation.resume() }
            }
            interaction.donate { _ in finish() }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(500), execute: finish)
        }
    }

    /// Decorates a mail or invitation alert synchronously (for `NotificationService` / sync recovery).
    public static func decorate(
        _ content: UNMutableNotificationContent,
        payload: AlertPayload,
        waitForDonation: Bool = false
    ) -> UNNotificationContent {
        guard let avatar = avatar(for: payload) else { return content }
        if payload.kind == .invite {
            return communicate(content, avatar: avatar, name: content.title, email: nil, person: false, waitForDonation: waitForDonation)
        }
        let person = payload.kind != .code && payload.kind != .link
        return communicate(content, avatar: avatar, name: content.title, email: person ? payload.from : nil, person: person,
                           waitForDonation: waitForDonation)
    }

    /// Decorates an event alert synchronously (for `NotificationService` / sync recovery).
    public static func decorate(
        _ content: UNMutableNotificationContent,
        event payload: EventAlertPayload,
        waitForDonation: Bool = false
    ) -> UNNotificationContent {
        communicate(content, avatar: avatar(for: payload), name: content.title, email: nil, person: false, waitForDonation: waitForDonation)
    }

    /// Decorates a mail or invitation alert asynchronously (for in-app `AlertCenter`).
    public nonisolated(nonsending) static func decorateAsync(
        _ content: UNMutableNotificationContent,
        payload: AlertPayload
    ) async -> UNNotificationContent {
        guard let avatar = avatar(for: payload) else { return content }
        if payload.kind == .invite {
            return await communicateAsync(content, avatar: avatar, name: content.title, email: nil, person: false)
        }
        let person = payload.kind != .code && payload.kind != .link
        return await communicateAsync(content, avatar: avatar, name: content.title, email: person ? payload.from : nil, person: person)
    }

    /// Decorates an event alert asynchronously (for in-app `AlertCenter`).
    public nonisolated(nonsending) static func decorateAsync(
        _ content: UNMutableNotificationContent,
        event payload: EventAlertPayload
    ) async -> UNNotificationContent {
        await communicateAsync(content, avatar: avatar(for: payload), name: content.title, email: nil, person: false)
    }
}
#endif
