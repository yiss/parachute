import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ParachuteKit
import Testing
@testable import ParachuteVision

private let frame = 1.0 / 30

/// Synthetic NV12 screen content; every `buffer()` is a fresh IOSurface buffer (the engine
/// retains the latest frame, like SCK buffers).
private struct Synth {
    let w: Int, h: Int
    var y: [UInt8]
    var uv: [UInt8]

    init(_ w: Int, _ h: Int) {
        self.w = w; self.h = h
        y = Array(repeating: 220, count: w * h)
        uv = Array(repeating: 128, count: w * h / 2)
        for i in 0..<6 { fill(40 + i * 150, 20, 100, 12, 60) }
    }

    mutating func fill(_ x: Int, _ yy: Int, _ fw: Int, _ fh: Int, _ v: UInt8) {
        for r in yy..<max(yy, min(yy + fh, h)) { for c in x..<max(x, min(x + fw, w)) { y[r * w + c] = v } }
    }

    mutating func noise(_ x: Int, _ yy: Int, _ fw: Int, _ fh: Int, seed: UInt64) {
        var s = seed
        for r in yy..<max(yy, min(yy + fh, h)) {
            for c in x..<max(x, min(x + fw, w)) {
                s = s &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                y[r * w + c] = UInt8(truncatingIfNeeded: s >> 56)
            }
        }
    }

    func buffer() -> CVPixelBuffer {
        let pb = NV12.makeBuffer(width: w, height: h)!
        let p = NV12.lock(pb, readOnly: false)!
        for r in 0..<h { y.withUnsafeBufferPointer { memcpy(p.y + r * p.yStride, $0.baseAddress! + r * w, w) } }
        for r in 0..<(h / 2) { uv.withUnsafeBufferPointer { memcpy(p.uv + r * p.uvStride, $0.baseAddress! + r * w, w) } }
        NV12.unlock(pb, readOnly: false)
        return pb
    }
}

private func engine(_ backend: VisionConfig.Backend) -> VisionEngine {
    var c = VisionConfig()
    c.encodeSynchronously = true
    c.backend = backend
    return VisionEngine(config: c)
}

private extension VisionEngine {
    func push(_ s: Synth, _ t: Double, dirty: [CGRect] = []) -> [VisionEvent] {
        push(s.buffer(), display: 1, time: t, dirty: dirty)
    }
}

private func count(_ ev: [VisionEvent], _ f: (VisionEvent) -> Bool) -> Int { ev.filter(f).count }

private func keyframeIDs(_ ev: [VisionEvent], full: Bool? = nil) -> [UInt64] {
    ev.compactMap {
        if case let .keyframe(_, _, id, f) = $0, full == nil || f == full { return id }
        return nil
    }
}

@Test(arguments: [VisionConfig.Backend.cpu, .gpu])
func noChangeNoEvents(_ backend: VisionConfig.Backend) {
    let e = engine(backend)
    let s = Synth(640, 480)
    _ = e.push(s, 0)
    for i in 1..<20 {
        #expect(e.push(s, Double(i) * frame).isEmpty)
        #expect(e.push(s, Double(i) * frame + 0.001, dirty: [CGRect(x: 10, y: 10, width: 100, height: 100)]).isEmpty)
    }
}

@Test(arguments: [VisionConfig.Backend.cpu, .gpu])
func movingRectIsChanged(_ backend: VisionConfig.Backend) throws {
    let e = engine(backend)
    var s = Synth(640, 480)
    _ = e.push(s, 0)
    s.fill(200, 200, 40, 40, 10)
    let ev = e.push(s, frame)
    let changed = ev.compactMap { if case let .changed(_, _, rects, frac) = $0 { return (rects, frac) }; return nil }
    try #require(changed.count == 1)
    #expect(changed[0].0.count == 1)
    let r = changed[0].0[0]
    #expect(r.contains(CGPoint(x: 200, y: 200)) && r.contains(CGPoint(x: 239, y: 239)))
    #expect(changed[0].1 > 0 && changed[0].1 < 0.05)
}

@Test func dirtyRectsRestrictTheCPUCheck() {
    let e = engine(.cpu)
    var s = Synth(640, 480)
    _ = e.push(s, 0)
    s.fill(500, 400, 20, 20, 0)
    #expect(e.push(s, frame, dirty: [CGRect(x: 0, y: 0, width: 100, height: 100)]).isEmpty)
}

@Test(arguments: [VisionConfig.Backend.cpu, .gpu])
func scrollIsDetectedWithDy(_ backend: VisionConfig.Backend) {
    let e = engine(backend)
    var content = Synth(600, 1200)
    content.noise(0, 0, 600, 1200, seed: 7)
    func frameAt(_ off: Int) -> Synth {
        var s = Synth(800, 700)
        for r in 0..<600 {
            for c in 0..<600 { s.y[(r + 64) * 800 + 96 + c] = content.y[(r + off) * 600 + c] }
        }
        return s
    }
    let a = frameAt(0)
    _ = e.push(a, 0)
    let ev = e.push(frameAt(40), frame)
    let scrolls = ev.compactMap { if case let .scrolled(_, _, rect, dy) = $0 { return (rect, dy) }; return nil }
    #expect(scrolls.count == 1)
    #expect(scrolls.first?.1 == 40)
    if let r = scrolls.first?.0 {
        #expect(r.minX <= 96 && r.maxX >= 696 && r.minY <= 64 && r.maxY >= 664, "\(r)")
    }
    let back = e.push(a, 2 * frame)
    #expect(back.contains { if case let .scrolled(_, _, _, dy) = $0 { return dy == -40 }; return false })
}

@Test(arguments: [VisionConfig.Backend.cpu, .gpu])
func appearedBoxGetsDeltaKeyframe(_ backend: VisionConfig.Backend) throws {
    let e = engine(backend)
    e.setActive(true)
    var s = Synth(1024, 768)
    s.noise(0, 700, 1024, 68, seed: 3)
    let first = e.push(s, 0)
    #expect(keyframeIDs(first, full: true).count == 1, "activation → full keyframe")
    var t = 0.0
    for _ in 0..<30 {
        t += frame
        #expect(e.push(s, t).isEmpty)
    }
    s.fill(300, 200, 320, 224, 250)
    s.noise(320, 240, 280, 40, seed: 9)
    var all: [VisionEvent] = []
    for _ in 0..<10 {
        t += frame
        all += e.push(s, t)
    }
    let appeared = all.compactMap { if case let .appeared(_, _, r) = $0 { return r }; return nil }
    try #require(appeared.count == 1, "\(all)")
    let r = appeared[0]
    #expect(r.minX <= 300 && r.maxX >= 620 && r.minY <= 200 && r.maxY >= 424 && r.width < 400 && r.height < 300)
    let id = try #require(keyframeIDs(all, full: false).first)
    let kf = try #require(e.waitForKeyframe(id: id))
    #expect(!kf.full && kf.reason == .appeared && kf.regions.count == 1)
    #expect(kf.header.contains("A=(") && kf.header.contains("appeared"), "\(kf.header)")
    #expect(kf.jpeg.prefix(2) == Data([0xFF, 0xD8]))
    let reg = kf.regions[0]
    let p = try #require(kf.sourcePoint(CGPoint(x: reg.dst.minX + 1, y: reg.dst.minY + 1)))
    #expect(abs(p.x - reg.src.minX - 1) < 1 && abs(p.y - reg.src.minY - 1) < 1)
    #expect(e.latestFull(display: 1) != nil)
}

@Test(arguments: [VisionConfig.Backend.cpu, .gpu])
func caretBlinkIsSuppressed(_ backend: VisionConfig.Backend) {
    let e = engine(backend)
    var s = Synth(640, 480)
    _ = e.push(s, 0)
    var changed = 0
    var t = 0.0
    for i in 1...150 {
        t += frame
        let on = (i / 15) % 2 == 1
        s.fill(300, 104, 2, 18, on ? 0 : 220)
        changed += count(e.push(s, t)) { if case .changed = $0 { return true }; return false }
    }
    #expect(changed == 1, "only the caret's first appearance counts")
}

@Test(arguments: [VisionConfig.Backend.cpu, .gpu])
func animationBecomesLiveAndIsSuppressed(_ backend: VisionConfig.Backend) {
    let e = engine(backend)
    var s = Synth(800, 600)
    _ = e.push(s, 0)
    var t = 0.0
    var liveAt: Int?
    var changedAfterLive = 0
    for i in 1...90 {
        t += frame
        s.noise(100, 100, 200, 150, seed: UInt64(i))
        for ev in e.push(s, t) {
            switch ev {
            case let .live(_, _, rect):
                #expect(rect.contains(CGPoint(x: 150, y: 150)) && rect.width <= 256)
                if liveAt == nil { liveAt = i }
            case .changed where liveAt != nil: changedAfterLive += 1
            default: break
            }
        }
    }
    #expect(liveAt.map { (10...25).contains($0) } == true, "live after \(String(describing: liveAt)) frames")
    #expect(changedAfterLive == 0)
    // Other changes still reported while the live region animates.
    s.noise(100, 100, 200, 150, seed: 1000)
    s.fill(500, 400, 64, 64, 0)
    #expect(count(e.push(s, t + frame)) { if case .changed = $0 { return true }; return false } == 1)
    // Stops animating → released after `liveRelease`.
    _ = e.tick(time: t + 3)
    s.noise(100, 100, 200, 150, seed: 2000)
    #expect(count(e.push(s, t + 3.1)) { if case .changed = $0 { return true }; return false } == 1)
}

@Test(arguments: [VisionConfig.Backend.cpu, .gpu])
func settleAfterActionEmitsSettledAndKeyframe(_ backend: VisionConfig.Backend) throws {
    let e = engine(backend)
    e.setActive(true)
    var s = Synth(800, 600)
    _ = e.push(s, 0)
    var t = 10 * frame
    _ = e.push(s, t)
    e.noteAction(display: 1, time: t + 0.001)
    var events: [(Double, VisionEvent)] = []
    var changeEnd = 0.0
    for k in 0..<3 {
        t += frame
        s.fill(100 + k * 60, 300, 50, 30, 30)
        events += e.push(s, t).map { (t, $0) }
        changeEnd = t
    }
    for _ in 0..<10 {
        t += frame
        events += e.push(s, t).map { (t, $0) }
    }
    let settled = events.filter { if case .settled = $0.1 { return true }; return false }.map(\.0)
    try #require(settled.count == 1)
    #expect(settled[0] >= changeEnd + 0.12 - 1e-9 && settled[0] <= changeEnd + 0.16)
    let id = try #require(keyframeIDs(events.map(\.1), full: false).first)
    let kf = try #require(e.waitForKeyframe(id: id))
    #expect(kf.reason == .action)
    #expect(kf.regions.contains { $0.src.contains(CGPoint(x: 130, y: 310)) })
}

@Test func actionWithoutChangeTimesOut() {
    let e = engine(.cpu)
    let s = Synth(320, 240)
    _ = e.push(s, 0)
    e.noteAction(display: nil, time: frame)
    #expect(e.tick(time: frame + 0.3).isEmpty)
    #expect(count(e.tick(time: frame + 0.7)) { if case .settled = $0 { return true }; return false } == 1)
}

@Test func tileFreshnessSurvivesKeyframesAndBlinkSuppression() throws {
    let e = engine(.cpu)
    e.setActive(true)
    var s = Synth(640, 480)
    let display = CGRect(x: -320, y: 10, width: 320, height: 240)
    _ = e.push(s, 1)
    let old = try #require(e.observation(display: 1)?.tiles.version)
    s.fill(330, 330, 8, 12, 0)
    _ = e.push(s, 1.1)
    _ = e.requestKeyframe(display: 1, full: true)
    let first = try #require(e.observation(display: 1)?.tiles.version)
    s.fill(330, 330, 8, 12, 220)
    _ = e.push(s, 1.6)
    let now = try #require(e.observation(display: 1)?.tiles)
    let tile = CGRect(x: -160, y: 170, width: 16, height: 16)
    #expect(now.changes(since: old, in: display, displayFrame: display) == [tile])
    #expect(now.changes(since: first, in: display, displayFrame: display) == [tile])
    #expect(now.changes(since: old, in: CGRect(x: -300, y: 10, width: 40, height: 40), displayFrame: display).isEmpty)
    #expect(e.lastChange(display: 1, pixels: CGRect(x: 330, y: 330, width: 5, height: 5)) == 1.6)
    e.removeDisplay(1)
    _ = e.push(s, 2)
    #expect(e.observation(display: 1)?.tiles.changes(since: first, in: display, displayFrame: display) == [display])
}

@Test func tinyActionTogglesAreNotCaretsAndOnlyArmOneDisplay() throws {
    let e = engine(.cpu)
    e.setActive(true)
    var s = Synth(1440, 900)
    _ = e.push(s, 0)
    _ = e.push(s.buffer(), display: 2, time: 0, dirty: [])
    let target = CGRect(x: 330, y: 330, width: 8, height: 12)
    for i in 1...3 {
        let t = Double(i)
        e.noteAction(display: 1, time: t, target: target)
        s.fill(330, 330, 8, 12, i == 2 ? 220 : 0)
        let changes = e.push(s, t + 0.04)
        #expect(count(changes) { if case .changed = $0 { true } else { false } } == 1)
        let events = e.tick(time: t + 0.17)
        #expect(events.contains(.settled(display: 1, time: t + 0.17)))
        let id = try #require(keyframeIDs(events).first)
        let frame = try #require(e.keyframe(id: id))
        #expect(frame.damage == [CGRect(x: 320, y: 320, width: 32, height: 32)])
        #expect(frame.regions[0].src.width > 32)
        #expect(e.tick(time: t + 0.7).isEmpty)
    }
}

@Test(arguments: [VisionConfig.Backend.cpu, .gpu])
func bigChangeGivesFullKeyframeAndRequestsWork(_ backend: VisionConfig.Backend) throws {
    let e = engine(backend)
    e.setActive(true)
    var s = Synth(800, 600)
    _ = e.push(s, 0)
    s.noise(0, 0, 800, 400, seed: 5)
    var ev = e.push(s, frame)
    ev += e.tick(time: frame + 0.2)
    let full = keyframeIDs(ev, full: true)
    try #require(full.count == 1, "\(ev)")
    let kf = try #require(e.waitForKeyframe(id: full[0]))
    #expect(kf.width == 800 && kf.height == 600 && kf.reason == .settle)
    // Nothing changed since: a delta request yields nothing, a full request a keyframe.
    #expect(e.requestKeyframe(display: 1, full: false) == nil)
    let id = try #require(e.requestKeyframe(display: 1, full: true))
    #expect(keyframeIDs(e.tick(time: frame + 0.3)) == [id])
    #expect(e.waitForKeyframe(id: id)?.full == true)
}

@Test func backgroundEncoderDelivers() throws {
    let e = VisionEngine(config: VisionConfig())
    e.setActive(true)
    let s = Synth(1512, 982)
    let id = try #require(keyframeIDs(e.push(s, 0)).first)
    let kf = try #require(e.waitForKeyframe(id: id, timeout: 5))
    #expect(kf.width == 1280 && kf.height == 832)
    #expect(kf.header.hasPrefix("[f\(id) +0.00s d1 full 1280x832"), "\(kf.header)")
}

@Test func resetDropsInFlightFramesAcrossSessions() throws {
    let e = VisionEngine()
    e.setActive(true)
    let s = Synth(640, 480)
    let first = try #require(keyframeIDs(e.push(s, 0)).first)
    e.resetSession()
    #expect(e.observation(display: 1) == nil)
    e.setActive(true)
    let next = try #require(keyframeIDs(e.push(s, 2)).first)
    #expect(next > first)
    #expect(e.waitForKeyframe(id: next) != nil)
    #expect(e.keyframe(id: first) == nil)
}

// MARK: Pure logic

@Test func atlasPacksWithoutOverlap() {
    var seed: UInt64 = 12345
    func rnd(_ m: Int) -> Int {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int(seed >> 33) % m & ~1
    }
    for n in (0..<200).map({ 1 + $0 % 12 }) {
        let sizes = (0..<n).map { _ in (2 + rnd(900), 2 + rnd(700)) }
        let l = AtlasLayout.pack(sizes, maxSide: 1280)
        #expect(l.width <= 1280 && l.height <= 1280)
        for (i, a) in l.dst.enumerated() {
            let ca = AtlasLayout.cell(of: a)
            #expect(ca.x >= 0 && ca.y >= 0 && ca.right <= l.width && ca.bottom <= l.height)
            #expect(a.x % 2 == 0 && a.y % 2 == 0 && a.w % 2 == 0 && a.h % 2 == 0)
            for b in l.dst[(i + 1)...] { #expect(!ca.intersects(AtlasLayout.cell(of: b))) }
            if l.scale == 1 { #expect(a.w == sizes[i].0 && a.h == sizes[i].1) }
        }
    }
    let f = AtlasLayout.full(width: 1512, height: 982, maxSide: 1280)
    #expect(f.width == 1280 && f.height == 832)
}

@Test func columnShiftFindsDy() {
    func rows(_ seed: UInt32, _ n: Int) -> [UInt32] { (0..<n).map { UInt32($0) &* 2_654_435_761 ^ seed } }
    let content = rows(1, 400)
    let prev = Array(content[0..<300]), cur = Array(content[40..<340])
    let shift: ([UInt32], [UInt32]) -> Int? = { a, b in
        a.withUnsafeBufferPointer { pa in b.withUnsafeBufferPointer { ScrollMatch.columnShift(pa, $0) } }
    }
    #expect(shift(cur, prev) == 40)
    #expect(shift(prev, cur) == -40)
    #expect(shift(prev, prev) == 0)
    #expect(shift(rows(2, 300), prev) == nil)
    #expect(shift(Array(repeating: 7, count: 300), Array(repeating: 7, count: 300)) == nil)
}

@Test func labelerFindsComponents() {
    let tiles: [Int32] = [0, 1, 7, 16, 17, 23]
    let set = Set(tiles)
    var l = Labeler(count: 24)
    l.run(tilesX: 6, tilesY: 4, tiles: tiles) { set.contains(Int32($0)) }
    #expect(l.comps == [Comp(x0: 0, y0: 0, x1: 2, y1: 2, count: 3), Comp(x0: 4, y0: 2, x1: 6, y1: 4, count: 3)])
    var r = [IRect(0, 0, 10, 10), IRect(12, 0, 10, 10), IRect(100, 100, 5, 5)]
    mergeRects(&r, gap: 4, max: 10)
    #expect(r.count == 2)
    mergeRects(&r, gap: 0, max: 1)
    #expect(r == [IRect(0, 0, 105, 105)])
}

@Test func ringBufferExportsPlayableMP4() async throws {
    var c = VisionConfig()
    c.encodeSynchronously = true
    c.ringSeconds = 3
    let e = VisionEngine(config: c)
    var s = Synth(640, 480)
    var t = 100.0
    for i in 0..<150 {  // 5 s at 30 fps → ~10 fps kept, trimmed to the last ~3 s (+ GOP)
        s.fill(20 + (i * 4) % 560, 200, 40, 40, UInt8(i % 200))
        _ = e.push(s, t)
        // The real capture queue runs at 30 Hz. Advancing five virtual seconds in a few ms
        // otherwise measures asynchronous frame dropping instead of clip trimming.
        e.recorder(display: 1)?.waitForSubmission()
        t += frame
    }
    let rec = try #require(e.recorder(display: 1))
    let data = try await e.exportClip(display: 1, lastSeconds: 2)
    #expect(data.count > 1000)
    #expect(rec.duration <= 5.1 && rec.duration >= 2.9, "held \(rec.duration) s")
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("pv-clip-\(UUID()).mp4")
    try data.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let asset = AVURLAsset(url: url)
    let duration = try await asset.load(.duration).seconds
    let tracks = try await asset.loadTracks(withMediaType: .video)
    #expect(tracks.count == 1)
    #expect(duration >= 1.9 && duration <= 4.1, "clip \(duration) s")
    let size = try await tracks[0].load(.naturalSize)
    #expect(size.width == 640 && size.height == 480)
}
