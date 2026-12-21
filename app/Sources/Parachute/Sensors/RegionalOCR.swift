import CoreGraphics
import Foundation

/// Restrict the fast path to changes contained in known text. Uncertain reads fall back to a
/// complete gap scan. Keep a margin for recognition; never replace unrelated lines in the margin.
enum RegionalOCR {
    struct Patch {
        let owner: Int
        let crop: CGRect
    }

    static func plan(lines: [TextNode], damage: [CGRect], window: CGRect) -> [Patch]? {
        guard !damage.isEmpty, damage.count <= 48, !lines.isEmpty else { return nil }
        var owners = Set<Int>()
        for r in damage {
            let hits = lines.indices.filter { lines[$0].frame.intersects(r) }
            guard hits.count == 1, let i = hits.first else { return nil }
            owners.insert(i)
        }
        guard owners.count <= 12 else { return nil }
        var patches: [Patch] = []
        for i in owners.sorted() {
            let line = lines[i].frame
            let crop = damage.filter { line.intersects($0) }.reduce(line) { $0.union($1) }
                .insetBy(dx: -24, dy: -12).intersection(window).integral
            guard crop.width <= 768, crop.height <= 180, line.height > 5 else { return nil }
            patches.append(Patch(owner: i, crop: crop))
        }
        guard patches.reduce(0, { $0 + $1.crop.width * $1.crop.height }) < window.width * window.height * 0.25 else { return nil }
        return patches
    }

    static func refresh(image: CGImage, frame: CGRect, lines: [TextNode], patches: [Patch]) -> [TextNode]? {
        guard frame.width == CGFloat(image.width), frame.height == CGFloat(image.height) else { return nil }
        var updated = lines
        for start in stride(from: 0, to: patches.count, by: 4) {
            let batch = Array(patches[start...].prefix(4))
            guard !Task.isCancelled, let fresh = recognize(image: image, frame: frame, batch: batch) else { return nil }
            for (patch, candidates) in zip(batch, fresh) {
                let old = lines[patch.owner].frame
                let matching = candidates.filter { $0.frame.intersects(old) }
                guard matching.count == 1, let new = matching.first, new.confidence >= 0.6,
                      abs(new.frame.minX - old.minX) <= 6, abs(new.frame.maxX - old.maxX) <= 8,
                      abs(new.frame.midY - old.midY) <= 4,
                      !candidates.contains(where: { !$0.frame.intersects(old) && abs($0.frame.midY - old.midY) < old.height }) else { return nil }
                updated[patch.owner] = new
            }
        }
        return updated
    }

    private static func recognize(image: CGImage, frame: CGRect, batch: [Patch]) -> [[TextNode]]? {
        if batch.count == 1 {
            return TextReader.readChecked(image: image, imageFrame: frame, regions: [batch[0].crop]).map { [$0] }
        }
        let gap: CGFloat = 24
        let w = (batch.map(\.crop.width).max() ?? 0) + 2 * gap
        let h = batch.reduce(gap) { $0 + $1.crop.height + gap }
        let all = CGRect(x: 0, y: 0, width: w, height: h)
        guard let context = CGContext(data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1); context.fill(all)
        var y = gap, destinations: [CGRect] = []
        for p in batch {
            guard let crop = image.cropping(to: p.crop.offsetBy(dx: -frame.minX, dy: -frame.minY)) else { return nil }
            let dst = CGRect(origin: CGPoint(x: gap, y: y), size: p.crop.size)
            destinations.append(dst)
            context.draw(crop, in: dst.offsetBy(dx: 0, dy: h - dst.maxY - y))
            y = dst.maxY + gap
        }
        guard let strip = context.makeImage(), let recognized = TextReader.readChecked(image: strip, imageFrame: all, regions: [all]) else { return nil }
        return zip(batch, destinations).map { patch, dst in
            recognized.compactMap { node in
                guard dst.contains(CGPoint(x: node.frame.midX, y: node.frame.midY)) else { return nil }
                var line = node
                line.frame = node.frame.offsetBy(dx: patch.crop.minX - dst.minX, dy: patch.crop.minY - dst.minY)
                return line
            }
        }
    }
}
