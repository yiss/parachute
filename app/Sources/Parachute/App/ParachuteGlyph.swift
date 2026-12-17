import AppKit

/// Parachute's mark: five cursor heads fanned in an arc, like a canopy. Drawn natively from the
/// SVG (24 × 16.69 box, y down): one cursor-head path, rotated by 270°, 315°, 0°, 45° and 90°
/// around (12, 12).
enum ParachuteGlyph {
    static let box = CGSize(width: 24, height: 16.69)
    private static let angles: [CGFloat] = [270, 315, 0, 45, 90]

    /// One cursor head (the SVG's `translate(0 -1.5)` applied).
    nonisolated(unsafe) private static let head: CGPath = {
        let dy: CGFloat = -1.5
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y + dy) }
        let p = CGMutablePath()
        p.move(to: pt(9.158265, 2.564328))
        p.addLine(to: pt(11.617317, 3.582900))
        arc(p, to: pt(12.382683, 3.582900), r: 1, large: false, sweep: false)
        p.addLine(to: pt(14.841735, 2.564328))
        arc(p, to: pt(15.625672, 3.348265), r: 0.6, large: false, sweep: true)
        p.addLine(to: pt(12.739104, 10.317059))
        arc(p, to: pt(11.260896, 10.317059), r: 0.8, large: false, sweep: true)
        p.addLine(to: pt(8.374328, 3.348265))
        arc(p, to: pt(9.158265, 2.564328), r: 0.6, large: false, sweep: true)
        p.closeSubpath()
        return p
    }()

    /// The SVG elliptical-arc command for a circle (rx = ry, no rotation), from the current point.
    private static func arc(_ p: CGMutablePath, to end: CGPoint, r: CGFloat, large: Bool, sweep: Bool) {
        let start = p.currentPoint
        let x1 = (start.x - end.x) / 2, y1 = (start.y - end.y) / 2
        let d2 = x1 * x1 + y1 * y1
        guard d2 > 0 else { return }
        let radius = max(r, d2.squareRoot())
        let coef = ((radius * radius - d2) / d2).squareRoot() * (large != sweep ? 1 : -1)
        let center = CGPoint(x: coef * y1 + (start.x + end.x) / 2, y: -coef * x1 + (start.y + end.y) / 2)
        let a0 = atan2(start.y - center.y, start.x - center.x), a1 = atan2(end.y - center.y, end.x - center.x)
        // In the SVG's y-down space, sweep = 1 runs towards increasing angles.
        p.addArc(center: center, radius: radius, startAngle: a0, endAngle: a1, clockwise: !sweep)
    }

    /// Draws the mark centred in `rect` of a y-down context.
    static func draw(in ctx: CGContext, rect: CGRect, color: CGColor) {
        let s = min(rect.width / box.width, rect.height / box.height)
        ctx.saveGState()
        ctx.translateBy(x: rect.midX - box.width * s / 2, y: rect.midY - box.height * s / 2)
        ctx.scaleBy(x: s, y: s)
        ctx.setFillColor(color)
        for a in angles {
            var t = CGAffineTransform(translationX: 12, y: 12).rotated(by: a * .pi / 180).translatedBy(x: -12, y: -12)
            if let rotated = head.copy(using: &t) { ctx.addPath(rotated) }
        }
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// Template image (adapts to light/dark menu bars and tinting).
    static func templateImage(height: CGFloat = 15) -> NSImage {
        let size = NSSize(width: (height * box.width / box.height).rounded(.up), height: height)
        let image = NSImage(size: size, flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            draw(in: ctx, rect: rect, color: NSColor.black.cgColor)
            return true
        }
        image.isTemplate = true
        return image
    }
}

enum MenuBarIcon {
    @MainActor static let image: NSImage = ParachuteGlyph.templateImage(height: 15)
}
