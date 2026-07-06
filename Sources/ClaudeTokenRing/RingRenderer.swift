import AppKit

/// CoreGraphics port of the Pillow brushstroke ring renderer (ring_renderer.py).
///
/// Geometry constants are kept identical to the Python original so the icon is
/// visually unchanged:
///   - render at 4x then downscale (LANCZOS in Pillow; CG uses high-quality
///     interpolation — visually equivalent at this size)
///   - max_stroke = max(6, size/5)
///   - tapered stroke width  w = max_stroke * t^0.72  along the arc
///   - round cap at the thick leading edge
///
/// We draw the arc as a single tapered, filled outline path rather than N
/// overlapping wedges. CoreGraphics anti-aliases cleanly, so one filled shape
/// reproduces the taper without the per-segment loop the bitmap renderer needed.
enum RingRenderer {
    private static let taper: Double = 0.72

    /// Render a template NSImage for the given fill fraction (0...1).
    /// Drawn in white; `isTemplate = true` lets AppKit recolor for light/dark.
    /// Point size == `size`; backing pixels are `size` (a 4x-supersampled
    /// downscale, matching Pillow's 4x render + LANCZOS resize).
    static func image(pct: Double, size: Int = 18) -> NSImage {
        let cg = cgImage(pct: pct, pixelSize: size)
        let img = NSImage(cgImage: cg, size: NSSize(width: size, height: size))
        img.isTemplate = true
        return img
    }

    /// Render the ring at exactly `pixelSize`x`pixelSize` pixels. Internally
    /// supersamples 4x and downscales for smooth anti-aliasing.
    static func cgImage(pct: Double, pixelSize: Int) -> CGImage {
        let clamped = max(0.0, min(1.0, pct))
        let scale = 4
        let hi = pixelSize * scale

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        let hiCtx = CGContext(
            data: nil, width: hi, height: hi,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: bitmapInfo
        )!
        hiCtx.setShouldAntialias(true)
        hiCtx.setAllowsAntialiasing(true)

        let fg = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let bgRing = CGColor(red: 1, green: 1, blue: 1, alpha: 60.0 / 255.0)
        drawRing(hiCtx, pct: clamped, size: CGFloat(hi), fg: fg, bgRing: bgRing)
        let hiImage = hiCtx.makeImage()!

        // Downscale to the target pixel size with high-quality interpolation.
        let loCtx = CGContext(
            data: nil, width: pixelSize, height: pixelSize,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: bitmapInfo
        )!
        loCtx.interpolationQuality = .high
        loCtx.draw(hiImage, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        return loCtx.makeImage()!
    }

    private static func drawRing(_ ctx: CGContext, pct: Double, size: CGFloat,
                                 fg: CGColor, bgRing: CGColor) {
        let maxStroke = max(6.0, (size / 5.0).rounded(.down))
        let outerR = (size / 2.0).rounded(.down) - 2
        let midR = outerR - maxStroke / 2.0
        let cx = size / 2.0
        let cy = size / 2.0

        // Background ring: thin full circle at the stroke center radius.
        ctx.setStrokeColor(bgRing)
        ctx.setLineWidth(max(1.0, size / 44.0))
        ctx.addArc(center: CGPoint(x: cx, y: cy), radius: midR,
                   startAngle: 0, endAngle: 2 * .pi, clockwise: false)
        ctx.strokePath()

        if pct <= 0 { return }

        // Build the tapered brushstroke as a filled outline. We walk the arc in
        // small steps, emitting outer-edge points forward and inner-edge points
        // back, where the local half-thickness follows w = maxStroke * t^taper.
        //
        // Pillow draws clockwise starting at -90deg (12 o'clock). In CG's
        // default (y-up) bitmap space we mirror that: angle increases clockwise
        // from the top, which is start = +90deg going negative.
        let totalDeg = pct * 360.0
        let steps = max(200, Int(totalDeg * Double(outerR) / Double(4)))

        var outer: [CGPoint] = []
        var inner: [CGPoint] = []
        outer.reserveCapacity(steps + 1)
        inner.reserveCapacity(steps + 1)

        for i in 0...steps {
            let t = Double(i) / Double(steps)
            // half-thickness at this point (>=0). At t=0 it is ~0 (thin tail).
            let w = maxStroke * pow(t, taper)
            let half = w / 2.0
            // clockwise from top: angle = 90deg - t*totalDeg (in degrees)
            let angDeg = 90.0 - t * totalDeg
            let a = angDeg * .pi / 180.0
            let ca = cos(a)
            let sa = sin(a)
            let ro = midR + half
            let ri = midR - half
            outer.append(CGPoint(x: cx + CGFloat(ro) * CGFloat(ca),
                                 y: cy + CGFloat(ro) * CGFloat(sa)))
            inner.append(CGPoint(x: cx + CGFloat(ri) * CGFloat(ca),
                                 y: cy + CGFloat(ri) * CGFloat(sa)))
        }

        let path = CGMutablePath()
        path.move(to: outer[0])
        for p in outer.dropFirst() { path.addLine(to: p) }
        for p in inner.reversed() { path.addLine(to: p) }
        path.closeSubpath()

        ctx.setFillColor(fg)
        ctx.addPath(path)
        ctx.fillPath()

        // Round cap at the thick leading edge (end of the stroke).
        let endA = (90.0 - totalDeg) * .pi / 180.0
        let hx = cx + CGFloat(midR) * CGFloat(cos(endA))
        let hy = cy + CGFloat(midR) * CGFloat(sin(endA))
        let capR = maxStroke / 2.0 - 0.5
        ctx.setFillColor(fg)
        ctx.fillEllipse(in: CGRect(x: hx - CGFloat(capR), y: hy - CGFloat(capR),
                                   width: CGFloat(capR) * 2, height: CGFloat(capR) * 2))
    }
}

/// In-memory cache of rendered ring icons (0...100). Replaces the on-disk PNG
/// cache the Python version kept in /tmp. Rendering one icon in CG is sub-ms.
final class IconCache {
    private var cache: [Int: NSImage] = [:]
    private let size: Int

    init(size: Int = 22) { self.size = size }

    func icon(forPercent pctInt: Int) -> NSImage {
        let key = max(0, min(100, pctInt))
        if let img = cache[key] { return img }
        let img = RingRenderer.image(pct: Double(key) / 100.0, size: size)
        cache[key] = img
        return img
    }
}
