/// Delta-atlas layout: shelf packing of change crops into one image.
public enum AtlasLayout {
    /// Coloured outline around each crop.
    public static let border = 2
    /// Label tab above the top-left corner of each crop.
    public static let tabH = 20
    public static let tabW = 20
    /// Space between cells.
    public static let gap = 6

    public struct Layout: Equatable, Sendable {
        public var width: Int
        public var height: Int
        /// Where each crop's *content* lands (border and tab are outside).
        public var dst: [IRect]
        public var scale: Double
    }

    static func evenScaled(_ v: Int, _ s: Double) -> Int {
        max(2, Int((Double(v) * s / 2).rounded()) * 2)
    }

    /// A full frame of `w`×`h`, downscaled so the longest side is ≤ `maxSide`.
    public static func full(width w: Int, height h: Int, maxSide: Int) -> Layout {
        let s = min(1, Double(maxSide) / Double(max(w, h)))
        let (dw, dh) = s < 1 ? (evenScaled(w, s), evenScaled(h, s)) : (w & ~1, h & ~1)
        return Layout(width: dw, height: dh, dst: [IRect(0, 0, dw, dh)], scale: s)
    }

    /// The whole cell (tab + border + content) occupied by a content rect.
    public static func cell(of d: IRect) -> IRect {
        IRect(d.x - border, d.y - border - tabH, max(d.w + 2 * border, tabW), d.h + 2 * border + tabH)
    }

    /// Shelf-pack crops of the given (even) sizes, at native resolution unless the atlas would
    /// exceed `maxSide`, in which case everything is scaled down uniformly.
    public static func pack(_ sizes: [(Int, Int)], maxSide: Int) -> Layout {
        var s = 1.0
        var last = Layout(width: 2, height: 2, dst: [], scale: 1)
        for _ in 0..<40 {
            let scaled = sizes.map { s < 1 ? (evenScaled($0.0, s), evenScaled($0.1, s)) : $0 }
            let cells = scaled.map { (max($0.0 + 2 * border, tabW), $0.1 + 2 * border + tabH) }
            let widest = cells.map(\.0).max() ?? 2
            let area = cells.reduce(0.0) { $0 + Double($1.0 + gap) * Double($1.1 + gap) }
            let target = min(max(Int((area * 1.1).squareRoot()), widest), max(maxSide, widest))
            let order = cells.indices.sorted { cells[$0].1 > cells[$1].1 }
            var dst = Array(repeating: IRect.zero, count: sizes.count)
            var x = 0, y = 0, shelfH = 0, usedW = 0
            for i in order {
                let (cw, ch) = cells[i]
                if x > 0 && x + cw > target {
                    y += shelfH + gap; x = 0; shelfH = 0
                }
                dst[i] = IRect(x + border, y + tabH + border, scaled[i].0, scaled[i].1)
                x += cw
                usedW = max(usedW, x)
                x += gap
                shelfH = max(shelfH, ch)
            }
            let w = (max(usedW, 2) + 1) & ~1, h = (max(y + shelfH, 2) + 1) & ~1
            last = Layout(width: w, height: h, dst: dst, scale: s)
            if w <= maxSide && h <= maxSide { return last }
            s *= Double(maxSide) / Double(max(w, h)) * 0.98
        }
        return last
    }
}
