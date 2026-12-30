import SwiftUI

// The bright rim and soft inner glow of the Liquid Glass shapes.
//
// These used to go through SwiftUI's `.drawingGroup()`. That starts a separate GPU renderer which redraws them on
// every animation frame, keeps about 100 MB of surfaces around and makes the main thread wait for them. Here the
// outlines are small images made once and stretched like a nine-patch (the corners stay exact), so the window
// server can animate them without Whisk drawing anything.

/// Light catching the edge of the glass: bright where it faces the light, fading through the middle.
struct GlassRim: View {
    let corner: CGFloat
    let lineWidth: CGFloat
    var opacity: Double = 1

    var body: some View {
        LinearGradient(colors: [Color.white.opacity(0.70 * opacity), Color.white.opacity(0.06 * opacity),
                                Color.white.opacity(0.28 * opacity), Color.white.opacity(0.55 * opacity)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .mask { NinePatch(image: GlassEdgeImages.outline(corner: corner, lineWidth: lineWidth), corner: corner) }
    }
}

/// White glow along the inside of the panel's edge. Set its strength with `.opacity`.
struct GlassEdgeGlow: View {
    var body: some View { NinePatch(image: GlassEdgeImages.panelGlow, corner: LiquidMetrics.panelCorner) }
}

private struct NinePatch: View {
    let image: CGImage?
    let corner: CGFloat

    var body: some View {
        if let image {
            let i = GlassEdgeImages.inset(corner)
            Image(decorative: image, scale: GlassEdgeImages.scale)
                .resizable(capInsets: EdgeInsets(top: i, leading: i, bottom: i, trailing: i), resizingMode: .stretch)
        }
    }
}

@MainActor
private enum GlassEdgeImages {
    static let scale: CGFloat = 2
    private static var outlines = [CGFloat: CGImage]()

    /// Part of each side that belongs to the corner: a continuous corner curves for about 1.5 x its radius, and the
    /// glow needs some room beyond that.
    static func inset(_ corner: CGFloat) -> CGFloat { (corner * 1.9).rounded(.up) }

    private static func side(_ corner: CGFloat) -> CGFloat { inset(corner) * 2 + 2 }

    private static func context(side: CGFloat) -> CGContext? {
        let px = Int(side * scale)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: px * 4, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        ctx?.scaleBy(x: scale, y: scale)
        ctx?.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        return ctx
    }

    /// The same path `strokeBorder` draws.
    private static func borderPath(corner: CGFloat, lineWidth: CGFloat) -> CGPath {
        let rect = CGRect(x: 0, y: 0, width: side(corner), height: side(corner))
        return RoundedRectangle(cornerRadius: corner, style: .continuous).inset(by: lineWidth / 2).path(in: rect)
            .strokedPath(StrokeStyle(lineWidth: lineWidth)).cgPath
    }

    static func outline(corner: CGFloat, lineWidth: CGFloat) -> CGImage? {
        if let made = outlines[corner] { return made }
        guard let ctx = context(side: side(corner)) else { return nil }
        ctx.addPath(borderPath(corner: corner, lineWidth: lineWidth))
        ctx.fillPath()
        outlines[corner] = ctx.makeImage()
        return outlines[corner]
    }

    /// A 5 pt border, blurred by 5 pt and cut off at the panel's outline.
    static let panelGlow: CGImage? = {
        let corner = LiquidMetrics.panelCorner
        guard let ctx = context(side: side(corner)), let data = ctx.data else { return nil }
        let n = ctx.width
        let px = data.bindMemory(to: UInt8.self, capacity: n * n * 4)
        ctx.addPath(borderPath(corner: corner, lineWidth: 5))
        ctx.fillPath()

        let sigma = Float(5 * scale), reach = Int(sigma * 3)
        var kernel = (-reach...reach).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let sum = kernel.reduce(0, +)
        for i in kernel.indices { kernel[i] /= sum }
        var src = (0..<n * n).map { Float(px[$0 * 4]) }, dst = src
        for _ in 0..<2 {   // blurs along the rows and transposes; the second round does the other direction
            for y in 0..<n {
                for x in 0..<n {
                    var v: Float = 0
                    for k in max(-reach, -x)...min(reach, n - 1 - x) { v += src[y * n + x + k] * kernel[k + reach] }
                    dst[x * n + y] = v
                }
            }
            swap(&src, &dst)
        }

        let rect = CGRect(x: 0, y: 0, width: side(corner), height: side(corner))
        ctx.clear(rect)
        ctx.addPath(RoundedRectangle(cornerRadius: corner, style: .continuous).path(in: rect).cgPath)
        ctx.fillPath()
        for i in 0..<n * n {
            let v = UInt8(min(255, (src[i] * Float(px[i * 4]) / 255).rounded()))
            for c in 0..<4 { px[i * 4 + c] = v }
        }
        return ctx.makeImage()
    }()
}
