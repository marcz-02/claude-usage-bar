import AppKit

/// NSView that draws a % utilisation-over-time graph for the 5h window.
/// Port of the Python `_ChartView.drawRect_`.
final class ChartView: NSView {
    var samples: [UsageSample] = []
    var sessionStartTs: Double?
    var ratePerHour: Double?

    override func draw(_ dirtyRect: NSRect) {
        let W: CGFloat = 300, H: CGFloat = 120
        let L: CGFloat = 38, R: CGFloat = 12, T: CGFloat = 10, B: CGFloat = 24
        let cw = W - L - R
        let ch = H - T - B

        NSColor.windowBackgroundColor.setFill()
        NSRect(x: 0, y: 0, width: W, height: H).fill()

        func px(_ h: CGFloat) -> CGFloat { L + (h / 5.0) * cw }
        func py(_ p: CGFloat) -> CGFloat { B + (p / 100.0) * ch }

        // Horizontal grid lines.
        for pct in [25, 50, 75, 100] {
            let path = NSBezierPath()
            if pct == 100 {
                NSColor.systemRed.set()
                path.lineWidth = 1.0
            } else {
                NSColor.separatorColor.set()
                path.lineWidth = 0.5
            }
            path.move(to: NSPoint(x: px(0), y: py(CGFloat(pct))))
            path.line(to: NSPoint(x: px(5), y: py(CGFloat(pct))))
            path.stroke()
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        for pct in [50, 100] {
            ("\(pct)%" as NSString).draw(at: NSPoint(x: 2, y: py(CGFloat(pct)) - 5), withAttributes: attrs)
        }

        // X-axis ticks and hour labels.
        NSColor.secondaryLabelColor.set()
        for h in 0...5 {
            let x = px(CGFloat(h))
            let tick = NSBezierPath()
            tick.lineWidth = 0.5
            tick.move(to: NSPoint(x: x, y: B))
            tick.line(to: NSPoint(x: x, y: B - 4))
            tick.stroke()
            let label = h == 0 ? "0" : "\(h)h"
            (label as NSString).draw(at: NSPoint(x: x - 5, y: 1), withAttributes: attrs)
        }

        guard let startTs = sessionStartTs, !samples.isEmpty else { return }

        // Map samples to screen coordinates within the 5h window.
        var points: [NSPoint] = []
        for s in samples {
            let h = (Double(s.ts) - startTs) / 3600.0
            if h >= -0.1 && h <= 5.1 {
                let clampedUtil = min(100.0, max(0.0, s.util))
                points.append(NSPoint(x: px(CGFloat(h)), y: py(CGFloat(clampedUtil))))
            }
        }

        if points.count >= 2 {
            NSColor.systemBlue.set()
            let path = NSBezierPath()
            path.lineWidth = 1.5
            path.move(to: points[0])
            for pt in points.dropFirst() { path.line(to: pt) }
            path.stroke()
        }

        // Dashed orange projection from the last point to where 100% is reached.
        if let rate = ratePerHour, rate > 0.5, let lastS = samples.last {
            let lastUtil = lastS.util
            if lastUtil < 100.0 {
                let lastH = (Double(lastS.ts) - startTs) / 3600.0
                let hToFull = (100.0 - lastUtil) / rate
                let targetH = min(lastH + hToFull, 5.0)
                let targetUtil = min(100.0, lastUtil + (targetH - lastH) * rate)
                NSColor.systemOrange.set()
                let proj = NSBezierPath()
                proj.setLineDash([4.0, 3.0], count: 2, phase: 0.0)
                proj.lineWidth = 1.0
                proj.move(to: NSPoint(x: px(CGFloat(lastH)), y: py(CGFloat(lastUtil))))
                proj.line(to: NSPoint(x: px(CGFloat(targetH)), y: py(CGFloat(targetUtil))))
                proj.stroke()
            }
        }
    }
}
