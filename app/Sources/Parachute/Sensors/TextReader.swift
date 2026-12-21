import AppKit
import ParachuteKit
import Vision

/// A piece of on-screen text found by Vision, in global points (top-left origin, like AX frames).
struct TextNode: Sendable, Equatable {
    enum Kind: String, Sendable { case button, text }
    var text: String
    var frame: CGRect
    var confidence: Float
    var kind: Kind
}

/// Fills gaps in the accessibility graph with on-device text recognition: finds the parts of a
/// window that show something AX doesn't describe, reads the text there, and merges it with the
/// AX elements (labels for unlabelled controls, extra nodes for the rest).
enum TextReader {
    /// Tuning knobs; `read(image:imageFrame:regions:minConfidence:)` uses the defaults.
    struct Options: Sendable {
        /// Vision's language correction (slower; tends to "fix" UI words and identifiers).
        var languageCorrection = false
        /// Regions that fill at least this fraction of their bounding box are read in one request.
        var unionFraction: CGFloat = 0.7
        /// A gap between words wider than this many line heights splits a line in two
        /// ("Contents   hide" → "Contents", "hide").
        var splitGap: CGFloat = 0.9
    }

    // MARK: - Regions

    /// Tiles (`tile` points, default 32) inside `window` that show content (not flat) but are not covered by any
    /// of `covered` (AX element frames, global points), merged into a few rectangles (global points).
    /// `image` shows `imageFrame` (global points) at any pixel scale.
    static func uncoveredRegions(window: CGRect, covered: [CGRect], image: CGImage, imageFrame: CGRect, tile: CGFloat = 32) -> [CGRect] {
        ContentGrid(window: window, covered: covered, image: image, imageFrame: imageFrame, tile: tile)?.regions() ?? []
    }

    /// Per-tile content statistics of a window, computed on a downsampled grayscale copy.
    struct ContentGrid {
        static let samplesPerTile = 8
        static let minStd: Float = 3
        static let minGradient: Float = 2.5
        static let maxRegions = 8

        let bounds: CGRect
        let tile: CGFloat
        let cols: Int
        let rows: Int
        /// Per tile (row-major): luminance standard deviation and mean absolute gradient of the
        /// uncovered samples (0–255 scale); -1 when (mostly) covered.
        private(set) var std: [Float]
        private(set) var gradient: [Float]

        init?(window: CGRect, covered: [CGRect], image: CGImage, imageFrame: CGRect, tile: CGFloat) {
            let win = window.standardized.intersection(imageFrame.standardized)
            guard tile >= 4, !win.isNull, win.width >= 1, win.height >= 1, image.width > 0, image.height > 0 else { return nil }
            let cols = Int((win.width / tile).rounded(.up)), rows = Int((win.height / tile).rounded(.up))
            let s = Self.samplesPerTile, step = tile / CGFloat(s)
            let sw = cols * s, sh = rows * s, bpr = (sw + 15) & ~15
            let grid = CGRect(x: win.minX, y: win.minY, width: CGFloat(cols) * tile, height: CGFloat(rows) * tile)

            // Downsampled luminance of the window (the grid may extend past it; those samples count as covered).
            let sx = CGFloat(image.width) / imageFrame.width, sy = CGFloat(image.height) / imageFrame.height
            let px = CGRect(x: (win.minX - imageFrame.minX) * sx, y: (win.minY - imageFrame.minY) * sy,
                            width: win.width * sx, height: win.height * sy)
                .integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard !px.isNull, px.width >= 1, px.height >= 1, let crop = image.cropping(to: px) else { return nil }
            let top = (px.minY / sy + imageFrame.minY - grid.minY) / step
            let dst = CGRect(x: (px.minX / sx + imageFrame.minX - grid.minX) / step, y: 0,
                             width: px.width / sx / step, height: px.height / sy / step)
            var gray = [UInt8](repeating: 0, count: bpr * sh)
            let drawn = gray.withUnsafeMutableBytes { buf -> Bool in
                guard let ctx = CGContext(data: buf.baseAddress, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: bpr,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
                else { return false }
                ctx.interpolationQuality = .medium
                ctx.draw(crop, in: dst.offsetBy(dx: 0, dy: CGFloat(sh) - top - dst.height))
                return true
            }
            guard drawn else { return nil }

            // Coverage per sample (a sample is covered when its centre is inside a covered rect, grown
            // by most of a sample so borders and shadows of AX elements don't count as content):
            // a 2D difference array, then prefix sums.
            let w1 = sw + 1
            var cover = [Int32](repeating: 0, count: w1 * (sh + 1))
            func mark(_ r: CGRect) {
                let e = r.intersection(grid)
                guard !e.isNull, e.width > 0, e.height > 0 else { return }
                let x0 = max(0, min(sw, Int(((e.minX - grid.minX) / step - 0.5).rounded(.up))))
                let x1 = max(0, min(sw, Int(((e.maxX - grid.minX) / step - 0.5).rounded(.up))))
                let y0 = max(0, min(sh, Int(((e.minY - grid.minY) / step - 0.5).rounded(.up))))
                let y1 = max(0, min(sh, Int(((e.maxY - grid.minY) / step - 0.5).rounded(.up))))
                guard x1 > x0, y1 > y0 else { return }
                cover[y0 * w1 + x0] += 1; cover[y0 * w1 + x1] -= 1
                cover[y1 * w1 + x0] -= 1; cover[y1 * w1 + x1] += 1
            }
            let grow = step * 0.75
            for r in covered where !r.isNull && !r.isInfinite { mark(r.standardized.insetBy(dx: -grow, dy: -grow)) }
            mark(CGRect(x: win.maxX, y: grid.minY, width: grid.maxX - win.maxX, height: grid.height))
            mark(CGRect(x: grid.minX, y: win.maxY, width: grid.width, height: grid.maxY - win.maxY))
            for y in 0...sh {
                var run: Int32 = 0
                for x in 0...sw {
                    let i = y * w1 + x
                    run += cover[i]
                    cover[i] = run + (y > 0 ? cover[i - w1] : 0)
                }
            }

            var std = [Float](repeating: -1, count: cols * rows), gradient = std
            let minSamples = s * s / 4
            gray.withUnsafeBufferPointer { g in
                cover.withUnsafeBufferPointer { c in
                    for ty in 0..<rows {
                        for tx in 0..<cols {
                            var n = 0, sum = 0, sumSq = 0, gSum = 0, gN = 0
                            for y in ty * s..<(ty + 1) * s {
                                for x in tx * s..<(tx + 1) * s where c[y * w1 + x] == 0 {
                                    let v = Int(g[y * bpr + x])
                                    n += 1; sum += v; sumSq += v * v
                                    if x + 1 < (tx + 1) * s, c[y * w1 + x + 1] == 0 { gSum += abs(v - Int(g[y * bpr + x + 1])); gN += 1 }
                                    if y + 1 < (ty + 1) * s, c[(y + 1) * w1 + x] == 0 { gSum += abs(v - Int(g[(y + 1) * bpr + x])); gN += 1 }
                                }
                            }
                            guard n >= minSamples else { continue }
                            let mean = Float(sum) / Float(n)
                            std[ty * cols + tx] = (max(0, Float(sumSq) / Float(n) - mean * mean)).squareRoot()
                            gradient[ty * cols + tx] = gN > 0 ? Float(gSum) / Float(gN) : 0
                        }
                    }
                }
            }
            self.bounds = win; self.tile = tile; self.cols = cols; self.rows = rows
            self.std = std; self.gradient = gradient
        }

        func isContent(_ i: Int) -> Bool { std[i] >= Self.minStd || gradient[i] >= Self.minGradient }

        /// Content tiles grouped (tiles at most one tile apart join), as bounding rectangles in
        /// global points: overlapping or adjacent ones merged, single tiles dropped, at most
        /// `maxRegions` (largest first), returned top to bottom.
        func regions() -> [CGRect] {
            struct Box { var x0, y0, x1, y1: Int; var area: Int { (x1 - x0 + 1) * (y1 - y0 + 1) } }
            var label = [Int32](repeating: -1, count: cols * rows)
            var boxes: [Box] = []
            var stack: [Int] = []
            for start in 0..<(cols * rows) where label[start] < 0 && isContent(start) {
                let id = Int32(boxes.count)
                var box = Box(x0: start % cols, y0: start / cols, x1: start % cols, y1: start / cols)
                label[start] = id
                stack.append(start)
                while let i = stack.popLast() {
                    let x = i % cols, y = i / cols
                    box.x0 = min(box.x0, x); box.x1 = max(box.x1, x); box.y0 = min(box.y0, y); box.y1 = max(box.y1, y)
                    for ny in max(0, y - 2)...min(rows - 1, y + 2) {
                        for nx in max(0, x - 2)...min(cols - 1, x + 2) {
                            let j = ny * cols + nx
                            if label[j] < 0, isContent(j) { label[j] = id; stack.append(j) }
                        }
                    }
                }
                boxes.append(box)
            }
            var merged = true
            while merged {
                merged = false
                outer: for a in boxes.indices {
                    for b in boxes.indices where b > a {
                        let p = boxes[a], q = boxes[b]
                        if p.x0 <= q.x1 + 2, q.x0 <= p.x1 + 2, p.y0 <= q.y1 + 2, q.y0 <= p.y1 + 2 {
                            boxes[a] = Box(x0: min(p.x0, q.x0), y0: min(p.y0, q.y0), x1: max(p.x1, q.x1), y1: max(p.y1, q.y1))
                            boxes.remove(at: b)
                            merged = true
                            break outer
                        }
                    }
                }
            }
            let kept = boxes.filter { $0.area >= 2 }
                .sorted { ($0.area, -$0.y0, -$0.x0) > ($1.area, -$1.y0, -$1.x0) }
                .prefix(Self.maxRegions)
            let pad = tile / 4
            return kept.map { b in
                CGRect(x: bounds.minX + CGFloat(b.x0) * tile, y: bounds.minY + CGFloat(b.y0) * tile,
                       width: CGFloat(b.x1 - b.x0 + 1) * tile, height: CGFloat(b.y1 - b.y0 + 1) * tile)
                    .insetBy(dx: -pad, dy: -pad).intersection(bounds)
            }
            .sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
        }
    }

    // MARK: - Reading

    /// Reads text in `regions` (global points) of `image` (which shows `imageFrame`). Lines, with frames in global
    /// points. `kind` = .button for short lines (≤ 4 words, ≤ 40 chars) that sit on a box visibly different from its
    /// surroundings (a pill/button background or border), else .text. Synchronous; call off the main thread.
    static func read(image: CGImage, imageFrame: CGRect, regions: [CGRect], minConfidence: Float = 0.4) -> [TextNode] {
        read(image: image, imageFrame: imageFrame, regions: regions, minConfidence: minConfidence, options: Options())
    }

    static func read(image: CGImage, imageFrame: CGRect, regions: [CGRect], minConfidence: Float, options: Options) -> [TextNode] {
        readChecked(image: image, imageFrame: imageFrame, regions: regions, minConfidence: minConfidence, options: options) ?? []
    }

    /// nil means recognition failed. An empty result is a successful read of a blank region.
    static func readChecked(image: CGImage, imageFrame: CGRect, regions: [CGRect], minConfidence: Float = 0.4, options: Options = Options()) -> [TextNode]? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard imageFrame.width > 0, imageFrame.height > 0, !bounds.isEmpty else { return nil }
        let sx = bounds.width / imageFrame.width, sy = bounds.height / imageFrame.height
        // Regions in image pixels (top-left origin).
        let rois: [CGRect] = regions.compactMap { r in
            let p = CGRect(x: (r.minX - imageFrame.minX) * sx, y: (r.minY - imageFrame.minY) * sy, width: r.width * sx, height: r.height * sy)
                .integral.intersection(bounds)
            return p.isNull || p.width < 8 || p.height < 8 ? nil : p
        }
        guard !rois.isEmpty else { return [] }

        // Vision runs one request at a time (parallel requests don't finish sooner) and its cost
        // follows the area and amount of text, so regions that fill most of their bounding box are
        // read in one request (no text cut at region borders), scattered ones separately.
        let union = rois.reduce(CGRect.null) { $0.union($1) }
        let area = rois.reduce(0) { $0 + $1.width * $1.height }
        let together = rois.count > 1 && area >= options.unionFraction * union.width * union.height
        var raw: [RawLine] = []
        for roi in together ? [union] : rois {
            guard !Task.isCancelled, let found = recognize(image, roi: roi, minConfidence: minConfidence, languageCorrection: options.languageCorrection) else { return nil }
            raw += found
        }
        if together { raw.removeAll { line in !rois.contains { $0.contains(CGPoint(x: line.rect.midX, y: line.rect.midY)) } } }
        guard !raw.isEmpty else { return [] }

        // Luminance around the lines, for splitting them and spotting buttons.
        let reach = raw.reduce(CGRect.null) { $0.union($1.rect.insetBy(dx: -($1.rect.height * 2.5 + 6), dy: -($1.rect.height * 1.2 + 5))) }
        guard let gray = GrayImage(image, rect: reach.intersection(bounds)) else { return nil }

        var lines: [Line] = []
        for r in raw {
            for line in split(r, gray: gray, gap: options.splitGap) {
                // Overlapping regions can read the same line twice: keep the more confident one.
                if let k = lines.firstIndex(where: { $0.text.caseInsensitiveCompare(line.text) == .orderedSame && iou($0.rect, line.rect) > 0.5 }) {
                    if line.confidence > lines[k].confidence { lines[k] = line }
                } else {
                    lines.append(line)
                }
            }
        }
        lines.sort { ($0.rect.minY, $0.rect.minX) < ($1.rect.minY, $1.rect.minX) }

        return lines.map { line in
            let words = line.text.split(whereSeparator: \.isWhitespace).count
            let button = words <= 4 && line.text.count <= 40 && gray.sitsOnBox(line.rect)
            let frame = CGRect(x: imageFrame.minX + line.rect.minX / sx, y: imageFrame.minY + line.rect.minY / sy,
                               width: line.rect.width / sx, height: line.rect.height / sy)
            return TextNode(text: line.text, frame: frame, confidence: line.confidence, kind: button ? .button : .text)
        }
    }

    /// A line as Vision returns it; `rect` in image pixels, top-left origin.
    struct RawLine {
        var candidate: VNRecognizedText
        var rect: CGRect
        /// Maps a normalised Vision box (bottom-left origin, relative to the request's region) to image pixels.
        var roi: CGRect

        func pixels(_ b: CGRect) -> CGRect {
            CGRect(x: roi.minX + b.minX * roi.width, y: roi.maxY - b.maxY * roi.height, width: b.width * roi.width, height: b.height * roi.height)
        }
    }

    /// A final line; `rect` in image pixels, top-left origin.
    struct Line {
        var text: String
        var rect: CGRect
        var confidence: Float
    }

    /// One Vision request over `roi` (image pixels, top-left origin).
    static func recognize(_ image: CGImage, roi: CGRect, minConfidence: Float, languageCorrection: Bool) -> [RawLine]? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = languageCorrection
        request.regionOfInterest = CGRect(x: roi.minX / w, y: 1 - roi.maxY / h, width: roi.width / w, height: roi.height / h)
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first, candidate.confidence >= minConfidence else { return nil }
            var line = RawLine(candidate: candidate, rect: .zero, roi: roi)
            line.rect = line.pixels(observation.boundingBox)
            return line
        }
    }

    /// A text cursor blinking in front of a placeholder reads as a letter: "IType a message",
    /// "|Search". Dropped when an "I", "l" or "|" sits right before a capitalised word.
    static func dropCaret(_ text: String) -> String {
        guard text.range(of: #"^[Il|][A-Z][a-z]"#, options: .regularExpression) != nil else { return text }
        return String(text.dropFirst())
    }

    /// Splits a line where its words stand far apart ("Read   View source   View history"),
    /// drops icon glyphs Vision reads as text at the ends (bullets, chevrons, a magnifier "Q"),
    /// and fits each part's frame to its ink.
    static func split(_ raw: RawLine, gray: GrayImage, gap: CGFloat) -> [Line] {
        let string = raw.candidate.string
        var tokens: [Range<String.Index>] = []
        var i = string.startIndex
        while i < string.endIndex {
            guard !string[i].isWhitespace else { i = string.index(after: i); continue }
            var j = i
            while j < string.endIndex, !string[j].isWhitespace { j = string.index(after: j) }
            tokens.append(i..<j)
            i = j
        }
        func isIcon(_ k: Int) -> Bool {
            let t = string[tokens[k]]
            return !hasAlphanumerics(t) || (k == 0 && tokens.count > 1 && (t == "Q" || t == "Q."))
        }
        let ink = gray.inkColumns(raw.rect)
        let wide = ink.gaps(longerThan: max(2, gap * raw.rect.height))
        let strip = !tokens.isEmpty && (isIcon(0) || isIcon(tokens.count - 1))
        guard tokens.count > 1, !wide.isEmpty || strip else {
            guard hasAlphanumerics(string) else { return [] }
            let text = dropCaret(string.trimmingCharacters(in: .whitespaces))
            return [Line(text: text, rect: ink.fit(raw.rect, from: raw.rect.minX, to: raw.rect.maxX), confidence: raw.candidate.confidence)]
        }

        // Word boxes tile the line (each reaches to the next word), so the boundary between two
        // words is where one box ends; it splits the line when it falls in a wide ink gap.
        let boxes: [CGRect] = tokens.map { (try? raw.candidate.boundingBox(for: $0)).flatMap { $0.map { raw.pixels($0.boundingBox) } } ?? raw.rect }
        var groups: [[Int]] = [[0]]
        for k in 1..<tokens.count {
            let boundary = (boxes[k - 1].maxX + boxes[k].minX) / 2
            let slack = raw.rect.height * 0.25
            if wide.contains(where: { boundary >= $0.lowerBound - slack && boundary <= $0.upperBound + slack }) {
                groups.append([k])
            } else {
                groups[groups.count - 1].append(k)
            }
        }
        var lines: [Line] = []
        for var group in groups {
            while let first = group.first, isIcon(first) { group.removeFirst() }
            while let last = group.last, !hasAlphanumerics(string[tokens[last]]) { group.removeLast() }
            guard let first = group.first, let last = group.last else { continue }
            let text = dropCaret(String(string[tokens[first].lowerBound..<tokens[last].upperBound]))
            let from = max(raw.rect.minX, first == 0 ? raw.rect.minX : boxes[first].minX)
            let to = min(raw.rect.maxX, last == tokens.count - 1 ? raw.rect.maxX : boxes[last].maxX)
            lines.append(Line(text: text, rect: ink.fit(raw.rect, from: from, to: to), confidence: raw.candidate.confidence))
        }
        return lines
    }

    // MARK: - Pixels

    /// 8-bit luminance of part of an image, addressed in image pixels.
    struct GrayImage {
        let x0: Int, y0: Int, width: Int, height: Int, bpr: Int
        let pixels: [UInt8]

        init?(_ image: CGImage, rect: CGRect) {
            let r = rect.integral
            guard !r.isNull, r.width >= 1, r.height >= 1, let crop = image.cropping(to: r) else { return nil }
            x0 = Int(r.minX); y0 = Int(r.minY); width = Int(r.width); height = Int(r.height); bpr = (width + 15) & ~15
            var buffer = [UInt8](repeating: 0, count: bpr * height)
            let (w, h, b) = (width, height, bpr)
            let drawn = buffer.withUnsafeMutableBytes { buf -> Bool in
                guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: b,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
                else { return false }
                ctx.interpolationQuality = .none
                ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard drawn else { return nil }
            pixels = buffer
        }

        /// Integer pixel box of `r` clipped to this image (half-open).
        func box(_ r: CGRect) -> (x0: Int, y0: Int, x1: Int, y1: Int)? {
            let a = max(x0, Int(r.minX.rounded(.down))), b = min(x0 + width, Int(r.maxX.rounded(.up)))
            let c = max(y0, Int(r.minY.rounded(.down))), d = min(y0 + height, Int(r.maxY.rounded(.up)))
            return a < b && c < d ? (a, c, b, d) : nil
        }

        @inline(__always) func at(_ x: Int, _ y: Int) -> Int { Int(pixels[(y - y0) * bpr + (x - x0)]) }

        /// The most common luminance in a thin ring around `r` (the background behind text in it).
        func background(around r: CGRect) -> Int? {
            guard let inner = box(r) else { return nil }
            let m = max(2, Int(r.height / 5))
            guard let outer = box(r.insetBy(dx: -CGFloat(m), dy: -CGFloat(m))) else { return nil }
            var histogram = [Int](repeating: 0, count: 256)
            var n = 0
            for y in outer.y0..<outer.y1 {
                let insideRow = y >= inner.y0 && y < inner.y1
                for x in outer.x0..<outer.x1 where !(insideRow && x >= inner.x0 && x < inner.x1) {
                    histogram[at(x, y)] += 1; n += 1
                }
            }
            if n == 0 { for y in inner.y0..<inner.y1 { for x in inner.x0..<inner.x1 { histogram[at(x, y)] += 1 } } }
            var best = -1, value = 0
            for v in 0..<256 {
                var n = 0
                for u in max(0, v - 2)...min(255, v + 2) { n += histogram[u] }
                if n > best { best = n; value = v }
            }
            return value
        }

        struct Ink {
            var x0: Int
            var columns: [Bool]

            /// Runs of empty columns between the first and last inked one, in pixels.
            func gaps(longerThan length: CGFloat) -> [ClosedRange<CGFloat>] {
                guard let first = columns.firstIndex(of: true), let last = columns.lastIndex(of: true) else { return [] }
                var out: [ClosedRange<CGFloat>] = []
                var start = -1
                for i in first...last {
                    if !columns[i] { if start < 0 { start = i } } else if start >= 0 {
                        if CGFloat(i - start) > length { out.append(CGFloat(x0 + start)...CGFloat(x0 + i)) }
                        start = -1
                    }
                }
                return out
            }

            /// `rect` narrowed to the inked columns within `from..<to` (unchanged when there are none).
            func fit(_ rect: CGRect, from: CGFloat, to: CGFloat) -> CGRect {
                let a = max(0, Int(from.rounded(.down)) - x0), b = min(columns.count, Int(to.rounded(.up)) - x0)
                guard a < b, let first = columns[a..<b].firstIndex(of: true), let last = columns[a..<b].lastIndex(of: true) else {
                    return CGRect(x: from, y: rect.minY, width: max(1, to - from), height: rect.height)
                }
                return CGRect(x: CGFloat(x0 + first), y: rect.minY, width: CGFloat(last - first + 1), height: rect.height)
            }
        }

        /// Which columns of `r` hold text strokes (pixels clearly unlike the background).
        func inkColumns(_ r: CGRect) -> Ink {
            guard let b = box(r), let bg = background(around: r) else { return Ink(x0: Int(r.minX), columns: []) }
            var strongest = 0
            for y in b.y0..<b.y1 { for x in b.x0..<b.x1 { strongest = max(strongest, abs(at(x, y) - bg)) } }
            let threshold = max(24, strongest * 2 / 5)
            var columns = [Bool](repeating: false, count: b.x1 - b.x0)
            for x in b.x0..<b.x1 {
                for y in b.y0..<b.y1 where abs(at(x, y) - bg) > threshold { columns[x - b.x0] = true; break }
            }
            return Ink(x0: b.x0, columns: columns)
        }

        /// Whether the text in `r` sits on a box: close above and below it, rows almost entirely
        /// unlike the background behind the text (a border, or the surroundings of a filled pill),
        /// to its left and right columns that are so over the box's whole height (so the strokes
        /// of neighbouring letters don't count), and a plain fill between the text and those edges.
        func sitsOnBox(_ r: CGRect) -> Bool {
            guard r.height >= 4, let t = box(r), let bg = background(around: r) else { return false }
            let h = t.y1 - t.y0
            let reachV = Int(1.2 * Double(h)) + 3, reachH = Int(2.5 * Double(h)) + 4
            func differs(_ x: Int, _ y: Int) -> Bool { abs(at(x, y) - bg) > 12 }
            func row(_ y: Int, _ a: Int, _ b: Int) -> Bool {
                guard y >= y0, y < y0 + height, a < b else { return false }
                var n = 0
                for x in a..<b where differs(x, y) { n += 1 }
                return n * 10 >= (b - a) * 7
            }
            func column(_ x: Int, _ a: Int, _ b: Int) -> Bool {
                guard x >= x0, x < x0 + width, a < b else { return false }
                var n = 0
                for y in a..<b where differs(x, y) { n += 1 }
                return n * 10 >= (b - a) * 7
            }
            guard let top = stride(from: t.y0 - 1, through: max(y0, t.y0 - reachV), by: -1).first(where: { row($0, t.x0, t.x1) }),
                  let bottom = stride(from: t.y1, to: min(y0 + height, t.y1 + reachV), by: 1).first(where: { row($0, t.x0, t.x1) }),
                  let left = stride(from: t.x0 - 1, through: max(x0, t.x0 - reachH), by: -1).first(where: { column($0, top + 1, bottom) }),
                  let right = stride(from: t.x1, to: min(x0 + width, t.x1 + reachH), by: 1).first(where: { column($0, top + 1, bottom) })
            else { return false }
            guard row(top, left + 1, right), row(bottom, left + 1, right) else { return false }
            // Inside the box, around the text, the fill is plain (not a textured or busy backdrop).
            var n = 0, off = 0
            for y in (top + 1)..<bottom {
                let textRow = y >= t.y0 && y < t.y1
                for x in (left + 1)..<right where !(textRow && x >= t.x0 && x < t.x1) {
                    n += 1
                    if differs(x, y) { off += 1 }
                }
            }
            return off * 5 <= n
        }
    }

    // MARK: - Fusion

    /// Combines AX and text: AX elements (non-container) with an empty label that contain exactly one text line
    /// (≥ 60% of the line's area inside the element) get it as label (returns index → label); text lines not
    /// substantially inside (≥ 50% area) any AX element that already carries the same text (case-insensitive
    /// prefix/substring) are returned as extra nodes. An element whose value is that line (a filled-in field) isn't
    /// labelled with it; OCR slips ("Wikip8dia") and icon glyphs still match.
    static func fuse(elements: [UIElementInfo], text: [TextNode]) -> (labels: [Int: String], extra: [TextNode]) {
        var labels: [Int: String] = [:]
        var used = [Bool](repeating: false, count: text.count)
        for (i, e) in elements.enumerated() where !e.container && e.label.allSatisfy(\.isWhitespace) && e.frame.width > 0 && e.frame.height > 0 {
            var hit = -1, count = 0
            for (j, t) in text.enumerated() where inside(t.frame, e.frame) >= 0.6 {
                hit = j; count += 1
                if count > 1 { break }
            }
            guard count == 1 else { continue }
            used[hit] = true
            // A field showing its own value isn't labelled by it.
            if let value = e.value, sameText(value, text[hit].text) { continue }
            labels[i] = text[hit].text
        }
        var extra: [TextNode] = []
        for (j, t) in text.enumerated() where !used[j] {
            let known = elements.indices.contains { i in
                let e = elements[i]
                guard inside(t.frame, e.frame) >= 0.5 else { return false }
                return sameText(e.label, t.text) || e.value.map { sameText($0, t.text) } == true
                    || labels[i].map { sameText($0, t.text) } == true
            }
            if !known { extra.append(t) }
        }
        return (labels, extra)
    }

    /// Whether two texts say the same thing: one contains the other (case- and punctuation-
    /// insensitive), or they differ by an OCR slip or two.
    static func sameText(_ a: String, _ b: String) -> Bool {
        let p = normalized(a), q = normalized(b)
        guard !p.isEmpty, !q.isEmpty else { return false }
        let (short, long) = p.count <= q.count ? (p, q) : (q, p)
        if short.count >= min(3, long.count), long.contains(short) { return true }
        guard long.count >= 5, long.count - short.count <= 2, long.count <= 64 else { return false }
        return editDistance(Array(short.unicodeScalars), Array(long.unicodeScalars)) <= max(1, long.count / 8)
    }

    private static func normalized(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.lowercased().unicodeScalars where CharacterSet.alphanumerics.contains(u) { out.append(u) }
        return String(out)
    }

    private static func hasAlphanumerics(_ s: some StringProtocol) -> Bool {
        s.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    private static func editDistance(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Int {
        var previous = Array(0...b.count), current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...max(1, a.count) where !a.isEmpty {
            current[0] = i
            for j in 1...max(1, b.count) where !b.isEmpty {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return a.isEmpty ? b.count : previous[b.count]
    }

    /// Fraction of `a`'s area inside `b`.
    private static func inside(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let area = a.width * a.height
        guard area > 0 else { return 0 }
        let i = a.intersection(b)
        return i.isNull ? 0 : i.width * i.height / area
    }

    private static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        let inter = i.width * i.height
        return inter / (a.width * a.height + b.width * b.height - inter)
    }
}
