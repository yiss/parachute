import CoreVideo
import Foundation

/// Measurement hooks for `vision-bench` (not part of the stable API).
@_spi(Bench) public enum VisionBench {
    public struct Timing: Sendable { public var p50: Double; public var p99: Double; public var max: Double }

    public static func measure(_ n: Int, _ body: () -> Void) -> Timing {
        var t: [Double] = []
        t.reserveCapacity(n)
        for _ in 0..<n {
            let s = DispatchTime.now().uptimeNanoseconds
            body()
            t.append(Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6)
        }
        t.sort()
        return Timing(p50: t[t.count / 2], p99: t[min(t.count - 1, Int(Double(t.count) * 0.99))], max: t.last ?? 0)
    }

    /// Change-map cost of each backend: identical frames (all tiles checked), every tile changed,
    /// and a typical small dirty area (`dirtyTiles` tiles).
    public static func changeMap(frames: [CVPixelBuffer], dirtyTiles: Int, iterations: Int = 300) -> [(String, [String: Timing], Double)] {
        let w = CVPixelBufferGetWidth(frames[0]), h = CVPixelBufferGetHeight(frames[0])
        let grid = TileGrid(width: w, height: h, tile: 32)
        var out: [(String, [String: Timing], Double)] = []
        var changed: [Int32] = []
        changed.reserveCapacity(grid.count)
        var key = [UInt32](repeating: 0, count: grid.count)
        var small: [Int32] = []
        for k in 0..<dirtyTiles {
            small.append(Int32((10 + k / 4) * grid.tilesX + 10 + k % 4))
        }
        var backends: [(String, TileDiffer)] = []
        if let gpu = GPUTileDiffer(grid: grid) { backends.append(("gpu", gpu)) }
        backends.append(("cpu", CPUTileDiffer(grid: grid)))
        for (name, d) in backends {
            var r: [String: Timing] = [:]
            r["identical"] = measure(iterations) {
                changed.removeAll(keepingCapacity: true)
                d.analyze(cur: frames[0], prev: frames[0], dirtyTiles: nil, changed: &changed, keySAD: &key)
                d.endFrame()
            }
            var i = 0
            r["allChanged"] = measure(iterations) {
                i += 1
                changed.removeAll(keepingCapacity: true)
                d.analyze(cur: frames[i % frames.count], prev: frames[(i + 1) % frames.count], dirtyTiles: nil, changed: &changed, keySAD: &key)
                d.endFrame()
            }
            r["smallDirty"] = measure(iterations) {
                changed.removeAll(keepingCapacity: true)
                d.analyze(cur: frames[1], prev: frames[2], dirtyTiles: small, changed: &changed, keySAD: &key)
                d.endFrame()
            }
            if let g = d as? GPUTileDiffer {
                r["submitOnly"] = measure(iterations) {
                    changed.removeAll(keepingCapacity: true)
                    g.analyze(cur: frames[1], prev: frames[2], dirtyTiles: nil, changed: &changed, keySAD: &key)
                    _ = g.lastSubmitTime
                }
                var subs: [Double] = []
                for _ in 0..<iterations {
                    changed.removeAll(keepingCapacity: true)
                    g.analyze(cur: frames[1], prev: frames[2], dirtyTiles: nil, changed: &changed, keySAD: &key)
                    subs.append(g.lastSubmitTime * 1e3)
                }
                subs.sort()
                r["submitOnly"] = Timing(p50: subs[subs.count / 2], p99: subs[subs.count * 99 / 100], max: subs.last!)
            }
            out.append((name, r, (d as? GPUTileDiffer)?.lastGPUTime ?? 0))
        }
        return out
    }

    /// Full-keyframe (scale to `maxSide`) and a 3-crop atlas with each JPEG path.
    public static func encoders(frames: [CVPixelBuffer], maxSide: Int = 1280, quality: Double = 0.7, iterations: Int = 40,
                                dump: URL? = nil) -> [(String, Timing, Int)] {
        let w = CVPixelBufferGetWidth(frames[0]), h = CVPixelBufferGetHeight(frames[0])
        var out: [(String, Timing, Int)] = []
        let full = AtlasLayout.full(width: w, height: h, maxSide: maxSide)
        let crops = [IRect(40, 40, 400, 240), IRect(800, 100, 520, 360), IRect(100, 700, 640, 160)]
        let atlas = AtlasLayout.pack(crops.map { ($0.w, $0.h) }, maxSide: maxSide)
        for kind in [JPEGEncoderKind.videoToolbox, .coreImage] {
            let r = KeyframeRenderer(quality: quality, encoder: kind)
            for (name, job) in [("full \(full.width)x\(full.height)", RenderJob(source: frames[0], layout: full, src: [IRect(0, 0, w & ~1, h & ~1)], labels: nil)),
                                ("atlas \(atlas.width)x\(atlas.height)", RenderJob(source: frames[0], layout: atlas, src: crops, labels: ["A", "B", "C"]))] {
                var bytes = 0
                var i = 0
                _ = r.render(job)  // warm up (session, pipelines)
                let t = measure(iterations) {
                    var j = job
                    i += 1
                    j.source = frames[i % frames.count]
                    let d = r.render(j)
                    bytes = d.count
                    if let dump, i == 1 { try? d.write(to: dump.appendingPathComponent("enc_\(kind)_\(name.split(separator: " ")[0]).jpg")) }
                }
                out.append(("\(kind) \(name)", t, bytes))
            }
        }
        return out
    }

    /// Cost of an atlas whose size was never seen before (new VT session) per path.
    public static func newSizeCost(frames: [CVPixelBuffer]) -> [(String, Timing)] {
        var out: [(String, Timing)] = []
        for kind in [JPEGEncoderKind.videoToolbox, .coreImage] {
            let r = KeyframeRenderer(quality: 0.7, encoder: kind)
            _ = r.render(RenderJob(source: frames[0], layout: AtlasLayout.pack([(300, 200)], maxSide: 1280), src: [IRect(0, 0, 300, 200)], labels: ["A"]))
            var i = 0
            let t = measure(30) {
                i += 1
                let w = 300 + 2 * i, h = 200 + 2 * i
                _ = r.render(RenderJob(source: frames[0], layout: AtlasLayout.pack([(w, h)], maxSide: 1280), src: [IRect(0, 0, w, h)], labels: ["A"]))
            }
            out.append(("\(kind)", t))
        }
        return out
    }
}
