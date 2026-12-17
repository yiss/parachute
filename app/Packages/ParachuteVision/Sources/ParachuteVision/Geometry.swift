import CoreGraphics

/// Integer pixel (or tile) rectangle, origin top-left.
public struct IRect: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var x: Int, y: Int, w: Int, h: Int

    public init(_ x: Int, _ y: Int, _ w: Int, _ h: Int) {
        self.x = x; self.y = y; self.w = w; self.h = h
    }

    public static let zero = IRect(0, 0, 0, 0)
    public var right: Int { x + w }
    public var bottom: Int { y + h }
    public var area: Int { w * h }
    public var isEmpty: Bool { w <= 0 || h <= 0 }
    public var cgRect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
    public var description: String { "(\(x),\(y),\(w),\(h))" }

    public func intersects(_ o: IRect) -> Bool {
        x < o.right && o.x < right && y < o.bottom && o.y < bottom
    }

    public func intersection(_ o: IRect) -> IRect {
        let nx = max(x, o.x), ny = max(y, o.y)
        let r = min(right, o.right), b = min(bottom, o.bottom)
        return r <= nx || b <= ny ? .zero : IRect(nx, ny, r - nx, b - ny)
    }

    public func union(_ o: IRect) -> IRect {
        let nx = min(x, o.x), ny = min(y, o.y)
        return IRect(nx, ny, max(right, o.right) - nx, max(bottom, o.bottom) - ny)
    }

    /// Grow by `pad` on every side, clipped to `w`×`h`.
    public func padClip(_ pad: Int, _ fw: Int, _ fh: Int) -> IRect {
        let nx = max(0, x - pad), ny = max(0, y - pad)
        let r = min(fw, right + pad), b = min(fh, bottom + pad)
        return IRect(nx, ny, max(0, r - nx), max(0, b - ny))
    }

    /// Snap outwards to even coordinates (4:2:0 chroma alignment), clipped to the even frame.
    public func evenOut(_ fw: Int, _ fh: Int) -> IRect {
        let nx = x & ~1, ny = y & ~1
        let r = min((right + 1) & ~1, fw & ~1), b = min((bottom + 1) & ~1, fh & ~1)
        return IRect(nx, ny, max(0, r - nx), max(0, b - ny))
    }
}

/// A connected component of tiles; bounds in tile units, `x1`/`y1` exclusive.
struct Comp: Equatable {
    var x0: Int, y0: Int, x1: Int, y1: Int, count: Int
    var tilesW: Int { x1 - x0 }
    var tilesH: Int { y1 - y0 }
    var bboxTiles: Int { tilesW * tilesH }
    func px(tile: Int, width: Int, height: Int) -> IRect {
        let x = x0 * tile, y = y0 * tile
        return IRect(x, y, min(x1 * tile, width) - x, min(y1 * tile, height) - y)
    }
}

/// 8-connected component labelling over a sparse set of tiles, with preallocated buffers.
struct Labeler {
    private var stamp: [UInt32]
    private var compID: [Int32]
    private var stack: [Int32]
    private var epoch: UInt32 = 0
    private(set) var comps: [Comp] = []

    init(count: Int) {
        stamp = Array(repeating: 0, count: count)
        compID = Array(repeating: 0, count: count)
        stack = []
        stack.reserveCapacity(count)
        comps.reserveCapacity(256)
    }

    /// Label `tiles`; `member(t)` must be true exactly for the tiles in the list.
    mutating func run(tilesX: Int, tilesY: Int, tiles: [Int32], member: (Int) -> Bool) {
        comps.removeAll(keepingCapacity: true)
        epoch &+= 2
        if epoch < 2 {
            for i in stamp.indices { stamp[i] = 0 }
            epoch = 2
        }
        let seen = epoch
        for start in tiles {
            let s = Int(start)
            if stamp[s] == seen { continue }
            let id = Int32(comps.count)
            var c = Comp(x0: s % tilesX, y0: s / tilesX, x1: s % tilesX + 1, y1: s / tilesX + 1, count: 0)
            stamp[s] = seen
            stack.append(start)
            while let t32 = stack.popLast() {
                let t = Int(t32)
                compID[t] = id
                c.count += 1
                let x = t % tilesX, y = t / tilesX
                c.x0 = min(c.x0, x); c.y0 = min(c.y0, y)
                c.x1 = max(c.x1, x + 1); c.y1 = max(c.y1, y + 1)
                for ny in max(0, y - 1)...min(tilesY - 1, y + 1) {
                    for nx in max(0, x - 1)...min(tilesX - 1, x + 1) {
                        let nt = ny * tilesX + nx
                        if stamp[nt] != seen && member(nt) {
                            stamp[nt] = seen
                            stack.append(Int32(nt))
                        }
                    }
                }
            }
            comps.append(c)
        }
    }

    /// Component index of a tile labelled by the last `run` (member tiles only).
    func comp(of t: Int) -> Int? {
        stamp[t] == epoch ? Int(compID[t]) : nil
    }
}

/// Merge rectangles that intersect (after `gap` padding); then, while there are more than `max`,
/// merge the pair whose union adds the least area.
func mergeRects(_ rects: inout [IRect], gap: Int, max maxCount: Int) {
    var merged = true
    while merged {
        merged = false
        outer: for i in rects.indices {
            for j in (i + 1)..<rects.count {
                let a = IRect(rects[i].x - gap, rects[i].y - gap, rects[i].w + 2 * gap, rects[i].h + 2 * gap)
                if a.intersects(rects[j]) {
                    rects[i] = rects[i].union(rects[j])
                    rects.remove(at: j)
                    merged = true
                    break outer
                }
            }
        }
    }
    while rects.count > Swift.max(1, maxCount) {
        var best = (0, 1, Int.max)
        for i in rects.indices {
            for j in (i + 1)..<rects.count {
                let cost = rects[i].union(rects[j]).area - rects[i].area - rects[j].area
                if cost < best.2 { best = (i, j, cost) }
            }
        }
        rects[best.0] = rects[best.0].union(rects[best.1])
        rects.remove(at: best.1)
        mergeRects(&rects, gap: 0, max: Int.max)
    }
}
