import CoreGraphics
import Foundation

/// A visual adapter for the default play2048.co theme. This reads current pixels independently
/// of the previous observation, keys pressed, or the site's internal board representation.
public enum SlidingGrid {
    public static func read(_ image: CGImage) -> NumericGrid? {
        let scale = min(1, 960.0 / Double(max(image.width, image.height)))
        let w = Int(Double(image.width) * scale), h = Int(Double(image.height) * scale)
        guard min(w, h) >= 160,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue), let raw = ctx.data else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        defer { withExtendedLifetime(ctx) {} }
        let p = raw.assumingMemoryBound(to: UInt8.self)
        func border(_ x: Int, _ y: Int) -> Bool {
            let i = 4 * (y * w + x)
            return Int(p[i]) - Int(p[i+2]) > 18 && abs(Int(p[i]) - 154) < 16 && abs(Int(p[i+1]) - 138) < 15 && abs(Int(p[i+2]) - 119) < 17
        }
        // Find the two long outer edges. Check the center gutter to exclude rectangular panels.
        var top = 0, bottom = 0, left = 0, right = 0
        for x in stride(from: 0, to: w, by: 2) {
            var start = 0
            for y in 0...h where y == h || !border(x, y) {
                if y - start > 150 {
                    if y - start > bottom - top + 12 {
                        top = start; bottom = y; left = x; right = x
                    } else if abs(start - top) <= 14, abs(y - bottom) <= 14 {
                        top = min(top, start); bottom = max(bottom, y); right = x
                    }
                }
                start = y + 1
            }
        }
        let side = right - left + 2, height = bottom - top
        guard side > 150, abs(side - height) < max(12, side / 20),
              border((left + right) / 2, (top + bottom) / 2) else { return nil }
        // Sample the upper band on both sides of the numeral. A transition or occlusion
        // yields an unknown board; it must never turn a missing observation into an empty cell.
        let colors = [[189,172,151],[238,228,218],[235,216,182],[242,177,119],[246,147,96],
                      [247,126,97],[247,99,65],[241,209,103],[243,209,86]]
        let wide = [[186,173,153],[236,228,219],[232,217,186],[232,180,128],[232,153,107],
                    [231,133,105],[229,109,76],[236,211,125],[238,211,108]]
        let middle = 4 * (((top + bottom) / 2) * w + (left + right) / 2)
        let palette = Int(p[middle]) - Int(p[middle + 2]) < 32 ? wide : colors
        var cells: [Int?] = []
        for i in 0..<16 {
            let y = top + (40 + 120 * (i / 4)) * height / 492
            var code: Int?
            for dx in [22, 26, 105, 109] {
                let x = left + (dx + 120 * (i % 4)) * side / 492
                let offset = 4 * (y * w + x)
                let costs = palette.map { rgb in
                    abs(Int(p[offset]) - rgb[0]) + abs(Int(p[offset+1]) - rgb[1]) + abs(Int(p[offset+2]) - rgb[2])
                }
                guard let best = costs.min(), best <= 26, let index = costs.firstIndex(of: best),
                      code == nil || code == index else { return nil }
                code = index
            }
            guard let code else { return nil }
            cells.append(code == 0 ? nil : 1 << code)
        }
        guard cells.contains(where: { $0 != nil }) else { return nil }
        return NumericGrid(columns: 4, cells: cells)
    }

    /// Legal-input evidence for this type of grid. An occupied cell needs a gap or an equal
    /// neighbor in the direction of travel. No lookahead, scoring, recommendation or key selection.
    public static func blocked(_ grid: NumericGrid) -> [String] {
        let directions = [("up",0,-1), ("down",0,1), ("left",-1,0), ("right",1,0)]
        return directions.compactMap { name, dx, dy -> String? in
            for i in grid.cells.indices where grid.cells[i] != nil {
                let x = i % grid.columns + dx, y = i / grid.columns + dy
                guard (0..<grid.columns).contains(x), (0..<grid.rows).contains(y) else { continue }
                let other = grid.cells[y * grid.columns + x]
                if other == nil || other == grid.cells[i] { return nil }
            }
            return name
        }
    }

    /// Return control to the model when the entire remaining sequence has no effect.
    /// The next key need not work if a later key in this same plan could change the grid.
    public static func exhausted(_ remaining: ArraySlice<String>, on grid: NumericGrid) -> Bool {
        guard !remaining.isEmpty else { return false }
        let blocked = Set(blocked(grid))
        return remaining.allSatisfy(blocked.contains)
    }

    /// A pre-input capture can remain the latest frame while the game animates. Wall-clock
    /// age alone does not make that capture evidence about the most recent input.
    public static func settled(capturedAt: Double, stableSince: Double, lastInput: Double) -> Bool {
        capturedAt - lastInput >= 0.13 && capturedAt - stableSince >= 0.055
    }

    /// A merge preserves the sum; each successful slide adds exactly 2 or 4. Bound the
    /// number of ineffective inputs without predicting a spawn or evaluating a future move.
    public static func progress(from previous: NumericGrid, to current: NumericGrid, sent: Int) -> String? {
        guard previous.columns == current.columns, previous.rows == current.rows, (1...32).contains(sent) else { return nil }
        let gain = current.cells.compactMap { $0 }.reduce(0, +) - previous.cells.compactMap { $0 }.reduce(0, +)
        guard gain >= 0, gain <= 4 * sent, gain.isMultiple(of: 2) else { return nil }
        let minimum = (gain + 3) / 4, maximum = min(sent, gain / 2)
        let range = minimum == maximum ? "\(minimum)" : "\(minimum)–\(maximum)"
        return "\(range) effective slides in \(sent) keys (+\(gain) tile value)." +
            (maximum < sent ? " At least \(sent - maximum) keys had no effect." : "")
    }

    public static func describe(_ grid: NumericGrid, previous: NumericGrid?) -> String {
        let blocked = blocked(grid)
        func edges(_ g: NumericGrid) -> String {
            guard let peak = g.cells.compactMap({ $0 }).max() else { return "empty" }
            let positions = g.cells.indices.filter { g.cells[$0] == peak }
            var result: [String] = []
            if positions.contains(where: { $0 < g.columns }) { result.append("top") }
            if positions.contains(where: { $0 >= g.cells.count - g.columns }) { result.append("bottom") }
            if positions.contains(where: { $0 % g.columns == 0 }) { result.append("left") }
            if positions.contains(where: { $0 % g.columns == g.columns - 1 }) { result.append("right") }
            return result.isEmpty ? "interior" : result.joined(separator: ",")
        }
        var text = grid.describe(previous: previous) + "\nEdges containing a maximum: " + edges(grid)
        if let previous { text += " (previous: \(edges(previous)))" }
        return text + "\nBlocked directions now: " + (blocked.isEmpty ? "none" : blocked.joined(separator: ", "))
    }
}
