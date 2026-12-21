import CoreGraphics
import CoreVideo
import Foundation
import ParachuteKit

/// Why a keyframe was taken.
public enum KeyframeReason: String, Sendable {
    /// First keyframe of a display, or the session just became active.
    case start
    /// The screen settled after a significant change.
    case settle
    /// The screen settled after an agent action.
    case action
    /// A new compact region (sheet, menu, popover) appeared.
    case appeared
    /// Periodic keyframe while active (only when something differs).
    case heartbeat
    /// Explicitly requested (e.g. the model called `look()`).
    case requested
}

/// One crop of a keyframe: `src` in source frame pixels, `dst` in encoded image pixels (both
/// origin top-left).
public struct AtlasRegion: Sendable, Equatable {
    public let label: Character
    public let src: CGRect
    public let dst: CGRect
    /// What happened there: `full`, `changed`, `appeared`, `scrolled dy=…` or `live`.
    public var note: String = "changed"

    /// Map a point in encoded-image pixels back to source frame pixels.
    public func sourcePoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: src.minX + (p.x - dst.minX) * src.width / dst.width,
                y: src.minY + (p.y - dst.minY) * src.height / dst.height)
    }
}

/// An encoded keyframe: a full frame or a delta atlas of changed regions.
public struct Keyframe: Sendable {
    public let id: UInt64
    public let display: DisplayID
    public let time: Double
    public let full: Bool
    public let reason: KeyframeReason
    /// Baseline JPEG.
    public internal(set) var jpeg: Data
    /// Encoded image size.
    public let width: Int
    public let height: Int
    /// Source frame size (pixels).
    public let srcWidth: Int
    public let srcHeight: Int
    /// Crop mapping. Full frames have one region (label `*`) covering everything.
    public let regions: [AtlasRegion]
    /// Actual changed tiles in buffer pixels before context padding; empty when too broad.
    public internal(set) var damage: [CGRect] = []
    /// Compact text for the model's visual timeline.
    public let header: String
    /// Compose + encode time on the encoder queue (seconds).
    public internal(set) var encodeDuration: Double

    /// Map a point in encoded-image pixels to source frame pixels, if it falls inside a region.
    public func sourcePoint(_ p: CGPoint) -> CGPoint? {
        regions.first { $0.dst.contains(p) }?.sourcePoint(p)
    }
}

/// A keyframe decided on the capture thread, to be rendered on the encoder queue.
struct PendingKeyframe: @unchecked Sendable {
    var meta: Keyframe
    var job: RenderJob
}

/// What `DisplayState` needs from the engine.
struct EngineContext {
    let config: VisionConfig
    let active: Bool
    let t0: Double
    let nextID: () -> UInt64
    let submit: (PendingKeyframe) -> Void
}

private struct TileState {
    /// Content signature, maintained only for tiles in small change components (0 = unknown).
    var hash: UInt64 = 0
    /// Signature of the state before the previous change (A→B→A blink detection).
    var alt: UInt64 = 0
    var lastChange = -Double.infinity
    var runStart = -Double.infinity
    var quietBefore = Double.infinity
    var caretAt = -Double.infinity
    var scrollAt = -Double.infinity
    var runFrames = 0
    var toggles = 0
    var live = false
}

/// Result of comparing the latest frame with the last keyframe reference.
struct KeyAnalysis {
    var damage: [CGRect] = []
    /// Changed regions (non-live, non-caret), in pixels.
    var comps: [IRect] = []
    /// Live regions that differ from the reference.
    var live: [IRect] = []
    /// Pixel fraction of non-live changed tiles, and including live tiles.
    var fraction = 0.0
    var totalFraction = 0.0
    var appeared: [IRect] = []
}

// Per-frame tile flags.
private let fChanged: UInt8 = 1
private let fScroll: UInt8 = 2
private let fCaret: UInt8 = 4
private let fNewLive: UInt8 = 8
private let fMember: UInt8 = 16

/// How long a caret-classified tile stays excluded from keyframe triggering.
private let caretMemory = 3.0
/// Tiles that scrolled this recently cannot become live.
private let scrollMemory = 0.5
/// Max tile columns sampled for scroll detection.
private let scrollColumns = 16

/// Per-display state: change map, motion classes, settle detector, keyframe selection.
final class DisplayState {
    let id: DisplayID
    let grid: TileGrid
    let differ: TileDiffer
    /// The most recent frame (retained: it is the source for keyframes and the next comparison).
    private(set) var latest: CVPixelBuffer?
    var lastTime = -Double.infinity
    var want: (reason: KeyframeReason, full: Bool)?

    private var tiles: [TileState]
    private let epoch = UUID()
    private var sequence: UInt64 = 0
    private var revisions: [UInt64]
    private var actionTarget: CGRect?

    var tileSnapshot: TileSnapshot {
        TileSnapshot(version: .init(epoch: epoch, sequence: sequence), grid: grid, stamps: revisions)
    }

    func lastChange(in rect: CGRect) -> Double {
        var last = -Double.infinity
        for t in tiles.indices where tiles[t].lastChange > last && grid.rect(t).cgRect.intersects(rect) {
            last = tiles[t].lastChange
        }
        return last
    }

    /// Regions that change continuously (video, animation), in pixels: live tiles merged per row.
    func liveRects() -> [CGRect] {
        var out: [CGRect] = []
        for y in 0..<grid.tilesY {
            var x = 0
            while x < grid.tilesX {
                guard tiles[y * grid.tilesX + x].live else { x += 1; continue }
                let start = x
                while x < grid.tilesX, tiles[y * grid.tilesX + x].live { x += 1 }
                let a = grid.rect(y * grid.tilesX + start), b = grid.rect(y * grid.tilesX + x - 1)
                out.append(CGRect(x: a.x, y: a.y, width: b.x + b.w - a.x, height: a.h))
            }
        }
        return out
    }
    private var keySAD: [UInt32]
    private var flags: [UInt8]
    private var dirtyMask: [UInt8]
    private var dirtyList: [Int32] = []
    private var changed: [Int32] = []
    private var list: [Int32] = []
    private var labeler: Labeler
    /// Per component: [toggling, live, energetic, caret(0/1)].
    private var agg: [SIMD4<Int32>] = []
    private var rowsC: [UInt32], rowsP: [UInt32]

    private var lastChange = -Double.infinity
    private var episode: (start: Double, significant: Bool)?
    private var action: (armed: Double, sawChange: Bool)?
    private var lastKey = -Double.infinity
    private var hasFull = false
    private var liveCount = 0
    private var scrolls: [(rect: IRect, dy: Int)] = []
    private var epScrolls: [IRect] = []
    private var appeared: [IRect] = []

    init(id: DisplayID, width: Int, height: Int, config: VisionConfig) {
        self.id = id
        let wantGPU = config.backend == .gpu
        let tile = wantGPU ? 32 : max(8, min(64, config.tile)) & ~1
        grid = TileGrid(width: width, height: height, tile: tile)
        differ = (wantGPU ? GPUTileDiffer(grid: grid) : nil) ?? CPUTileDiffer(grid: grid)
        let n = grid.count
        tiles = Array(repeating: TileState(), count: n)
        revisions = Array(repeating: 0, count: n)
        keySAD = Array(repeating: UInt32.max / 2, count: n)
        flags = Array(repeating: 0, count: n)
        dirtyMask = Array(repeating: 0, count: n)
        dirtyList.reserveCapacity(n)
        changed.reserveCapacity(n)
        list.reserveCapacity(n)
        labeler = Labeler(count: n)
        agg.reserveCapacity(256)
        rowsC = Array(repeating: 0, count: height)
        rowsP = Array(repeating: 0, count: height)
    }

    func matches(width: Int, height: Int) -> Bool { grid.width == width && grid.height == height }

    private func threshold(_ t: Int, _ cfg: VisionConfig) -> UInt32 {
        UInt32(max(1, cfg.diffThreshold) * grid.pixels(t))
    }

    private func fraction(pixels: Int) -> Double {
        Double(pixels) / Double(grid.width * grid.height)
    }

    // MARK: Hot path

    func push(_ pb: CVPixelBuffer, time: Double, dirty: [CGRect], ctx: EngineContext, out: inout [VisionEvent]) {
        let ts = max(time, lastTime)
        sequence &+= 1
        lastTime = ts
        defer { differ.endFrame() }
        guard let prev = latest else {
            latest = pb
            changed.removeAll(keepingCapacity: true)
            differ.analyze(cur: pb, prev: pb, dirtyTiles: nil, changed: &changed, keySAD: &keySAD)
            for t in 0..<grid.count {
                tiles[t].hash = differ.signature(tile: t)
                tiles[t].alt = tiles[t].hash
            }
            evaluate(ctx: ctx, now: ts, out: &out)
            return
        }
        let cfg = ctx.config
        let tile = grid.tile

        // 1. Dirty tiles (empty = unknown → all).
        var dirtyTiles: [Int32]?
        if !dirty.isEmpty {
            for i in dirtyMask.indices { dirtyMask[i] = 0 }
            for r in dirty {
                let x0 = max(0, Int(r.minX.rounded(.down))), y0 = max(0, Int(r.minY.rounded(.down)))
                let x1 = min(grid.width, Int(r.maxX.rounded(.up))), y1 = min(grid.height, Int(r.maxY.rounded(.up)))
                if x1 <= x0 || y1 <= y0 { continue }
                for ty in (y0 / tile)..<((y1 + tile - 1) / tile) {
                    for tx in (x0 / tile)..<((x1 + tile - 1) / tile) { dirtyMask[ty * grid.tilesX + tx] = 1 }
                }
            }
            dirtyList.removeAll(keepingCapacity: true)
            for t in 0..<grid.count where dirtyMask[t] != 0 { dirtyList.append(Int32(t)) }
            dirtyTiles = dirtyList
        }

        // 2. Change map against the previous frame and the keyframe reference.
        changed.removeAll(keepingCapacity: true)
        differ.analyze(cur: pb, prev: prev, dirtyTiles: dirtyTiles, changed: &changed, keySAD: &keySAD)
        latest = pb
        if changed.isEmpty {
            evaluate(ctx: ctx, now: ts, out: &out)
            return
        }
        for index in changed {
            let t = Int(index)
            revisions[t] = sequence
            flags[t] |= fChanged
        }

        // 3. Components.
        labeler.run(tilesX: grid.tilesX, tilesY: grid.tilesY, tiles: changed) { flags[$0] & fChanged != 0 }

        // Signatures only matter for caret-blink detection, i.e. for tiny components.
        for t32 in changed {
            let t = Int(t32)
            let small = labeler.comp(of: t).map { labeler.comps[$0].count <= 2 } ?? false
            let h = small ? differ.signature(tile: t) : 0
            let acted = action.map { ts >= $0.armed && !$0.sawChange } == true
                && (actionTarget?.intersects(grid.rect(t).cgRect) ?? true)
            if acted { tiles[t].caretAt = -.infinity }
            tiles[t].toggles = !acted && h != 0 && h == tiles[t].alt ? tiles[t].toggles + 1 : 0
            tiles[t].alt = tiles[t].hash
            tiles[t].hash = h
        }

        // 4. Scroll detection on tall components.
        for c in labeler.comps where c.tilesH >= 3 && c.tilesW >= 2 && c.count >= 6 {
            guard let found = detectScroll(c) else { continue }
            // Partial tiles at the edges of a scroll view don't match on their own.
            let cx0 = max(c.x0, found.0 - 1), cx1 = min(c.x1, found.1 + 1), dy = found.2
            for ty in c.y0..<c.y1 {
                for tx in cx0..<cx1 {
                    let t = ty * grid.tilesX + tx
                    if flags[t] & fChanged != 0 {
                        flags[t] |= fScroll
                        tiles[t].scrollAt = ts
                    }
                }
            }
            let px = Comp(x0: cx0, y0: c.y0, x1: cx1, y1: c.y1, count: 0).px(tile: tile, width: grid.width, height: grid.height)
            if let k = scrolls.firstIndex(where: { $0.rect.intersects(px) }) {
                scrolls[k].rect = scrolls[k].rect.union(px)
                scrolls[k].dy += dy
            } else {
                scrolls.append((px, dy))
            }
            if !epScrolls.contains(where: { $0.intersects(px) }) { epScrolls.append(px) }
            out.append(.scrolled(display: id, time: ts, rect: px.cgRect, dy: Double(dy)))
        }

        // 5. Change runs → live tiles.
        var newlyLive = 0
        for t32 in changed {
            let t = Int(t32)
            let gap = ts - tiles[t].lastChange
            tiles[t].lastChange = ts
            if gap > cfg.liveGap || tiles[t].runFrames == 0 {
                tiles[t].runFrames = 1
                tiles[t].runStart = ts
                tiles[t].quietBefore = gap
            } else {
                tiles[t].runFrames += 1
            }
            // Scrolling content is not "live" even if it keeps changing.
            if !tiles[t].live && ts - tiles[t].scrollAt > scrollMemory
                && tiles[t].runFrames >= cfg.liveAfterFrames && ts - tiles[t].runStart >= cfg.liveMinDuration {
                tiles[t].live = true
                liveCount += 1
                flags[t] |= fNewLive
                newlyLive += 1
            }
        }

        // 6. Per-component aggregates: blinking caret, energy.
        agg.removeAll(keepingCapacity: true)
        agg.append(contentsOf: repeatElement(.zero, count: labeler.comps.count))
        for t32 in changed {
            let t = Int(t32)
            guard let ci = labeler.comp(of: t) else { continue }
            if tiles[t].toggles > 0 { agg[ci][0] += 1 }
            if tiles[t].live { agg[ci][1] += 1 }
        }
        for (ci, c) in labeler.comps.enumerated() where c.count <= 2 && Int(agg[ci][0]) == c.count && agg[ci][1] == 0 {
            agg[ci][3] = 1  // one or two tiles flipping back to a previous state: a caret
        }
        var energyPixels = 0
        for t32 in changed {
            let t = Int(t32)
            guard let ci = labeler.comp(of: t) else { continue }
            if agg[ci][3] != 0 {
                flags[t] |= fCaret
                tiles[t].caretAt = ts
            } else if !tiles[t].live {
                agg[ci][2] += 1
                energyPixels += grid.pixels(t)
            }
        }

        // 7. Changed event, episode tracking.
        if energyPixels > 0 {
            let areaFraction = fraction(pixels: energyPixels)
            var rects: [CGRect] = []
            for (ci, c) in labeler.comps.enumerated() where agg[ci][2] > 0 {
                rects.append(c.px(tile: tile, width: grid.width, height: grid.height).cgRect)
            }
            out.append(.changed(display: id, time: ts, rects: rects, areaFraction: areaFraction))
            lastChange = ts
            if episode == nil { episode = (ts, false) }
            if areaFraction >= cfg.minChangeFraction { episode?.significant = true }
            if let a = action, ts >= a.armed { action?.sawChange = true }
        }

        // 8. Live events for regions that just became live.
        if newlyLive > 0 {
            list.removeAll(keepingCapacity: true)
            for t in 0..<grid.count where tiles[t].live {
                list.append(Int32(t))
                flags[t] |= fMember
            }
            labeler.run(tilesX: grid.tilesX, tilesY: grid.tilesY, tiles: list) { flags[$0] & fMember != 0 }
            var fresh = Array(repeating: false, count: labeler.comps.count)
            for t32 in list where flags[Int(t32)] & fNewLive != 0 {
                if let ci = labeler.comp(of: Int(t32)) { fresh[ci] = true }
            }
            for (ci, c) in labeler.comps.enumerated() where fresh[ci] {
                out.append(.live(display: id, time: ts, rect: c.px(tile: tile, width: grid.width, height: grid.height).cgRect))
            }
            for t32 in list { flags[Int(t32)] &= ~fMember }
        }

        for t32 in changed { flags[Int(t32)] = 0 }
        evaluate(ctx: ctx, now: ts, out: &out)
    }

    /// Vertical scroll inside a component: (tile column start, end, dy).
    private func detectScroll(_ c: Comp) -> (Int, Int, Int)? {
        let y0 = c.y0 * grid.tile, y1 = min(c.y1 * grid.tile, grid.height), n = y1 - y0
        let cols = c.tilesW, ns = min(cols, scrollColumns)
        var res: [(col: Int, dy: Int)] = []
        for k in 0..<ns {
            let col = c.x0 + k * cols / ns
            let dy: Int? = rowsC.withUnsafeMutableBufferPointer { rc in
                rowsP.withUnsafeMutableBufferPointer { rp in
                    differ.rowSignatures(tx: col, y0: y0, y1: y1, source: .current, into: rc.baseAddress!)
                    differ.rowSignatures(tx: col, y0: y0, y1: y1, source: .previous, into: rp.baseAddress!)
                    return ScrollMatch.columnShift(UnsafeBufferPointer(rebasing: rc[0..<n]), UnsafeBufferPointer(rebasing: rp[0..<n]))
                }
            }
            if let dy { res.append((col, dy)) }
        }
        var best: (dy: Int, n: Int)?
        for r in res where r.dy != 0 {
            let cnt = res.filter { $0.dy == r.dy }.count
            if cnt > (best?.n ?? 0) { best = (r.dy, cnt) }
        }
        guard let best, best.n >= 2, best.n * 2 >= res.count else { return nil }
        let agreeing = res.filter { $0.dy == best.dy }.map(\.col)
        let first = c.x0, last = c.x0 + (ns - 1) * cols / ns
        var a = agreeing.min()!, b = agreeing.max()! + 1
        // Most sampled columns agree: the whole component is the scroll view.
        if a == first || best.n * 2 >= ns { a = c.x0 }
        if b == last + 1 || best.n * 2 >= ns { b = c.x1 }
        return (a, b, best.dy)
    }

    /// Does the region's current content match the keyframe reference shifted vertically?
    private func contentShifted(_ r: IRect) -> Bool {
        let y0 = r.y, y1 = r.bottom, n = y1 - y0
        let tx0 = r.x / grid.tile, cols = max(1, (r.right + grid.tile - 1) / grid.tile - tx0)
        let ns = min(cols, 8)
        var shifted = 0, decided = 0
        for k in 0..<ns {
            let tx = tx0 + k * cols / ns
            let dy: Int? = rowsC.withUnsafeMutableBufferPointer { rc in
                rowsP.withUnsafeMutableBufferPointer { rp in
                    differ.rowSignatures(tx: tx, y0: y0, y1: y1, source: .current, into: rc.baseAddress!)
                    differ.rowSignatures(tx: tx, y0: y0, y1: y1, source: .reference, into: rp.baseAddress!)
                    return ScrollMatch.columnShift(UnsafeBufferPointer(rebasing: rc[0..<n]), UnsafeBufferPointer(rebasing: rp[0..<n]))
                }
            }
            if let dy {
                decided += 1
                if dy != 0 { shifted += 1 }
            }
        }
        return shifted > 0 && shifted * 2 >= decided
    }

    // MARK: Timers

    func noteAction(time: Double, target: CGRect?) {
        action = (time, false)
        actionTarget = target
    }

    /// Live release, settle, action timeout, heartbeat, pending keyframe requests.
    func evaluate(ctx: EngineContext, now: Double, out: inout [VisionEvent]) {
        guard latest != nil else { return }
        let cfg = ctx.config
        if liveCount > 0 {
            var released = false
            for t in tiles.indices where tiles[t].live && now - tiles[t].lastChange >= cfg.liveRelease {
                tiles[t].live = false
                tiles[t].runFrames = 0
                liveCount -= 1
                released = true
            }
            // Re-evaluate what the region settled on.
            if released && episode == nil { episode = (now, false) }
        }

        var reason: KeyframeReason?
        var forceFull = false
        var analysis: KeyAnalysis?
        if let w = want {
            want = nil
            reason = w.reason
            forceFull = w.full
        }
        if let ep = episode, now - lastChange >= cfg.settle {
            episode = nil
            let a = keyAnalysis(cfg: cfg, now: now, episode: ep)
            epScrolls.removeAll()
            for r in a.appeared {
                out.append(.appeared(display: id, time: now, rect: r.cgRect))
                appeared.append(r)
            }
            var acted = false
            if let act = action, act.sawChange {
                action = nil
                acted = true
            }
            let significant = a.fraction >= cfg.minChangeFraction
            if acted || (ctx.active && (ep.significant || significant)) {
                out.append(.settled(display: id, time: now))
            }
            let mayKey = ctx.active || cfg.keyframesWhenIdle
            if reason == nil {
                // The executor waits for the result of its action: say so even if a region appeared.
                if acted && !a.comps.isEmpty {
                    reason = .action
                } else if mayKey && !a.appeared.isEmpty {
                    reason = .appeared
                } else if mayKey && significant {
                    reason = .settle
                }
            }
            analysis = a
        }
        if let act = action, !act.sawChange, now - act.armed >= max(cfg.actionTimeout, cfg.settle) {
            action = nil
            out.append(.settled(display: id, time: now))
        }
        if reason == nil && ctx.active && hasFull && now - lastKey >= cfg.heartbeat && anyKeyDirty(cfg) {
            reason = .heartbeat
            // Even if nothing turns out worth sending, wait a full period before retrying.
            lastKey = now
        }
        if let reason {
            _ = makeKeyframe(ctx: ctx, now: now, reason: reason, forceFull: forceFull, analysis: analysis, out: &out)
        }
    }

    private func anyKeyDirty(_ cfg: VisionConfig) -> Bool {
        let thr = UInt32(max(1, cfg.diffThreshold) * grid.tile * grid.tile)
        return keySAD.contains { $0 >= thr }
    }

    /// Compare the latest frame with the last keyframe reference.
    private func keyAnalysis(cfg: VisionConfig, now: Double, episode ep: (start: Double, significant: Bool)?) -> KeyAnalysis {
        var ka = KeyAnalysis()
        let tile = grid.tile
        for passLive in [false, true] {
            list.removeAll(keepingCapacity: true)
            for t in 0..<grid.count where tiles[t].live == passLive && keySAD[t] >= threshold(t, cfg) {
                list.append(Int32(t))
                flags[t] |= fMember
            }
            labeler.run(tilesX: grid.tilesX, tilesY: grid.tilesY, tiles: list) { flags[$0] & fMember != 0 }
            // [caret-only tiles, fresh-in-episode tiles, pixels]
            var counts = Array(repeating: SIMD3<Int>.zero, count: labeler.comps.count)
            for t32 in list {
                let t = Int(t32)
                guard let ci = labeler.comp(of: t) else { continue }
                let s = tiles[t]
                if !passLive, ka.damage.count <= 96 { ka.damage.append(grid.rect(t).cgRect) }
                // Caret-only difference: the tile blinks and one of its two phases is what the
                // keyframe shows.
                let blinking = s.toggles > 0 || now - s.caretAt < caretMemory
                if blinking && labeler.comps[ci].count <= 2 && s.hash != 0 {
                    let ref = differ.referenceSignature(tile: t)
                    if s.hash == ref || s.alt == ref { counts[ci][0] += 1 }
                }
                if let ep, s.runStart >= ep.start, s.quietBefore >= cfg.appearQuiet { counts[ci][1] += 1 }
                counts[ci][2] += grid.pixels(t)
            }
            for (c, k) in zip(labeler.comps, counts) {
                let px = c.px(tile: tile, width: grid.width, height: grid.height)
                ka.totalFraction += fraction(pixels: k[2])
                if passLive {
                    ka.live.append(px)
                    continue
                }
                if c.count <= 2 && k[0] == c.count { continue }  // blinking caret
                ka.fraction += fraction(pixels: k[2])
                ka.comps.append(px)
                if ep != nil, c.tilesW >= 3, c.tilesH >= 2, c.count >= 6, c.count * 10 >= c.bboxTiles * 6,
                   fraction(pixels: px.area) <= 0.6, k[1] * 10 >= c.count * 7 {
                    ka.appeared.append(px)
                }
            }
            for t32 in list { flags[Int(t32)] &= ~fMember }
        }
        // A scroll view changes as a whole from its first frame (a sliding sheet starts small),
        // and a scrolled region still holds its old content, shifted.
        ka.appeared.removeAll { r in epScrolls.contains { $0.intersection(r).area * 10 >= r.area * 7 } }
        ka.appeared.removeAll { contentShifted($0) }
        return ka
    }

    // MARK: Keyframes

    /// Decide and submit a keyframe from the latest frame. Returns its id.
    func makeKeyframe(ctx: EngineContext, now: Double, reason: KeyframeReason, forceFull: Bool,
                      analysis: KeyAnalysis?, out: inout [VisionEvent]) -> UInt64? {
        guard let latest else { return nil }
        let cfg = ctx.config
        let ka = analysis ?? keyAnalysis(cfg: cfg, now: now, episode: nil)
        let ew = grid.width & ~1, eh = grid.height & ~1
        let frameArea = Double(ew * eh)
        let maxRegions = min(26, max(1, cfg.maxRegions))
        var full = forceFull || !hasFull || ka.totalFraction > cfg.fullFraction
        var rects: [IRect] = []
        var fromLive = false
        if !full {
            rects = ka.comps.map { $0.padClip(cfg.cropPad, ew, eh).evenOut(ew, eh) }
            if rects.isEmpty && reason != .requested {
                rects = ka.live.map { $0.padClip(cfg.cropPad, ew, eh).evenOut(ew, eh) }
                fromLive = true
            }
            rects.removeAll { $0.isEmpty }
            if rects.isEmpty { return nil }
            mergeRects(&rects, gap: cfg.cropPad, max: maxRegions)
            // Images below ~544 px are upscaled (and billed) anyway: spend that on context.
            let minSide = min(cfg.minAtlasSide, cfg.maxImageSide)
            let base = rects
            var pad = 0
            while true {
                let l = AtlasLayout.pack(rects.map { ($0.w, $0.h) }, maxSide: cfg.maxImageSide)
                if max(l.width, l.height) >= minSide || rects.contains(where: { $0.w >= ew && $0.h >= eh }) || pad >= 512 { break }
                pad += 32
                var grown = base.map { $0.padClip(pad, ew, eh).evenOut(ew, eh) }
                mergeRects(&grown, gap: 0, max: maxRegions)
                if Double(grown.reduce(0) { $0 + $1.area }) > cfg.fullFraction * frameArea { break }
                rects = grown
            }
            if Double(rects.reduce(0) { $0 + $1.area }) > cfg.fullFraction * frameArea { full = true }
        }
        // Reading order: top to bottom, left to right.
        rects.sort { ($0.y / grid.tile, $0.x) < ($1.y / grid.tile, $1.x) }

        let id = ctx.nextID()
        let secs = String(format: "%.2f", max(0, now - ctx.t0))
        let layout: AtlasLayout.Layout
        let src: [IRect]
        let labels: [Character]?
        let regions: [AtlasRegion]
        let header: String
        if full {
            let s = IRect(0, 0, ew, eh)
            layout = AtlasLayout.full(width: ew, height: eh, maxSide: cfg.maxImageSide)
            src = [s]
            labels = nil
            regions = [AtlasRegion(label: "*", src: s.cgRect, dst: layout.dst[0].cgRect, note: "full")]
            header = "[f\(id) +\(secs)s d\(self.id) full \(layout.width)x\(layout.height) src \(grid.width)x\(grid.height) (\(reason.rawValue))]"
            differ.updateReference(from: latest, rects: nil, keySAD: &keySAD)
            hasFull = true
        } else {
            layout = AtlasLayout.pack(rects.map { ($0.w, $0.h) }, maxSide: cfg.maxImageSide)
            src = rects
            let lbl: [Character] = rects.indices.map { Character(UnicodeScalar(UInt8(65 + $0))) }
            labels = lbl
            var notes: [String] = []
            var parts: [String] = []
            for (r, l) in zip(rects, lbl) {
                let what: String
                if fromLive {
                    what = "live"
                } else if appeared.contains(where: { $0.intersects(r) }) {
                    what = "appeared"
                } else if let s = scrolls.first(where: { $0.rect.intersects(r) }) {
                    what = "scrolled dy=\(s.dy)"
                } else {
                    what = "changed"
                }
                parts.append("\(l)=\(r) \(what)")
                notes.append(what)
            }
            regions = zip(zip(zip(rects, layout.dst), lbl), notes).map {
                AtlasRegion(label: $0.0.1, src: $0.0.0.0.cgRect, dst: $0.0.0.1.cgRect, note: $0.1)
            }
            if !fromLive && !ka.live.isEmpty {
                parts.append("live=" + ka.live.map(\.description).joined(separator: ","))
            }
            header = "[f\(id) +\(secs)s d\(self.id) delta \(layout.width)x\(layout.height): " + parts.joined(separator: "; ") + "]"
            // The model has now seen these regions: move the reference forward there.
            differ.updateReference(from: latest, rects: rects, keySAD: &keySAD)
        }
        out.append(.keyframe(display: self.id, time: now, keyframeID: id, full: full))
        var meta = Keyframe(id: id, display: self.id, time: now, full: full, reason: reason, jpeg: Data(),
                            width: layout.width, height: layout.height, srcWidth: grid.width, srcHeight: grid.height,
                            regions: regions, header: header, encodeDuration: 0)
        if !full, !fromLive, ka.damage.count <= 96 { meta.damage = ka.damage }
        ctx.submit(PendingKeyframe(meta: meta, job: RenderJob(source: latest, layout: layout, src: src, labels: labels)))
        lastKey = now
        scrolls.removeAll()
        appeared.removeAll()
        return id
    }
}
