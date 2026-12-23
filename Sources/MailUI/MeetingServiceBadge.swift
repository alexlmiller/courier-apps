import MailCore
import SwiftUI

/// Compact vector logo badge for recognized video-conferencing services (Zoom, Google Meet, Microsoft Teams,
/// Cisco Webex, Apple FaceTime, Whereby, Jitsi), designed to stay legible at 11–18pt on tinted calendar blocks.
public struct MeetingServiceBadge: View {
    public let service: MeetingLink.Service
    public var size: CGFloat = 14

    public init(service: MeetingLink.Service, size: CGFloat = 14) {
        self.service = service
        self.size = size
    }

    public var body: some View {
        Canvas { ctx, sz in
            let s = min(sz.width, sz.height)
            let rect = CGRect(x: (sz.width - s) / 2, y: (sz.height - s) / 2, width: s, height: s)
            switch service {
            case .zoom: drawZoom(&ctx, in: rect)
            case .meet: drawMeet(&ctx, in: rect)
            case .teams: drawTeams(&ctx, in: rect)
            case .webex: drawWebex(&ctx, in: rect)
            case .facetime: drawFaceTime(&ctx, in: rect)
            case .whereby: drawWhereby(&ctx, in: rect)
            case .jitsi: drawJitsi(&ctx, in: rect)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func roundedBadge(_ ctx: inout GraphicsContext, in r: CGRect, fill: Color, lightBacking: Bool = false) {
        let radius = r.width * 0.25
        let path = Path(roundedRect: r, cornerRadius: radius)
        ctx.fill(path, with: .color(fill))
        let rim = lightBacking
            ? Color(red: 0, green: 0, blue: 0, opacity: 0.12) // fixed color: subtle brand badge border
            : Color(red: 1, green: 1, blue: 1, opacity: 0.24) // fixed color: subtle brand badge highlight
        ctx.stroke(Path(roundedRect: r.insetBy(dx: 0.35, dy: 0.35), cornerRadius: max(1, radius - 0.35)),
                   with: .color(rim), lineWidth: 0.7)
    }

    private func drawZoom(_ ctx: inout GraphicsContext, in r: CGRect) {
        let zoomBlue = Color(red: 0.176, green: 0.549, blue: 1.0) // fixed color: Zoom brand logo
        let glyph = Color(red: 1, green: 1, blue: 1) // fixed color: Zoom brand logo
        roundedBadge(&ctx, in: r, fill: zoomBlue)
        let s = r.width, ox = r.minX, oy = r.minY
        // Asymmetric rounded camera body + right lens trapezoid.
        let body = Path(roundedRect: CGRect(x: ox + s * 0.16, y: oy + s * 0.30, width: s * 0.45, height: s * 0.40),
                        cornerRadius: s * 0.10)
        ctx.fill(body, with: .color(glyph))
        var lens = Path()
        lens.move(to: CGPoint(x: ox + s * 0.64, y: oy + s * 0.41))
        lens.addLine(to: CGPoint(x: ox + s * 0.84, y: oy + s * 0.30))
        lens.addLine(to: CGPoint(x: ox + s * 0.84, y: oy + s * 0.70))
        lens.addLine(to: CGPoint(x: ox + s * 0.64, y: oy + s * 0.59))
        lens.closeSubpath()
        ctx.fill(lens, with: .color(glyph))
    }

    private func drawMeet(_ ctx: inout GraphicsContext, in r: CGRect) {
        let backing = Color(red: 1, green: 1, blue: 1) // fixed color: Google Meet brand logo
        let blue = Color(red: 0.0, green: 0.400, blue: 0.855) // fixed color: Google Meet brand logo
        let green = Color(red: 0.0, green: 0.675, blue: 0.278) // fixed color: Google Meet brand logo
        let darkGreen = Color(red: 0.0, green: 0.514, blue: 0.176) // fixed color: Google Meet brand logo
        let yellow = Color(red: 1.0, green: 0.729, blue: 0.0) // fixed color: Google Meet brand logo
        let red = Color(red: 0.918, green: 0.263, blue: 0.208) // fixed color: Google Meet brand logo
        roundedBadge(&ctx, in: r, fill: backing, lightBacking: true)
        let s = r.width, ox = r.minX, oy = r.minY

        // Top-left folded red corner + blue left side + yellow bottom-left + green top/right/bottom + dark green lens.
        var redFold = Path()
        redFold.move(to: CGPoint(x: ox + s * 0.14, y: oy + s * 0.38))
        redFold.addLine(to: CGPoint(x: ox + s * 0.32, y: oy + s * 0.22))
        redFold.addLine(to: CGPoint(x: ox + s * 0.32, y: oy + s * 0.38))
        redFold.closeSubpath()
        ctx.fill(redFold, with: .color(red))

        ctx.fill(Path(CGRect(x: ox + s * 0.14, y: oy + s * 0.38, width: s * 0.18, height: s * 0.24)), with: .color(blue))

        var yellowCorner = Path()
        yellowCorner.addRoundedRect(in: CGRect(x: ox + s * 0.14, y: oy + s * 0.60, width: s * 0.22, height: s * 0.18),
                                    cornerSize: CGSize(width: s * 0.06, height: s * 0.06))
        ctx.fill(yellowCorner, with: .color(yellow))

        // Top bar (green) + right spine (green) + bottom bar (green).
        ctx.fill(Path(CGRect(x: ox + s * 0.32, y: oy + s * 0.22, width: s * 0.33, height: s * 0.16)), with: .color(green))
        ctx.fill(Path(CGRect(x: ox + s * 0.32, y: oy + s * 0.62, width: s * 0.33, height: s * 0.16)), with: .color(green))
        ctx.fill(Path(CGRect(x: ox + s * 0.51, y: oy + s * 0.36, width: s * 0.16, height: s * 0.28)), with: .color(darkGreen))

        // Right-hand camera lens wedge.
        var lens = Path()
        lens.move(to: CGPoint(x: ox + s * 0.65, y: oy + s * 0.42))
        lens.addLine(to: CGPoint(x: ox + s * 0.87, y: oy + s * 0.24))
        lens.addLine(to: CGPoint(x: ox + s * 0.87, y: oy + s * 0.76))
        lens.addLine(to: CGPoint(x: ox + s * 0.65, y: oy + s * 0.58))
        lens.closeSubpath()
        ctx.fill(lens, with: .color(green))

        // Clean inner window.
        ctx.fill(Path(CGRect(x: ox + s * 0.32, y: oy + s * 0.38, width: s * 0.19, height: s * 0.24)), with: .color(backing))
    }

    private func drawTeams(_ ctx: inout GraphicsContext, in r: CGRect) {
        let teamsIndigo = Color(red: 0.357, green: 0.373, blue: 0.780) // fixed color: Teams brand logo
        let glyph = Color(red: 1, green: 1, blue: 1) // fixed color: Teams brand logo
        roundedBadge(&ctx, in: r, fill: teamsIndigo)
        let s = r.width, ox = r.minX, oy = r.minY
        // Bold centered T.
        ctx.fill(Path(roundedRect: CGRect(x: ox + s * 0.23, y: oy + s * 0.24, width: s * 0.54, height: s * 0.145),
                      cornerRadius: s * 0.03), with: .color(glyph))
        ctx.fill(Path(roundedRect: CGRect(x: ox + s * 0.425, y: oy + s * 0.35, width: s * 0.15, height: s * 0.41),
                      cornerRadius: s * 0.03), with: .color(glyph))
    }

    private func drawWebex(_ ctx: inout GraphicsContext, in r: CGRect) {
        let backing = Color(red: 1, green: 1, blue: 1) // fixed color: Webex brand logo
        let cyan = Color(red: 0.0, green: 0.737, blue: 0.961) // fixed color: Webex brand logo
        let green = Color(red: 0.027, green: 0.757, blue: 0.376) // fixed color: Webex brand logo
        roundedBadge(&ctx, in: r, fill: backing, lightBacking: true)
        let s = r.width, center = CGPoint(x: r.midX, y: r.midY), rad = s * 0.29, lw = max(1.6, s * 0.145)
        var topArc = Path()
        topArc.addArc(center: center, radius: rad, startAngle: .degrees(195), endAngle: .degrees(15), clockwise: false)
        ctx.stroke(topArc, with: .color(cyan), style: StrokeStyle(lineWidth: lw, lineCap: .round))
        var botArc = Path()
        botArc.addArc(center: center, radius: rad, startAngle: .degrees(15), endAngle: .degrees(195), clockwise: false)
        ctx.stroke(botArc, with: .color(green), style: StrokeStyle(lineWidth: lw, lineCap: .round))
    }

    private func drawFaceTime(_ ctx: inout GraphicsContext, in r: CGRect) {
        let ftGreen = Color(red: 0.204, green: 0.780, blue: 0.349) // fixed color: FaceTime brand logo
        let glyph = Color(red: 1, green: 1, blue: 1) // fixed color: FaceTime brand logo
        roundedBadge(&ctx, in: r, fill: ftGreen)
        let s = r.width, ox = r.minX, oy = r.minY
        let body = Path(roundedRect: CGRect(x: ox + s * 0.16, y: oy + s * 0.30, width: s * 0.45, height: s * 0.40),
                        cornerRadius: s * 0.09)
        ctx.fill(body, with: .color(glyph))
        var lens = Path()
        lens.move(to: CGPoint(x: ox + s * 0.64, y: oy + s * 0.43))
        lens.addLine(to: CGPoint(x: ox + s * 0.84, y: oy + s * 0.31))
        lens.addLine(to: CGPoint(x: ox + s * 0.84, y: oy + s * 0.69))
        lens.addLine(to: CGPoint(x: ox + s * 0.64, y: oy + s * 0.57))
        lens.closeSubpath()
        ctx.fill(lens, with: .color(glyph))
    }

    private func drawWhereby(_ ctx: inout GraphicsContext, in r: CGRect) {
        let plum = Color(red: 0.169, green: 0.094, blue: 0.608) // fixed color: Whereby brand logo
        let glyph = Color(red: 1, green: 1, blue: 1) // fixed color: Whereby brand logo
        roundedBadge(&ctx, in: r, fill: plum)
        let s = r.width, ox = r.minX, oy = r.minY
        var w = Path()
        w.move(to: CGPoint(x: ox + s * 0.18, y: oy + s * 0.32))
        w.addLine(to: CGPoint(x: ox + s * 0.33, y: oy + s * 0.68))
        w.addLine(to: CGPoint(x: ox + s * 0.50, y: oy + s * 0.42))
        w.addLine(to: CGPoint(x: ox + s * 0.67, y: oy + s * 0.68))
        w.addLine(to: CGPoint(x: ox + s * 0.82, y: oy + s * 0.32))
        ctx.stroke(w, with: .color(glyph), style: StrokeStyle(lineWidth: max(1.4, s * 0.125), lineCap: .round, lineJoin: .round))
    }

    private func drawJitsi(_ ctx: inout GraphicsContext, in r: CGRect) {
        let jitsiBlue = Color(red: 0.114, green: 0.463, blue: 0.729) // fixed color: Jitsi brand logo
        let glyph = Color(red: 1, green: 1, blue: 1) // fixed color: Jitsi brand logo
        roundedBadge(&ctx, in: r, fill: jitsiBlue)
        let s = r.width, ox = r.minX, oy = r.minY
        let bubble = Path(roundedRect: CGRect(x: ox + s * 0.18, y: oy + s * 0.26, width: s * 0.64, height: s * 0.44),
                          cornerRadius: s * 0.14)
        ctx.fill(bubble, with: .color(glyph))
        var tail = Path()
        tail.move(to: CGPoint(x: ox + s * 0.30, y: oy + s * 0.66))
        tail.addLine(to: CGPoint(x: ox + s * 0.24, y: oy + s * 0.80))
        tail.addLine(to: CGPoint(x: ox + s * 0.45, y: oy + s * 0.68))
        tail.closeSubpath()
        ctx.fill(tail, with: .color(glyph))
        // Small blue lens dot inside bubble.
        ctx.fill(Path(ellipseIn: CGRect(x: ox + s * 0.42, y: oy + s * 0.40, width: s * 0.16, height: s * 0.16)), with: .color(jitsiBlue))
    }
}
