import CoreGraphics
import Foundation

/// History of model-issued bounding-box drags. Equal bounds can paint over an earlier
/// mark. Counts describe gestures, never assert that an object is still visible.
public struct CanvasDragHistory {
    private struct Mark {
        let box: CGRect
        let tool: String
        let color: String
    }
    private var marks: [Mark] = []
    private var repeated = 0

    public init() {}

    public mutating func record(_ box: CGRect, tool: String, color: String) {
        let box = box.standardized
        guard !box.isEmpty, !box.isInfinite, abs(box.midX) < 1_000_000, abs(box.midY) < 1_000_000 else { return }
        if let existing = marks.firstIndex(where: { $0.box == box }) {
            marks.remove(at: existing)
            repeated += 1
        }
        marks.append(Mark(box: box, tool: tool, color: color))
        if marks.count > 32 { marks.removeFirst() }
    }

    public var note: String? {
        guard !marks.isEmpty else { return nil }
        let groups = Dictionary(grouping: marks) { $0.tool + " " + $0.color }
        let counts = groups.keys.sorted().compactMap { name -> String? in
            guard let group = groups[name] else { return nil }
            let centers = group.suffix(12).map { "(\(Int($0.box.midX)),\(Int($0.box.midY)))" }
            return "\(name): \(group.count) at \(centers.joined(separator: " "))"
        }
        return "[recent drags, distinct bounds by last tool and color, centers in pixels] " + counts.joined(separator: "; ") +
            (repeated > 0 ? ". \(repeated) drags reused earlier bounds and may have covered earlier marks." : "")
    }
}

/// Geometry from rendered pixels. No access to the editor's document or tool state.
/// A detected control is an observation; nothing here chooses a gesture or a color.
public struct CanvasMap: Sendable {
    public let paper: CGRect
    public let controls: [String: CGPoint]
    public let swatches: [(color: String, center: CGPoint)]
    public let active: String?
    public let foreground: String
    public let shapeStyle: String?
    /// A coarse color sample of the paper, excluding toolbars, cursor and status panels.
    private let samples: [UInt8]

    public func paperChanged(since previous: Self) -> Bool {
        guard paper == previous.paper, samples.count == previous.samples.count else { return true }
        var different = 0
        for i in samples.indices where abs(Int(samples[i]) - Int(previous.samples[i])) > 12 {
            different += 1
            if different >= 6 { return true }
        }
        return false
    }

    /// Calibrated for the two-column toolbar in classic JS Paint. Locate the repeated edges
    /// first. Return no hint for other layouts, zoom levels or ambiguous panels.
    public static func classicPaint(_ image: CGImage) -> Self? {
        let w = image.width, h = image.height
        guard (420...4096).contains(w), (350...3072).contains(h),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 4*w,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        defer { withExtendedLifetime(context) {} }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        func intensity(_ x: Int, _ y: Int) -> Int {
            let i = 4*(y*w+x)
            return Int(bytes[i]) + Int(bytes[i+1]) + Int(bytes[i+2])
        }
        // Allow one selected (inverted) row. The menu bar and window title may vary in height.
        let dividers = (0..<min(h, 400)).filter { y in
            (5..<54).count(where: { intensity($0, y) < 355 }) >= 42
        }
        let edges = dividers.filter { !dividers.contains($0 + 1) }
        guard let first = edges.first(where: { y in
            (0..<8).count(where: { edges.contains(y + 25*$0) }) >= 7
        }), first >= 25, first + 175 < h else { return nil }
        let rows = [["Lasso","Select"], ["Eraser","Fill"], ["Eyedropper","Zoom"], ["Pencil","Brush"],
                    ["Spray","Text"], ["Line","Curve"], ["Rectangle","Polygon"], ["Ellipse","Rounded rectangle"]]
        var controls: [String: CGPoint] = [:]
        for (i, pair) in rows.enumerated() {
            for (j, label) in pair.enumerated() { controls[label] = CGPoint(x: 16 + j*25, y: first - 12 + i*25) }
        }
        // Locate both dark separator lines, then measure the swatches instead of assuming
        // that the default palette is installed. Seasonal themes change the actual colors.
        func separator(_ y: Int) -> Bool { (35..<290).count(where: { intensity($0, y) < 310 }) >= 175 }
        guard let row = ((h-125)..<(h-32)).first(where: { separator($0) && separator($0+16) }),
              row > first+175 else { return nil }
        var colors: [(String, CGPoint)] = []
        for y in [row+7, row+23] {
            for x in stride(from: 41, through: 281, by: 16) {
                let p = 4*(y*w+x)
                guard [-2,-1,2,4].allSatisfy({ dx in
                    (0..<3).allSatisfy { abs(Int(bytes[p+$0])-Int(bytes[p+dx*4+$0])) < 16 }
                }) else { continue }
                colors.append((String(format: "#%02X%02X%02X", bytes[p], bytes[p+1], bytes[p+2]), CGPoint(x: x, y: y)))
            }
        }
        guard colors.count >= 12 else { return nil }
        // The paper is bounded by a different workspace color. Use the first long white
        // span; content drawn in later frames should not shrink an established workspace.
        let start = first-19
        for y in start..<min(start+16,row) {
            guard let x = (55..<90).first(where: { intensity($0,y) > 745 }) else { continue }
            let end = (x..<w).first(where: { intensity($0,y) < 725 }) ?? w
            guard end-x > 240 else { continue }
            let bottom = (y..<row).first(where: { intensity(x+5,$0) < 725 }) ?? row
            guard bottom-y > 180 else { continue }
            let pressed = controls.filter { _, p in intensity(Int(p.x), Int(p.y)+12) > 475 }
            let active = pressed.count == 1 ? pressed.keys.first : nil
            let index = 4*((row+12)*w+14)
            let foreground = String(format: "#%02X%02X%02X", bytes[index], bytes[index+1], bytes[index+2])
            var style: String?
            if let active, rows.suffix(2).joined().contains(active), first+232 < row {
                let options = ["outline", "outline and background", "solid foreground"]
                let selected = options.indices.filter { bytes[4*((first+190+$0*21)*w+11)] < 100 }
                if selected.count == 1, let i = selected.first { style = options[i] }
            }
            var samples: [UInt8] = []
            let step = max(2, max(bottom-y, end-x) / 320)
            for py in stride(from: y+3, to: bottom-3, by: step) {
                for px in stride(from: x+3, to: end-3, by: step) {
                    let i = 4*(py*w+px)
                    samples.append(bytes[i]); samples.append(bytes[i+1]); samples.append(bytes[i+2])
                }
            }
            return Self(paper: CGRect(x: x, y: y, width: end-x, height: bottom-y).insetBy(dx: 3, dy: 3),
                        controls: controls, swatches: colors, active: active, foreground: foreground, shapeStyle: style, samples: samples)
        }
        return nil
    }

    public var state: String {
        "Current tool: \(active ?? "uncertain"); foreground \(foreground)" + (shapeStyle.map { "; style: \($0)" } ?? "")
    }

    /// Check all geometry against one version of the paper before dispatching any inputs.
    /// The model receives the violation and allowable range. It chooses how to revise the plan.
    public func batchIssue(_ parts: [ToolCall]) -> String? {
        guard parts.count <= Tools.shapeBatchLimit else { return "The batch has \(parts.count) entries. Split it into groups of at most \(Tools.shapeBatchLimit)." }
        let area = paper.insetBy(dx: -1, dy: -1)
        var previous: PlannedAction?
        for (i, call) in parts.enumerated() {
            guard let step = try? Step(call), case .act(_, let plan) = step, plan.modifiers.isEmpty else {
                return "Invalid action \(i+1). Use only named clicks and shape drags."
            }
            switch plan.action {
            case .press(let id):
                if !["ellipse", "rectangle", "solid", "outline"].contains(id.lowercased()) &&
                    !(id.count == 6 && id.allSatisfy(\.isHexDigit) && center(for: id) != nil) {
                    return "Unknown control at action \(i+1). Use only the current control IDs."
                }
            case let .drag(x, y, x2, y2):
                if previous?.action == plan.action {
                    return "Actions \(i) and \(i+1) would paint exactly the same pixels. Remove the duplicate or use different positions."
                }
                if !area.contains(CGPoint(x: x, y: y)) || !area.contains(CGPoint(x: x2, y: y2)) {
                    let dx = abs(x2-x)/2, dy = abs(y2-y)/2
                    guard dx*2 <= paper.width, dy*2 <= paper.height else { return "Action \(i+1) is larger than the paper." }
                    return "Action \(i+1) extends beyond the paper. For that size its final center must be within x=\(Int(ceil(paper.minX+dx)))…\(Int(floor(paper.maxX-dx))), y=\(Int(ceil(paper.minY+dy)))…\(Int(floor(paper.maxY-dy))). Account for all offsets. Revise the layout."
                }
            default: return "Use named clicks and shape drags only."
            }
            previous = plan
        }
        return nil
    }

    /// Names refer to controls on this screen. The panel is conditional on the visibly
    /// selected tool. Re-read it after switching tools, before pressing any panel option.
    public func center(for id: String) -> CGPoint? {
        let name = id.lowercased()
        if let tool = controls.first(where: { $0.key.lowercased().replacingOccurrences(of: " ", with: "_") == name }) { return tool.value }
        if let color = swatches.first(where: { $0.color.lowercased() == name || $0.color.lowercased().dropFirst() == name }) { return color.center }
        guard shapeStyle != nil, let p = controls["Ellipse"], let dy = ["outline":27, "solid":69][name] else { return nil }
        return CGPoint(x: p.x+12, y: p.y+CGFloat(dy))
    }

    public var namedControls: String {
        let colors = swatches.map(\.color)
        let third = Int(paper.height/3)
        let clearance = max(0, third - 8)
        let sizing = [0.4, 0.5, 0.6].map { ratio in
            let offset = Int(Double(clearance)*ratio)
            return "radius \(offset) → max diameter \(2*(clearance-offset))"
        }.joined(separator: "; ")
        return "Paper interior x=\(Int(paper.minX))…\(Int(paper.maxX)), y=\(Int(paper.minY))…\(Int(paper.maxY)).\n" +
            "Vertical centerline x=\(Int(paper.midX)). Upper two-thirds: center (\(Int(paper.midX)),\(Int(paper.minY)+third)), margin \(third-1)px; lower third starts at y=\(Int(paper.minY)+2*third).\n" +
            "Size limits for circular arrangements within that area, including an 8px inset: \(sizing).\n" +
            "Clickable tool IDs: rectangle, ellipse. Clickable color IDs: \(colors.joined(separator: ", ")).\n" +
            "After selecting rectangle or ellipse, style IDs: solid (foreground color), outline."
    }

    /// Render in the coordinate system of the model's screenshot, including any downsizing.
    public func describe(transform: CGAffineTransform = .identity) -> String {
        func position(_ p: CGPoint) -> String {
            let mapped = p.applying(transform)
            return "\(Int(mapped.x.rounded())),\(Int(mapped.y.rounded()))"
        }
        let tools = controls.keys.sorted().compactMap { name in controls[name].map { "\(name)@\(position($0))" } }
        let colors = swatches.map { "\($0.color)@\(position($0.center))" }
        var text = "[screen map, x,y] paper interior \(position(paper.origin)) to \(position(CGPoint(x: paper.maxX, y: paper.maxY))); center \(position(CGPoint(x: paper.midX, y: paper.midY)))\n" +
            "Tool centers: " + tools.joined(separator: " ") + "\nColor centers: " + colors.joined(separator: " ")
        if let p = controls["Ellipse"] {
            let a = CGPoint(x: p.x+12, y: p.y+27)
            text += "\nShape tools use bounding-box drags. After selecting a shape, its style panel offers outline@\(position(a)), outline and background@\(position(CGPoint(x: a.x, y: a.y+21))), solid foreground@\(position(CGPoint(x: a.x, y: a.y+42)))."
        }
        return text
    }
}
