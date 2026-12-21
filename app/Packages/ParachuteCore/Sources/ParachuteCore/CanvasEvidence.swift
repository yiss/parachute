import CoreGraphics
import Foundation
import Vision

/// Read-only evidence for the two canvas regressions. Only pixels from the final window
/// and the expected criteria are inputs. No agent transcript, gesture history or score.
public struct CanvasEvidence: Sendable, Codable, Equatable {
    public let passed: Bool
    public let detail: String
    public let correction: String?

    public init(passed: Bool, detail: String, correction: String? = nil) {
        self.passed = passed; self.detail = detail; self.correction = correction
    }

    private static func missing(_ text: String) -> Self { Self(passed: false, detail: text) }

    /// Conservative checks for solid, colored illustrations on light paper. Ambiguous
    /// silhouettes require review. Do not infer a successful edit from a gesture count.
    public static func flower(_ image: CGImage, paper: CGRect, minimumPetals: Int) -> Self {
        guard (3...16).contains(minimumPetals), !paper.isEmpty,
              CGRect(x: 0, y: 0, width: image.width, height: image.height).contains(paper),
              let crop = image.cropping(to: paper), let p = Pixels(crop) else {
            return .missing("Paper unavailable")
        }
        var spans: [(left: Int, right: Int, width: Int)] = []
        for y in 0..<p.height {
            var lo = p.width, hi = -1
            for x in 0..<p.width where p.colored(x,y) { lo = min(lo,x); hi = x }
            spans.append((lo, hi, max(0,hi-lo+1)))
        }
        let peak = spans.map(\.width).max() ?? 0
        guard peak >= p.height/5, peak < p.width*9/10,
              let top = spans.firstIndex(where: { $0.width > peak/4 }),
              let waist = spans.indices.first(where: { $0 > top+peak/2 && spans[$0].width < peak/4 }),
              let bottom = spans.lastIndex(where: { $0.width > 0 }), bottom-waist >= p.height/8 else {
            return .missing("Cannot distinguish a large bloom and a stem")
        }
        let head = spans[top..<waist]
        let x = ((head.map(\.left).min() ?? 0) + (head.map(\.right).max() ?? 0))/2
        let y = (top+waist)/2
        let scale = min(peak,waist-top)
        guard scale > 24, p.colored(x,y) else { return .missing("No colored center") }
        // Measure the silhouette from the center. Ignore the narrow stem's extension.
        var radii: [Int] = [], contrasts = 0
        for a in 0..<360 {
            let angle = Double(a) * .pi/180
            let dx = cos(angle), dy = sin(angle)
            var r = 1
            while r <= scale {
                let px = x + Int((Double(r)*dx).rounded()), py = y + Int((Double(r)*dy).rounded())
                guard py < waist, p.colored(px,py) else { break }
                if r == scale/3, p.difference(x,y,px,py) >= 80 { contrasts += 1 }
                // Separate a foreground petal from a differently colored layer behind it.
                // Their combined silhouette can be nearly circular.
                if r > scale/3 {
                    let u = x + Int((Double(scale/3)*dx).rounded()), v = y + Int((Double(scale/3)*dy).rounded())
                    if p.difference(u,v,px,py) > 110 { break }
                }
                r += 1
            }
            radii.append(r)
        }
        guard contrasts >= 215 else { return .missing("Cannot confirm a contrasting center") }
        let smooth = radii.indices.map { i in (-3...3).reduce(0) { $0 + radii[(i + $1 + 360)%360] } / 7 }
        // Count a flat maximum only once. Start at the deepest valley so a lobe straddling
        // 0°/360° is never split into two.
        let depth = max(4,scale/50)
        var low = smooth.min() ?? 0, high = low, rising = false, lobes = 0
        let start = smooth.firstIndex(of: low) ?? 0
        for j in 1...360 {
            let r = smooth[(start+j)%360]
            if rising {
                high = max(high,r)
                if high-r >= depth {
                    if high > scale/4 { lobes += 1 }
                    low = r; rising = false
                }
            } else {
                low = min(low,r)
                if r-low >= depth { rising = true; high = r }
            }
        }
        guard lobes >= minimumPetals else { return .missing("Detected \(lobes) distinct outer lobes; need \(minimumPetals)") }
        // The last petal and the first leaf can change the width on individual rows.
        // Estimate the shaft from the narrow half of the whole lower silhouette.
        let narrow = spans[waist...bottom].filter { $0.width > 0 && $0.width < peak/4 }.sorted { $0.width < $1.width }
        guard narrow.count >= 5 else { return .missing("No clear vertical stem") }
        let stalk = narrow[narrow.count/2]
        let axis = (stalk.left+stalk.right)/2
        guard stalk.width > 0, abs(axis-x) < peak/4 else { return .missing("Stem position uncertain") }
        var leafRows = 0, previous = (axis,axis)
        var nearest: (gap: Int, x: Int, y: Int)?
        let tolerance = max(1,stalk.width/3)
        // A low leaf can extend below the stem. Find the bottom of the shaft itself,
        // then check every intervening row so a detached segment still fails.
        guard let stemEnd = (waist...bottom).last(where: { row in
            (axis-tolerance...axis+tolerance).contains { p.ink($0,row) }
        }), stemEnd-waist >= p.height/8 else { return .missing("Stem too short") }
        for row in (waist-2)...stemEnd {
            // A diagonal attachment may touch only one side of the stem. Require an
            // uninterrupted path of overlapping runs, not an exact single-pixel column.
            let lo = max(axis-tolerance, previous.0), hi = min(axis+tolerance, previous.1)
            guard lo <= hi, let seed = (lo...hi).first(where: { p.ink($0,row) }) else { return .missing("Gap in stem") }
            var left = seed, right = seed
            while p.ink(left-1,row) { left -= 1 }
            while p.ink(right+1,row) { right += 1 }
            previous = (left,right)
            if row > waist+stalk.width, right-left >= max(stalk.width*2,peak/4) { leafRows += 1 }
            if row > waist+stalk.width, spans[row].width >= peak/4 {
                for direction in [-1,1] {
                    let edge = direction == 1 ? right : left
                    for gap in 1...min(48,peak/4) {
                        let px = edge+direction*(gap+1)
                        guard p.colored(px,row) else { continue }
                        if (nearest?.gap ?? .max) > gap { nearest = (gap,px,row) }
                        break
                    }
                }
            }
        }
        guard leafRows >= 5 else {
            let stem = "Stem x=\(stalk.left+Int(paper.minX))…\(stalk.right+Int(paper.minX)), y=\(waist+Int(paper.minY))…\(stemEnd+Int(paper.minY))."
            let gap = nearest.map { " A separate mark starts at (\($0.x+Int(paper.minX)),\($0.y+Int(paper.minY))) with a \($0.gap) px gap." } ?? ""
            return Self(passed: false, detail: "No attached leaf detected", correction: stem + gap)
        }
        return Self(passed: true, detail: "\(lobes) lobes, contrasting center, connected stem and leaf")
    }

    /// For the black-on-white, single-row diagram exercise. Find box sides before OCR;
    /// require connector shafts and their arrowheads in the gaps, not just the words.
    public static func diagram(_ image: CGImage, labels: [String]) -> Self {
        guard labels.count == 3, let p = Pixels(image) else { return .missing("Diagram unavailable") }
        var sides: [(x: Int, top: Int, end: Int)] = []
        for x in 3..<(p.width-3) {
            var start = 0
            for y in 110..<(p.height-50) {
                if (-2...2).contains(where: { p.dark(x+$0,y) }) {
                    if start == 0 { start = y }
                } else if start != 0 {
                    if y-start >= 38 {
                        if let last = sides.last, x-last.x <= 7 {
                            if y-start > last.end-last.top { sides[sides.count-1] = (x,start,y) }
                        } else { sides.append((x,start,y)) }
                    }
                    start = 0
                }
            }
        }
        guard sides.count == 6 else { return .missing("Expected three separate boxes; found \(sides.count) vertical edges") }
        var boxes: [CGRect] = []
        for i in 0..<3 {
            let a = sides[2*i], b = sides[2*i+1]
            let top = min(a.top,b.top), end = max(a.end,b.end), mid = (end+top)/2
            guard b.x-a.x >= 64, abs(a.top-b.top) < 22, abs(a.end-b.end) < 22 else { return .missing("Incomplete box \(i+1)") }
            for edge in [top,end] {
                let hits = ((a.x+10)..<(b.x-10)).count { x in (-17...17).contains { p.dark(x,edge+$0) } }
                guard hits*10 > 8*(b.x-a.x-20) else { return .missing("Missing horizontal edge on box \(i+1)") }
            }
            let inner = CGRect(x: a.x+8, y: top+4, width: b.x-a.x-16, height: end-top-8)
            guard let crop = image.cropping(to: inner), matches(crop, label: labels[i]) else { return .missing("Cannot confirm label \(i+1) inside its box") }
            if let prev = boxes.last {
                let left = Int(prev.maxX)+10, right = a.x-2
                guard right-left >= 28, abs(Int(prev.midY)-mid) <= 18 else { return .missing("Boxes overlap or are misaligned") }
                let shaft = (left..<right).count { x in (-6...6).contains { p.dark(x,mid+$0) } }
                guard shaft*10 >= 8*(right-left) else { return .missing("Missing connector \(i)") }
                let wing = (max(left,right-38)..<right).count { x in
                    (4...13).contains { p.dark(x,mid-$0) } && (4...13).contains { p.dark(x,mid+$0) }
                }
                guard wing >= 3 else { return .missing("Cannot confirm rightward arrow \(i)") }
            }
            boxes.append(inner)
        }
        guard !p.hasSelection else { return .missing("Selection or editing controls still visible") }
        return Self(passed: true, detail: "Three labeled boxes and two rightward connectors")
    }

    private static func matches(_ image: CGImage, label: String) -> Bool {
        // Resampling a small handwritten word can change OCR. Retry only the same inner
        // box at other resolutions, with identical confidence and exact-label criteria.
        guard image.width <= 1024, image.height <= 512 else { return false }
        return [3, 2, 4].contains { matches(image, label: label, scale: $0) }
    }

    private static func matches(_ image: CGImage, label: String, scale: Int) -> Bool {
        guard let ctx = CGContext(data: nil, width: image.width*scale, height: image.height*scale, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0,y: 0,width: ctx.width,height: ctx.height))
        guard let scaled = ctx.makeImage() else { return false }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        do { try VNImageRequestHandler(cgImage: scaled).perform([request]) } catch { return false }
        return request.results?.contains(where: { observation in
            guard let word = observation.topCandidates(1).first else { return false }
            return word.confidence >= 0.35 && word.string.trimmingCharacters(in: .whitespacesAndNewlines) == label
        }) == true
    }
}

private struct Pixels {
    let width: Int, height: Int
    private let rgb: [UInt8]
    init?(_ image: CGImage) {
        width = image.width; height = image.height
        guard (160...4096).contains(width), (175...3072).contains(height),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 4*width,
                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue), let data = ctx.data else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        rgb = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 4*width*height))
    }
    func colored(_ x: Int, _ y: Int) -> Bool {
        guard x >= 0, y >= 0, x < width, y < height else { return false }
        let i = (y*width+x)*4
        return max(rgb[i],rgb[i+1],rgb[i+2])-min(rgb[i],rgb[i+1],rgb[i+2]) > 28
    }
    func difference(_ x: Int, _ y: Int, _ a: Int, _ b: Int) -> Int {
        let u = (y*width+x)*4, v = (b*width+a)*4
        return (0..<3).reduce(0) { $0 + abs(Int(rgb[u+$1])-Int(rgb[v+$1])) }
    }
    /// Chroma subsampling can turn a boundary between complementary colors gray.
    /// A low-saturation pixel is still ink when it is darker than the white paper.
    func ink(_ x: Int, _ y: Int) -> Bool {
        guard x >= 0, y >= 0, x < width, y < height else { return false }
        let i = (y*width+x)*4
        return colored(x,y) || max(rgb[i],rgb[i+1],rgb[i+2]) < 222
    }
    func dark(_ x: Int, _ y: Int) -> Bool {
        guard x >= 0, y >= 0, x < width, y < height else { return false }
        let i = (y*width+x)*4
        return max(rgb[i],rgb[i+1],rgb[i+2]) < 140
    }
    var hasSelection: Bool {
        for y in 110..<(height-50) {
            for x in 0..<width {
                let p = 4*(y*width+x)
                if Int(rgb[p+2])-Int(rgb[p]) > 60 && rgb[p] < 180 { return true }
            }
        }
        return false
    }
}
