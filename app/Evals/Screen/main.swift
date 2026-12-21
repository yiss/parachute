// Exercise the actual tile tracker, regional OCR and conservative fallback. No desktop capture.
import AppKit
import CoreImage
import CoreText
import ParachuteKit
import ParachuteVision

let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
let frame = bounds.offsetBy(dx: -1440, dy: 24)
let ci = CIContext()
let font = CTFontCreateWithName("Helvetica" as CFString, 21, nil)
func cell(_ i: Int) -> CGRect { CGRect(x: 24 + (i % 4) * 352, y: 48 + (i / 4) * 50, width: 288, height: 38) }
func label(_ i: Int, _ digit: Int) -> String { "Invoice number \(1000 + i * 10 + digit)" }

@MainActor func sheet(_ edits: Set<Int>, _ digit: Int, _ kind: String) -> CGImage {
    let ctx = CGContext(data: nil, width: 1440, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(bounds)
    ctx.setFillColor(gray: 0, alpha: 1)
    for i in 0..<64 {
        let box = cell(i)
        var text = label(i, 0)
        if edits.contains(i) {
            switch kind {
            case "delete": continue
            case "extend": text += "     v\(digit)"
            default: text = label(i, digit)
            }
        }
        ctx.textPosition = CGPoint(x: box.minX + 8, y: bounds.height - box.minY - 27)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font])), ctx)
    }
    return ctx.makeImage()!
}

func nv12(_ image: CGImage) -> CVPixelBuffer {
    let buffer = NV12.makeBuffer(width: 1440, height: 900)!
    ci.render(CIImage(cgImage: image), to: buffer, bounds: bounds, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    return buffer
}

func scan(_ image: CGImage) -> [TextNode] {
    let gaps = TextReader.uncoveredRegions(window: frame, covered: [], image: image, imageFrame: frame)
    return TextReader.readChecked(image: image, imageFrame: frame, regions: gaps)!
}

func readCell(_ lines: [TextNode], _ i: Int) -> String {
    let r = cell(i).offsetBy(dx: frame.minX, dy: frame.minY)
    return lines.filter { r.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        .sorted { $0.frame.minX < $1.frame.minX }.map(\.text).joined().filter { !$0.isWhitespace }
}

let base = sheet([], 0, "")
let prior = scan(base)
let before = nv12(base)
var failures = 0
for (kind, indices) in [("single", [29]), ("four", [4, 21, 42, 59]), ("twelve", [4,5,6,7,28,29,30,31,56,57,58,59]), ("extend", [29]), ("delete", [29])] {
    var oldTimes: [Double] = [], newTimes: [Double] = []
    var fast = 0, matches = 0
    for digit in 1...9 {
        let e = VisionEngine()
        _ = e.push(before, display: 1, time: 1, dirty: [])
        let version = e.observation(display: 1)!.tiles.version
        let current = sheet(Set(indices), digit, kind)
        _ = e.push(nv12(current), display: 1, time: 1.1, dirty: [])
        let tiles = e.observation(display: 1)!.tiles
        var full: [TextNode] = [], refreshed: [TextNode] = []
        for useGrid in [digit.isMultiple(of: 2), !digit.isMultiple(of: 2)] {
            let t = HostClock.now()
            if useGrid {
                let damage = tiles.changes(since: version, in: frame, displayFrame: frame)
                if let patches = RegionalOCR.plan(lines: prior, damage: damage, window: frame),
                   let revised = RegionalOCR.refresh(image: current, frame: frame, lines: prior, patches: patches) {
                    refreshed = revised; fast += 1
                } else { refreshed = scan(current) }
                newTimes.append((HostClock.now() - t) * 1000)
            } else {
                full = scan(current)
                oldTimes.append((HostClock.now() - t) * 1000)
            }
        }
        for i in 0..<64 {
            let fresh = readCell(refreshed, i), reference = readCell(full, i)
            if fresh != reference { failures += 1 }
            if indices.contains(i) {
                let expected = kind == "delete" ? "" : kind == "extend" ? label(i, 0) + "v\(digit)" : label(i, digit)
                if fresh == expected.filter({ !$0.isWhitespace }) { matches += 1 }
            }
        }
    }
    print(String(format: "%@ gap=%.1f ms grid=%.1f ms regional=%d/9 correct=%d/%d", kind, oldTimes.sorted()[4], newTimes.sorted()[4], fast, matches, indices.count * 9))
}
print("Cells differing from full gap OCR: \(failures)/2880")
if failures != 0 { exit(1) }
