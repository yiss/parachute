import CoreGraphics

/// Reads the visible five-square rows of the standard NYT board. No word list or guess generation.
public struct WordleBoard: Equatable, Sendable {
    private static let outline = UInt8(ascii: "-")
    public private(set) var scored: [String] = []
    public private(set) var empty = 0

    /// The win banner can cover the first row. Keep only previously observed rows;
    /// the new green row must be visible at the expected position above the blanks.
    public func afterSubmission(previous: [String]) -> [String]? {
        guard previous.count < 6, let last = scored.last, previous.count + 1 + empty == 6 else { return nil }
        if scored.count == previous.count + 1, scored.starts(with: previous) { return scored }
        guard last == "GGGGG", scored.count == previous.count,
              scored.dropLast().elementsEqual(previous.dropFirst()) else { return nil }
        return previous + [last]
    }

    public static func read(_ image: CGImage) -> Self {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let bytes = ctx.data else { return Self() }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        defer { withExtendedLifetime(ctx) {} }
        let pixels = bytes.assumingMemoryBound(to: UInt8.self)
        // G/Y/B = green, yellow, gray. A light outline has a separate shade; in
        // dark mode the outline and the gray tiles have the same color.
        func color(_ x: Int, _ y: Int) -> UInt8 {
            let i = 4 * (y * w + x)
            let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
            if (115...190).contains(g), g - r > 33, g - b > 28 { return UInt8(ascii: "G") }
            if (157...221).contains(r), abs(r - g) < 42, g - b > 57 { return UInt8(ascii: "Y") }
            if max(r, g, b) - min(r, g, b) < 21 {
                if (42...76).contains(g) || (107...138).contains(g) { return UInt8(ascii: "B") }
                if (191...231).contains(g) { return outline }
            }
            return 0
        }
        var board = Self()
        var y = 0
        while y < h {
            defer { y += 1 }
            var edges: [Range<Int>] = []
            var x = 0
            while x < w {
                let mark = color(x, y), start = x
                x += 1
                while x < w && color(x, y) == mark { x += 1 }
                if mark != 0, (36...70).contains(x - start) { edges.append(start..<x) }
            }
            guard edges.count == 5, abs(edges[0].lowerBound + edges[4].upperBound - w) <= 6 else { continue }
            let side = edges[2].count
            guard y + side + 2 < h, edges.allSatisfy({ abs($0.count - side) <= 3 }),
                  zip(edges, edges.dropFirst()).allSatisfy({ (3...8).contains($1.lowerBound - $0.upperBound) }) else { continue }
            let marks = edges.map { color($0.lowerBound + 8, y) }
            // Sample inside the four corners away from glyphs and antialiased borders.
            let interior = edges.map { edge in
                [edge.lowerBound + 8, edge.upperBound - 9].flatMap { x in
                    [color(x, y + 8), color(x, y + side - 9)]
                }
            }
            let filled = zip(marks, interior).allSatisfy { mark, samples in
                mark != outline && samples.allSatisfy { $0 == mark }
            }
            if board.empty == 0, filled {
                board.scored.append(String(decoding: marks, as: UTF8.self))
            } else if interior.allSatisfy({ $0.allSatisfy { $0 == 0 } }), edges.allSatisfy({ edge in
                // An empty square must also have the opposing border. This excludes
                // the lower edge of a tile and partially revealed or occupied rows.
                let center = edge.lowerBound + edge.count / 2
                return (-3...2).contains { color(center, y + side + $0) == color(center, y) }
            }) {
                board.empty += 1
            } else { continue }
            y += side - 3
            if board.empty + board.scored.count == 6 { break }
        }
        return board
    }
}
