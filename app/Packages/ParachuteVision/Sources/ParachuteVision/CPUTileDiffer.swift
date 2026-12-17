import CoreVideo
import Foundation

/// Sum of absolute differences of `n` bytes (NEON via Swift SIMD).
@inline(__always)
func sadBytes(_ a: UnsafePointer<UInt8>, _ b: UnsafePointer<UInt8>, _ n: Int) -> UInt32 {
    var acc = SIMD16<UInt16>(repeating: 0)
    var i = 0
    var total: UInt32 = 0
    var iters = 0
    while i + 16 <= n {
        let x = UnsafeRawPointer(a + i).loadUnaligned(as: SIMD16<UInt8>.self)
        let y = UnsafeRawPointer(b + i).loadUnaligned(as: SIMD16<UInt8>.self)
        acc &+= SIMD16<UInt16>(truncatingIfNeeded: pointwiseMax(x, y) &- pointwiseMin(x, y))
        i += 16
        iters += 1
        if iters == 256 {
            total &+= UInt32(acc.wrappedSum())
            acc = .zero
            iters = 0
        }
    }
    total &+= SIMD16<UInt32>(truncatingIfNeeded: acc).wrappedSum()
    while i < n {
        total &+= UInt32(a[i] > b[i] ? a[i] - b[i] : b[i] - a[i])
        i += 1
    }
    return total
}

/// Change map on the CPU: compares the current SCK buffer with the previous one (both retained,
/// read in place) on dirty tiles only, and with a CPU copy of the keyframe reference.
final class CPUTileDiffer: TileDiffer {
    let grid: TileGrid
    private let cw: Int, ch: Int, uvRowBytes: Int
    private var refY: [UInt8]
    private var refUV: [UInt8]
    private var cur: CVPixelBuffer?, prev: CVPixelBuffer?
    private var curPlanes: NV12.Planes?, prevPlanes: NV12.Planes?
    private var locked: [CVPixelBuffer] = []

    init(grid: TileGrid) {
        self.grid = grid
        cw = (grid.width + 1) / 2
        ch = (grid.height + 1) / 2
        uvRowBytes = cw * 2
        refY = Array(repeating: 0, count: grid.width * grid.height)
        refUV = Array(repeating: 128, count: uvRowBytes * ch)
        locked.reserveCapacity(4)
    }

    private func planes(_ pb: CVPixelBuffer) -> NV12.Planes? {
        guard let p = NV12.lock(pb) else { return nil }
        locked.append(pb)
        return p
    }

    func endFrame() {
        for pb in locked { NV12.unlock(pb) }
        locked.removeAll(keepingCapacity: true)
        curPlanes = nil
        prevPlanes = nil
    }

    private func current() -> NV12.Planes? {
        if curPlanes == nil, let cur { curPlanes = planes(cur) }
        return curPlanes
    }

    private func previous() -> NV12.Planes? {
        if prevPlanes == nil, let prev { prevPlanes = planes(prev) }
        return prevPlanes
    }

    /// Chroma geometry of a tile: (byte x offset, byte width, first row, rows).
    @inline(__always)
    private func uvGeo(_ r: IRect) -> (Int, Int, Int, Int) {
        let uvx = r.x, uvw = ((r.right + 1) / 2 - r.x / 2) * 2
        let uvy = r.y / 2, uvh = (r.bottom + 1) / 2 - uvy
        return (uvx, uvw, uvy, uvh)
    }

    func analyze(cur: CVPixelBuffer, prev: CVPixelBuffer, dirtyTiles: [Int32]?, changed: inout [Int32], keySAD: inout [UInt32]) {
        endFrame()
        self.cur = cur
        self.prev = prev
        guard let c = current(), let p = previous() else { return }
        refY.withUnsafeBufferPointer { ry in
            refUV.withUnsafeBufferPointer { ruv in
                func check(_ t: Int) {
                    let r = self.grid.rect(t)
                    let (uvx, uvw, uvy, uvh) = self.uvGeo(r)
                    var differs = false
                    for row in r.y..<r.bottom where !differs {
                        differs = memcmp(c.y + row * c.yStride + r.x, p.y + row * p.yStride + r.x, r.w) != 0
                    }
                    for row in uvy..<(uvy + uvh) where !differs {
                        differs = memcmp(c.uv + row * c.uvStride + uvx, p.uv + row * p.uvStride + uvx, uvw) != 0
                    }
                    if !differs { return }
                    changed.append(Int32(t))
                    var sad: UInt32 = 0
                    for row in r.y..<r.bottom {
                        sad &+= sadBytes(c.y + row * c.yStride + r.x, ry.baseAddress! + row * self.grid.width + r.x, r.w)
                    }
                    for row in uvy..<(uvy + uvh) {
                        sad &+= sadBytes(c.uv + row * c.uvStride + uvx, ruv.baseAddress! + row * self.uvRowBytes + uvx, uvw)
                    }
                    keySAD[t] = sad
                }
                if let dirtyTiles {
                    for t in dirtyTiles { check(Int(t)) }
                } else {
                    for t in 0..<grid.count { check(t) }
                }
            }
        }
    }

    func signature(tile t: Int) -> UInt64 {
        guard let c = current() else { return 0 }
        return signature(t, y: c.y, yStride: c.yStride, uv: c.uv, uvStride: c.uvStride)
    }

    func referenceSignature(tile t: Int) -> UInt64 {
        refY.withUnsafeMutableBufferPointer { ry in
            refUV.withUnsafeMutableBufferPointer { ruv in
                signature(t, y: ry.baseAddress!, yStride: grid.width, uv: ruv.baseAddress!, uvStride: uvRowBytes)
            }
        }
    }

    private func signature(_ t: Int, y: UnsafeMutablePointer<UInt8>, yStride: Int, uv: UnsafeMutablePointer<UInt8>, uvStride: Int) -> UInt64 {
        let r = grid.rect(t)
        let (uvx, uvw, uvy, uvh) = uvGeo(r)
        var h: UInt64 = 0x5BD1_E995
        for row in r.y..<r.bottom { h = combineSignature(h, rowHash(y + row * yStride + r.x, r.w)) }
        for row in uvy..<(uvy + uvh) { h = combineSignature(h, rowHash(uv + row * uvStride + uvx, uvw)) }
        return h | 1
    }

    func rowSignatures(tx: Int, y0: Int, y1: Int, source: RowSource, into out: UnsafeMutablePointer<UInt32>) {
        let x0 = tx * grid.tile, w = min(grid.tile, grid.width - x0)
        switch source {
        case .current, .previous:
            guard let p = source == .current ? current() : previous() else { return }
            for y in y0..<y1 { out[y - y0] = rowHash(p.y + y * p.yStride + x0, w) }
        case .reference:
            refY.withUnsafeBufferPointer { ry in
                for y in y0..<y1 { out[y - y0] = rowHash(ry.baseAddress! + y * grid.width + x0, w) }
            }
        }
    }

    func updateReference(from latest: CVPixelBuffer, rects: [IRect]?, keySAD: inout [UInt32]) {
        guard let s = NV12.lock(latest) else { return }
        defer { NV12.unlock(latest) }
        let all = [IRect(0, 0, grid.width, grid.height)]
        let fw = grid.width
        refY.withUnsafeMutableBufferPointer { ry in
            refUV.withUnsafeMutableBufferPointer { ruv in
                for r in rects ?? all {
                    for row in r.y..<r.bottom {
                        memcpy(ry.baseAddress! + row * fw + r.x, s.y + row * s.yStride + r.x, r.w)
                    }
                    let (uvx, uvw, uvy, uvh) = uvGeo(r)
                    for row in uvy..<(uvy + uvh) {
                        memcpy(ruv.baseAddress! + row * uvRowBytes + uvx, s.uv + row * s.uvStride + uvx, uvw)
                    }
                }
                guard let rects else {
                    for t in 0..<grid.count { keySAD[t] = 0 }
                    return
                }
                for r in rects {
                    for ty in (r.y / grid.tile)..<((r.bottom + grid.tile - 1) / grid.tile) {
                        for tx in (r.x / grid.tile)..<((r.right + grid.tile - 1) / grid.tile) {
                            let t = ty * grid.tilesX + tx
                            let tr = grid.rect(t)
                            let (uvx, uvw, uvy, uvh) = uvGeo(tr)
                            var sad: UInt32 = 0
                            for row in tr.y..<tr.bottom {
                                sad &+= sadBytes(s.y + row * s.yStride + tr.x, ry.baseAddress! + row * fw + tr.x, tr.w)
                            }
                            for row in uvy..<(uvy + uvh) {
                                sad &+= sadBytes(s.uv + row * s.uvStride + uvx, ruv.baseAddress! + row * uvRowBytes + uvx, uvw)
                            }
                            keySAD[t] = sad
                        }
                    }
                }
            }
        }
    }
}
