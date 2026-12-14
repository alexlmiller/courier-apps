import SwiftUI

/// A fixed seed keeps paper fibers and ridgelines still as windows resize.
private struct VellumNoise {
    private var state: UInt32 = 83

    mutating func next() -> CGFloat {
        state = state &* 1_664_525 &+ 1_013_904_223
        return CGFloat(state) / 4_294_967_296
    }
}

/// A transparent wash over the window's own ground. Only the alpha of the small, shared tile matters.
public struct VellumPaper: View {
    @Environment(\.colorSchemeContrast) private var contrast

    public init() {}

    public var body: some View {
        if Theme.current == .vellum && contrast != .increased {
            LinearGradient(colors: [Theme.panel.opacity(0.72), .clear],
                           startPoint: .topLeading, endPoint: UnitPoint(x: 0.04, y: 0.34))
                .overlay {
                    if let tile = Self.grain {
                        Image(decorative: tile, scale: 1.5)
                            .renderingMode(.template)
                            .resizable(resizingMode: .tile)
                            .interpolation(.none)
                            .foregroundStyle(Theme.ink.opacity(0.028))
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private static let grain: CGImage? = {
        let edge = 192
        var noise = VellumNoise()
        var rgba = [UInt8](repeating: 0, count: edge * edge * 4)
        for i in stride(from: 3, to: rgba.count, by: 4) {
            rgba[i] = UInt8(255 * noise.next() * noise.next())
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: edge, height: edge, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: edge * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }()
}

/// Four layers of engraved mountains. The narrower phone footer leaves the sky clear for the split tabs.
public struct VellumLandscape: View {
    @Environment(\.colorSchemeContrast) private var contrast
    private let showsSun: Bool

    public init(showsSun: Bool) { self.showsSun = showsSun }

    public var body: some View {
        if Theme.current == .vellum && contrast != .increased {
            let ink = Theme.ink
            let sun = Theme.emphasis
            Canvas { context, size in
                let w = size.width, h = size.height
                guard w > 0, h > 0 else { return }
                if showsSun {
                    let radius = min(14, h * 0.096)
                    let disc = CGRect(x: w * (w > 517 ? 0.833 : 0.714) - radius, y: h * 0.315 - radius,
                                      width: 2 * radius, height: 2 * radius)
                    context.fill(Path(ellipseIn: disc), with: .color(sun.opacity(0.42)))
                }
                for (layer, ridge) in Engraving.ridges.enumerated() {
                    Engraving.draw(ridge, layer: layer, size: size, ink: ink, in: &context)
                }
            }
            .opacity(showsSun ? 1 : 0.66)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

private enum Engraving {
    /// Subdivide the silhouette once. Store heights as fractions so each layout keeps the same skyline.
    static let ridges: [[CGFloat]] = {
        let contours: [[CGFloat]] = [
            [0.45, 0.34, 0.395, 0.32, 0.18, 0.39, 0.48, 0.415, 0.49, 0.38, 0.34],
            [0.46, 0.51, 0.54, 0.46, 0.39, 0.48, 0.57, 0.58, 0.50, 0.57, 0.52],
            [0.64, 0.57, 0.62, 0.65, 0.75, 0.66, 0.59, 0.54, 0.50, 0.44, 0.42],
            [0.56, 0.63, 0.67, 0.74, 0.78, 0.83, 0.86, 0.78, 0.74, 0.68, 0.60]
        ]
        var noise = VellumNoise()
        return contours.map { contour in
            var heights = contour
            var roughness: CGFloat = 0.066
            for _ in 0..<7 {
                var next = [heights[0]]
                for (a, b) in zip(heights, heights.dropFirst()) {
                    next.append((a + b) / 2 + (noise.next() - 0.5) * roughness)
                    next.append(b)
                }
                heights = next
                roughness *= 0.6
            }
            return heights.map { $0 + 0.072 }
        }
    }()

    static func draw(_ ridge: [CGFloat], layer: Int, size: CGSize, ink: Color, in context: inout GraphicsContext) {
        let w = size.width, h = size.height
        let step = w / CGFloat(ridge.count - 1)
        func height(at x: CGFloat) -> CGFloat {
            h * ridge[min(ridge.count - 1, max(0, Int((x / step).rounded())))]
        }

        var mountain = Path()
        mountain.move(to: CGPoint(x: 0, y: h))
        for (i, y) in ridge.enumerated() { mountain.addLine(to: CGPoint(x: CGFloat(i) * step, y: h * y)) }
        mountain.addLine(to: CGPoint(x: w, y: h))
        mountain.closeSubpath()
        let depth = Double(layer)
        let fade = Gradient(colors: [ink.opacity(0.075 + 0.021 * depth), ink.opacity(0.02 + 0.007 * depth)])
        let start = CGPoint(x: 0, y: h * (0.2 + 0.13 * CGFloat(layer)))
        context.fill(mountain, with: .linearGradient(fade, startPoint: start, endPoint: CGPoint(x: 0, y: h)))

        // Keep the stroke spacing independent of the panel width and batch the hatch marks into one path.
        var noise = VellumNoise()
        var hatch = Path()
        var x = -CGFloat(layer) * 9
        let slope: CGFloat = layer.isMultiple(of: 2) ? -0.65 : 0.44
        while x < w {
            let y = height(at: x), length = noise.next() * h * 0.32
            hatch.move(to: CGPoint(x: x, y: y))
            hatch.addLine(to: CGPoint(x: x + slope * length + 3 * noise.next(), y: y + length))
            x += 0.6 + noise.next()
        }
        var clipped = context
        clipped.clip(to: mountain)
        clipped.stroke(hatch, with: .color(ink.opacity(0.10)), lineWidth: 0.45)

        guard layer >= 2 else { return }
        var trees = Path()
        x = 0
        while x < w {
            let y = height(at: x)
            let scale = (0.45 + abs(x / w - 0.5) * 1.25) * (layer == 3 ? 1.4 : 0.68)
            let length = (0.03 + noise.next() * 0.06) * h * scale
            trees.move(to: CGPoint(x: x - length * 0.18, y: y + 1))
            trees.addLine(to: CGPoint(x: x, y: y - length))
            trees.addLine(to: CGPoint(x: x + length * 0.2, y: y + 2))
            trees.closeSubpath()
            x += 1 + noise.next() * 2.8
        }
        context.fill(trees, with: .color(ink.opacity(0.11)))
    }
}
