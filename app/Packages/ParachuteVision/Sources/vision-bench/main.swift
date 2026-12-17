// vision-bench: realistic ParachuteVision benchmark.
//
//   swift run -c release vision-bench [image ...]
//
// Screen images come from the command line, else from `screencapture -x` when this process has
// Screen Recording permission, else from the folder in PARACHUTE_FRAMES. Frames are 1512×982 NV12 (`420v`,
// BT.709, like ScreenCaptureKit) and are replayed at 30 fps through: idle, typing, scrolling, a
// sheet appearing, three small updates, a playing video, an app switch and a worst case where
// every tile changes. Keyframes are written to $TMPDIR/parachute-vision-bench/.
import CoreImage
import CoreVideo
import Foundation
import ParachuteKit
@_spi(Bench) import ParachuteVision

let W = 1512, H = 982
let frameDT = 1.0 / 30
pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)

let out = FileManager.default.temporaryDirectory.appendingPathComponent("parachute-vision-bench")
try? FileManager.default.removeItem(at: out)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

// MARK: Sources

/// CPU-side NV12 screen we can edit; `buffer()` makes a fresh IOSurface buffer like SCK's.
struct Screen {
    var y: [UInt8]
    var uv: [UInt8]

    init(_ pb: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        y = Array(repeating: 0, count: W * H)
        uv = Array(repeating: 0, count: W * H / 2)
        let py = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let puv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        let sy = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), suv = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        for r in 0..<H { y.withUnsafeMutableBufferPointer { _ = memcpy($0.baseAddress! + r * W, py + r * sy, W) } }
        for r in 0..<(H / 2) { uv.withUnsafeMutableBufferPointer { _ = memcpy($0.baseAddress! + r * W, puv + r * suv, W) } }
    }

    func buffer() -> CVPixelBuffer {
        let pb = NV12.makeBuffer(width: W, height: H)!
        CVPixelBufferLockBaseAddress(pb, [])
        let py = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let puv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        let sy = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), suv = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        for r in 0..<H { y.withUnsafeBufferPointer { _ = memcpy(py + r * sy, $0.baseAddress! + r * W, W) } }
        for r in 0..<(H / 2) { uv.withUnsafeBufferPointer { _ = memcpy(puv + r * suv, $0.baseAddress! + r * W, W) } }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    /// Copy a rect (even coordinates) from another screen.
    mutating func blit(_ s: Screen, sx: Int, sy: Int, dx: Int, dy: Int, w: Int, h: Int) {
        for r in 0..<h { for c in 0..<w { y[(dy + r) * W + dx + c] = s.y[(sy + r) * W + sx + c] } }
        for r in 0..<(h / 2) { for c in 0..<w { uv[(dy / 2 + r) * W + dx + c] = s.uv[(sy / 2 + r) * W + sx + c] } }
    }

    mutating func fill(_ x: Int, _ yy: Int, _ w: Int, _ h: Int, _ l: UInt8) {
        for r in yy..<(yy + h) { for c in x..<(x + w) { y[r * W + c] = l } }
        for r in (yy / 2)..<((yy + h + 1) / 2) { for c in (x & ~1)..<((x + w + 1) & ~1) { uv[r * W + c] = 128 } }
    }
}

func loadImages() -> ([CVPixelBuffer], String) {
    let ctx = CIContext()
    func nv12(_ img: CIImage) -> CVPixelBuffer {
        let pb = NV12.makeBuffer(width: W, height: H)!
        let s = img.transformed(by: CGAffineTransform(scaleX: CGFloat(W) / img.extent.width, y: CGFloat(H) / img.extent.height))
        ctx.render(s, to: pb, bounds: CGRect(x: 0, y: 0, width: W, height: H), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return pb
    }
    var frames: [CVPixelBuffer] = []
    var origin = ""
    let shot = out.appendingPathComponent("screencapture.png")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-x", "-t", "png", shot.path]
    try? p.run()
    p.waitUntilExit()
    if let img = CIImage(contentsOf: shot) {
        var avg: [UInt8] = [0, 0, 0, 0]
        let mean = img.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: img.extent)])
        ctx.render(mean, toBitmap: &avg, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
        if Int(avg[0]) + Int(avg[1]) + Int(avg[2]) > 24 {
            frames.append(nv12(img))
            origin = "live screencapture + "
        }
    }
    var files = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
    if files.isEmpty {
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PARACHUTE_FRAMES"] ?? "/nonexistent")
        files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "jpg" || $0.pathExtension == "png" }.sorted { $0.path < $1.path }
        origin += "PARACHUTE_FRAMES" + (frames.isEmpty ? " (screencapture unavailable or black: no Screen Recording permission)" : "")
    } else {
        origin += "command-line images"
    }
    frames += files.compactMap { CIImage(contentsOf: $0).map(nv12) }
    precondition(frames.count >= 3, "need at least three images")
    return (frames, origin)
}

let (frames, origin) = loadImages()
let screens = frames.map(Screen.init)
print("sources: \(frames.count) images from \(origin)\n")

// MARK: Change-map backends in isolation

print("## Change map, 1512x982 NV12 (ms)\n")
print("| backend | no change, all tiles | every tile changed | 4 dirty tiles |")
print("|---|---|---|---|")
for (name, r, gpuTime) in VisionBench.changeMap(frames: frames, dirtyTiles: 4) {
    func f(_ k: String) -> String { String(format: "%.3f / %.3f", r[k]!.p50, r[k]!.p99) }
    print("| \(name) p50/p99 | \(f("identical")) | \(f("allChanged")) | \(f("smallDirty")) |")
    if gpuTime > 0 {
        print(String(format: "\nGPU kernel time %.3f ms; CPU cost of submitting without waiting (async design) p50 %.3f p99 %.3f ms",
                     gpuTime * 1e3, r["submitOnly"]!.p50, r["submitOnly"]!.p99))
    }
}

// MARK: Encoders in isolation

print("\n## Keyframe compose + JPEG (ms)\n")
print("| path | p50 | p99 | bytes |")
print("|---|---|---|---|")
for (name, t, bytes) in VisionBench.encoders(frames: frames, dump: out) {
    print(String(format: "| %@ | %.2f | %.2f | %d |", name, t.p50, t.p99, bytes))
}

for (name, t) in VisionBench.newSizeCost(frames: frames) {
    print(String(format: "| %@ atlas of a new size | %.2f | %.2f | |", name, t.p50, t.p99))
}

// MARK: Scenarios

struct Stats {
    var times: [Double] = []
    var changed = 0, appeared = 0, live = 0, settled = 0
    var scrolled: [Int] = []
    var keyframes: [(UInt64, Bool)] = []

    mutating func events(_ ev: [VisionEvent]) {
        for e in ev {
            switch e {
            case .changed: changed += 1
            case let .scrolled(_, _, _, dy): scrolled.append(Int(dy))
            case .appeared: appeared += 1
            case .live: live += 1
            case .settled: settled += 1
            case let .keyframe(_, _, id, full): keyframes.append((id, full))
            }
        }
    }

    func pct(_ p: Double) -> Double {
        let t = times.sorted()
        return t.isEmpty ? 0 : t[Int((Double(t.count - 1) * p).rounded())]
    }
}

final class Sim {
    let engine: VisionEngine
    var t = 1000.0
    var cur: Screen

    init(backend: VisionConfig.Backend, screen: Screen) {
        var c = VisionConfig()
        c.backend = backend
        engine = VisionEngine(config: c)
        cur = screen
    }

    func push(_ st: inout Stats, dirty: [CGRect]) {
        t += frameDT
        let pb = cur.buffer()
        let s = DispatchTime.now().uptimeNanoseconds
        let ev = engine.push(pb, display: 1, time: t, dirty: dirty)
        st.times.append(Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6)
        st.events(ev)
    }

    /// Static screen: SCK sends no frames, the app ticks.
    func idle(_ st: inout Stats, _ seconds: Double) {
        let end = t + seconds
        while t < end {
            t += frameDT
            st.events(engine.tick(time: t))
        }
    }
}

func r(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }

func scenarios(_ backend: VisionConfig.Backend) -> (VisionEngine, [(String, Stats)]) {
    let base = screens[min(screens.count, 8) - 1], other = screens[screens.count / 2]
    let sim = Sim(backend: backend, screen: base)
    var results: [(String, Stats)] = []
    var st = Stats()

    sim.engine.setActive(true)
    sim.push(&st, dirty: [])
    sim.idle(&st, 0.3)
    results.append(("start (first frame, full keyframe)", st))

    st = Stats()
    for _ in 0..<300 { sim.push(&st, dirty: []) }
    results.append(("no change, dirty unknown (whole frame checked)", st))

    st = Stats()
    sim.engine.noteAction(display: 1, time: sim.t)
    let ty = 512
    var x = 420
    for i in 0..<150 {
        var dirty: [CGRect] = []
        if i % 3 == 0 && i < 120 {
            sim.cur.fill(x, ty, 7, 12, 30)
            dirty.append(r(x, ty, 8, 12))
            x += i % 15 == 12 ? 14 : 9
        }
        sim.cur.fill(x, ty - 2, 2, 16, (i / 15) % 2 == 0 ? 20 : 235)
        dirty.append(r(x, ty - 2, 2, 16))
        sim.push(&st, dirty: dirty)
    }
    sim.idle(&st, 0.7)
    results.append(("typing 40 chars + caret (SCK dirty rects)", st))

    st = Stats()
    let (sx, sy, sw, sh) = (260, 120, 1000, 760)
    let docH = H * screens.count
    sim.engine.noteAction(display: 1, time: sim.t)
    for k in 1...60 {
        let off = (k * 24) % (docH - sh)
        for row in stride(from: 0, to: sh, by: 2) {
            let srcRow = off + row
            let img = screens[srcRow / H]
            let yy = min(srcRow % H, H - 2) & ~1
            for rr in 0..<2 {
                sim.cur.y.withUnsafeMutableBufferPointer { d in
                    img.y.withUnsafeBufferPointer { s in _ = memcpy(d.baseAddress! + (sy + row + rr) * W + sx, s.baseAddress! + (yy + rr) * W + sx, sw) }
                }
            }
            sim.cur.uv.withUnsafeMutableBufferPointer { d in
                img.uv.withUnsafeBufferPointer { s in _ = memcpy(d.baseAddress! + ((sy + row) / 2) * W + sx, s.baseAddress! + (yy / 2) * W + sx, sw) }
            }
        }
        sim.push(&st, dirty: [r(sx, sy, sw, sh)])
    }
    sim.idle(&st, 0.7)
    results.append(("scrolling 1000x760 region, 24 px/frame", st))

    st = Stats()
    sim.engine.noteAction(display: 1, time: sim.t)
    let (bx, by, bw, bh) = (500, 100, 520, 360)
    for k in 1...8 {
        let hh = (bh * k / 8) & ~1
        sim.cur.blit(other, sx: 300, sy: 300 + bh - hh, dx: bx, dy: by, w: bw, h: hh)
        sim.push(&st, dirty: [r(bx, by, bw, hh)])
    }
    sim.idle(&st, 0.7)
    results.append(("sheet slides in (520x360, 8 frames)", st))

    st = Stats()
    sim.engine.noteAction(display: 1, time: sim.t)
    var dirty: [CGRect] = []
    for (i, s) in [(40, 40, 180, 90), (1180, 60, 260, 70), (120, 860, 420, 60)].enumerated() {
        sim.cur.blit(screens[(i + 2) % screens.count], sx: 600, sy: 400, dx: s.0, dy: s.1, w: s.2, h: s.3)
        dirty.append(r(s.0, s.1, s.2, s.3))
    }
    sim.push(&st, dirty: dirty)
    sim.idle(&st, 0.7)
    results.append(("three separate small updates", st))

    st = Stats()
    let (vx, vy, vw, vh) = (980, 600, 480, 270)
    for k in 0..<120 {
        sim.cur.blit(screens[k % screens.count], sx: 200 + (k * 4) % 400, sy: 200, dx: vx, dy: vy, w: vw, h: vh)
        sim.push(&st, dirty: [r(vx, vy, vw, vh)])
    }
    results.append(("video 480x270 for 4 s (active: heartbeats)", st))

    st = Stats()
    sim.engine.noteAction(display: 1, time: sim.t)
    sim.cur = other
    sim.push(&st, dirty: [r(0, 0, W, H)])
    sim.idle(&st, 0.7)
    results.append(("app switch (full-screen change)", st))

    st = Stats()
    for k in 0..<60 {
        sim.cur = screens[k % screens.count]
        sim.push(&st, dirty: [])
    }
    results.append(("worst case: every tile changes every frame", st))
    return (sim.engine, results)
}

for backend in [VisionConfig.Backend.cpu, .gpu] {
    let (engine, results) = scenarios(backend)
    print("\n## Scenarios, backend \(backend) — push() ms\n")
    print("| scenario | frames | p50 | p99 | max | events |")
    print("|---|---|---|---|---|---|")
    var ids: [UInt64] = []
    for (name, st) in results {
        var ev: [String] = []
        if st.changed > 0 { ev.append("changed×\(st.changed)") }
        if !st.scrolled.isEmpty { ev.append("scrolled×\(st.scrolled.count) dy=\(Array(Set(st.scrolled)).sorted())") }
        if st.appeared > 0 { ev.append("appeared×\(st.appeared)") }
        if st.live > 0 { ev.append("live×\(st.live)") }
        if st.settled > 0 { ev.append("settled×\(st.settled)") }
        if !st.keyframes.isEmpty { ev.append("keyframes \(st.keyframes.count) (\(st.keyframes.filter(\.1).count) full)") }
        print(String(format: "| %@ | %d | %.3f | %.3f | %.3f | %@ |", name, st.times.count, st.pct(0.5), st.pct(0.99), st.pct(1), ev.joined(separator: ", ")))
        ids += st.keyframes.map(\.0)
    }
    guard backend == .cpu else { continue }
    print("\n## Keyframes (backend cpu)\n")
    print("| id | kind | image | JPEG bytes | compose+encode ms | header |")
    print("|---|---|---|---|---|---|")
    var index = ""
    for id in ids {
        guard let kf = engine.waitForKeyframe(id: id, timeout: 5) else { continue }
        let file = String(format: "kf_%03d_%@.jpg", kf.id, kf.full ? "full" : "delta")
        try kf.jpeg.write(to: out.appendingPathComponent(file))
        index += "\(file)\t\(kf.header)\n"
        print(String(format: "| %d | %@ %@ | %dx%d | %d | %.2f | `%@` |", kf.id, kf.full ? "full" : "delta", kf.reason.rawValue,
                     kf.width, kf.height, kf.jpeg.count, kf.encodeDuration * 1e3, kf.header))
    }
    try index.write(to: out.appendingPathComponent("index.txt"), atomically: true, encoding: .utf8)
}
// MARK: Ring buffer

do {
    var c = VisionConfig()
    c.ringSeconds = 30
    let e = VisionEngine(config: c)
    var t = 5000.0
    var withRing: [Double] = []
    var offers: [Double] = []
    for k in 0..<(30 * 40) {  // 40 s of a changing screen at 30 fps
        let pb = screens[k % screens.count].buffer()
        t += frameDT
        let s = DispatchTime.now().uptimeNanoseconds
        _ = e.push(pb, display: 1, time: t, dirty: [])
        withRing.append(Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6)
        if k % 3 == 0 { offers.append(e.recorder(display: 1)!.lastOfferDuration * 1e3) }
    }
    offers.sort()
    let rec = e.recorder(display: 1)!
    let s0 = DispatchTime.now().uptimeNanoseconds
    let clip = try await e.exportClip(display: 1, lastSeconds: 2)
    let exportMs = Double(DispatchTime.now().uptimeNanoseconds - s0) / 1e6
    let s1 = DispatchTime.now().uptimeNanoseconds
    let all = try await e.exportClip(display: 1, lastSeconds: 30)
    let exportAllMs = Double(DispatchTime.now().uptimeNanoseconds - s1) / 1e6
    try clip.write(to: out.appendingPathComponent("clip_2s.mp4"))
    try all.write(to: out.appendingPathComponent("clip_30s.mp4"))
    withRing.sort()
    print("\n## Ring buffer (H.264 \(rec.width)x\(rec.height), 10 fps, 1 Mbps, 30 s)\n")
    print(String(format: "- push p50 %.3f / p99 %.3f ms with the ring on (every frame changes, all tiles; ring work is off-thread)", withRing[withRing.count / 2], withRing[withRing.count * 99 / 100]))
    print(String(format: "- scale (VTPixelTransfer) + encode submit, on the recorder queue: p50 %.3f / p99 %.3f ms per recorded frame", offers[offers.count / 2], offers[offers.count * 99 / 100]))
    print(String(format: "- held %.1f s, %d KB in RAM", rec.duration, rec.bytes / 1024))
    print(String(format: "- exportClip(2 s) %.1f ms → %d KB fMP4; exportClip(30 s) %.1f ms → %d KB", exportMs, clip.count / 1024, exportAllMs, all.count / 1024))
}
print("\nkeyframes written to \(out.path)")
