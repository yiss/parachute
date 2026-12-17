import CoreVideo
import Foundation
import Metal
import ParachuteKit

/// Shared Metal objects (one per process).
final class MetalContext: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let tileDiff: MTLComputePipelineState
    let textureCache: CVMetalTextureCache

    nonisolated(unsafe) private static var cached: MetalContext??
    private static let lock = NSLock()

    /// nil when Metal is unavailable.
    static var shared: MetalContext? {
        lock.lock(); defer { lock.unlock() }
        if let c = cached { return c }
        let c = try? MetalContext()
        cached = .some(c)
        return c
    }

    private init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw NSError(domain: "ParachuteVision", code: 1, userInfo: [NSLocalizedDescriptionKey: "no Metal device"])
        }
        self.device = device
        self.queue = queue
        queue.label = "ParachuteVision"
        let lib = try device.makeLibrary(source: Self.shaderSource, options: nil)
        guard let fn = lib.makeFunction(name: "tile_diff") else {
            throw NSError(domain: "ParachuteVision", code: 2, userInfo: [NSLocalizedDescriptionKey: "tile_diff missing"])
        }
        tileDiff = try device.makeComputePipelineState(function: fn)
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw NSError(domain: "ParachuteVision", code: 3, userInfo: [NSLocalizedDescriptionKey: "texture cache"])
        }
        textureCache = cache
    }

    /// Zero-copy textures over the two planes of an IOSurface-backed NV12 buffer.
    func planeTextures(_ pb: CVPixelBuffer) -> (y: CVMetalTexture, c: CVMetalTexture)? {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var ty: CVMetalTexture?, tc: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pb, nil, .r8Uint, w, h, 0, &ty) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pb, nil, .rg8Uint, (w + 1) / 2, (h + 1) / 2, 1, &tc) == kCVReturnSuccess,
              let ty, let tc
        else { return nil }
        return (ty, tc)
    }

    /// One SIMD group (32 lanes = 32 pixel columns) per 32×32 tile. Per tile: SAD against the
    /// previous frame and against the keyframe reference (Y + CbCr), a content signature, and a
    /// signature for every row segment (scroll matching) of the current frame and the reference.
    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Params { uint width; uint height; uint tilesX; uint pad; };
    struct TileOut { uint sadPrev; uint sadKey; uint sigA; uint sigB; };

    kernel void tile_diff(texture2d<ushort, access::read> curY [[texture(0)]],
                          texture2d<ushort, access::read> curC [[texture(1)]],
                          texture2d<ushort, access::read> prevY [[texture(2)]],
                          texture2d<ushort, access::read> prevC [[texture(3)]],
                          texture2d<ushort, access::read> refY [[texture(4)]],
                          texture2d<ushort, access::read> refC [[texture(5)]],
                          constant Params& p [[buffer(0)]],
                          device TileOut* out [[buffer(1)]],
                          device uint* rowCur [[buffer(2)]],
                          device uint* rowRef [[buffer(3)]],
                          uint2 tg [[threadgroup_position_in_grid]],
                          uint lane [[thread_index_in_simdgroup]])
    {
        const uint x = tg.x * 32 + lane;
        const bool inX = x < p.width;
        const uint w1 = (lane * 0x9E3779B1u + 0x7F4A7C15u) | 1u;
        const uint w2 = (lane * 0x85EBCA6Bu + 0xC2B2AE35u) | 1u;
        const uint y0 = tg.y * 32;
        const uint y1 = min(y0 + 32, p.height);
        uint sadP = 0, sadK = 0, sigA = 0, sigB = 0;
        for (uint y = y0; y < y1; y++) {
            uint c = 0, r = 0;
            if (inX) {
                const uint2 q = uint2(x, y);
                c = curY.read(q).r;
                const uint pv = prevY.read(q).r;
                r = refY.read(q).r;
                sadP += absdiff(c, pv);
                sadK += absdiff(c, r);
            }
            const uint hc = simd_sum(c * w1) ^ (simd_sum((c + 1u) * w2) * 0x27D4EB2Fu);
            const uint hr = simd_sum(r * w1) ^ (simd_sum((r + 1u) * w2) * 0x27D4EB2Fu);
            if (lane == 0) {
                rowCur[y * p.tilesX + tg.x] = hc;
                rowRef[y * p.tilesX + tg.x] = hr;
            }
            sigA += hc * (2u * (y - y0) + 1u);
            sigB = rotate(sigB, 5u) ^ hc;
        }
        uint sigC = 0;
        const uint cw = (p.width + 1) / 2, ch = (p.height + 1) / 2;
        const uint cx = tg.x * 16 + lane;
        if (lane < 16 && cx < cw) {
            const uint cy1 = min(y0 / 2 + 16, ch);
            for (uint cy = y0 / 2; cy < cy1; cy++) {
                const uint2 q = uint2(cx, cy);
                const uint2 a = uint2(curC.read(q).rg), b = uint2(prevC.read(q).rg), k = uint2(refC.read(q).rg);
                sadP += absdiff(a.x, b.x) + absdiff(a.y, b.y);
                sadK += absdiff(a.x, k.x) + absdiff(a.y, k.y);
                sigC += (a.x * w1 + a.y * w2) * (2u * cy + 1u);
            }
        }
        sadP = simd_sum(sadP);
        sadK = simd_sum(sadK);
        sigC = simd_sum(sigC);
        if (lane == 0) {
            out[tg.y * p.tilesX + tg.x] = TileOut{sadP, sadK, sigA, sigB ^ sigC};
        }
    }
    """
}

/// Change map on the GPU: one compute dispatch over all tiles per frame, reading the current and
/// previous SCK buffers in place (IOSurface textures) and a private reference texture pair.
final class GPUTileDiffer: TileDiffer {
    let grid: TileGrid
    private let ctx: MetalContext
    private let refY: MTLTexture, refC: MTLTexture
    private let tileOut: MTLBuffer
    private var rowCur: MTLBuffer, rowPrev: MTLBuffer
    private let rowRef: MTLBuffer
    /// GPU time of the last dispatch (seconds), for benchmarks.
    private(set) var lastGPUTime: Double = 0
    /// CPU time spent creating textures, encoding and committing (what an asynchronous
    /// completion-handler design would still pay on the capture thread), seconds.
    private(set) var lastSubmitTime: Double = 0
    private var submitStart: Double = 0

    struct TileOut { var sadPrev: UInt32; var sadKey: UInt32; var sigA: UInt32; var sigB: UInt32 }

    init?(grid: TileGrid, context: MetalContext? = .shared) {
        guard grid.tile == 32, let ctx = context else { return nil }
        self.grid = grid
        self.ctx = ctx
        let d = ctx.device
        let dy = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Uint, width: grid.width, height: grid.height, mipmapped: false)
        dy.storageMode = .private
        dy.usage = [.shaderRead]
        let dc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg8Uint, width: (grid.width + 1) / 2,
                                                          height: (grid.height + 1) / 2, mipmapped: false)
        dc.storageMode = .private
        dc.usage = [.shaderRead]
        let rows = grid.height * grid.tilesX * 4
        guard let ry = d.makeTexture(descriptor: dy), let rc = d.makeTexture(descriptor: dc),
              let to = d.makeBuffer(length: grid.count * MemoryLayout<TileOut>.stride, options: .storageModeShared),
              let r1 = d.makeBuffer(length: rows, options: .storageModeShared),
              let r2 = d.makeBuffer(length: rows, options: .storageModeShared),
              let r3 = d.makeBuffer(length: rows, options: .storageModeShared)
        else { return nil }
        refY = ry; refC = rc; tileOut = to; rowCur = r1; rowPrev = r2; rowRef = r3
    }

    func endFrame() {}

    /// Encode and run the kernel synchronously.
    private func run(cur: (y: CVMetalTexture, c: CVMetalTexture), prev: (y: CVMetalTexture, c: CVMetalTexture),
                     blitRects: [IRect]?, blitFrom: (y: CVMetalTexture, c: CVMetalTexture)?) -> Bool {
        guard let cb = ctx.queue.makeCommandBuffer(),
              let cy = CVMetalTextureGetTexture(cur.y), let cc = CVMetalTextureGetTexture(cur.c),
              let py = CVMetalTextureGetTexture(prev.y), let pc = CVMetalTextureGetTexture(prev.c)
        else { return false }
        if let src = blitFrom, let sy = CVMetalTextureGetTexture(src.y), let sc = CVMetalTextureGetTexture(src.c),
           let blit = cb.makeBlitCommandEncoder() {
            let all = [IRect(0, 0, grid.width & ~1, grid.height & ~1)]
            for r in blitRects ?? all where !r.isEmpty {
                blit.copy(from: sy, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: r.x, y: r.y, z: 0),
                          sourceSize: MTLSize(width: r.w, height: r.h, depth: 1),
                          to: refY, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: r.x, y: r.y, z: 0))
                blit.copy(from: sc, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: r.x / 2, y: r.y / 2, z: 0),
                          sourceSize: MTLSize(width: r.w / 2, height: r.h / 2, depth: 1),
                          to: refC, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: r.x / 2, y: r.y / 2, z: 0))
            }
            blit.endEncoding()
        }
        guard let enc = cb.makeComputeCommandEncoder() else { return false }
        enc.setComputePipelineState(ctx.tileDiff)
        enc.setTextures([cy, cc, py, pc, refY, refC], range: 0..<6)
        var params = (UInt32(grid.width), UInt32(grid.height), UInt32(grid.tilesX), UInt32(0))
        enc.setBytes(&params, length: 16, index: 0)
        enc.setBuffer(tileOut, offset: 0, index: 1)
        enc.setBuffer(rowCur, offset: 0, index: 2)
        enc.setBuffer(rowRef, offset: 0, index: 3)
        enc.dispatchThreadgroups(MTLSize(width: grid.tilesX, height: grid.tilesY, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        enc.endEncoding()
        cb.commit()
        lastSubmitTime = HostClock.now() - submitStart
        cb.waitUntilCompleted()
        lastGPUTime = cb.gpuEndTime - cb.gpuStartTime
        return cb.status == .completed
    }

    func analyze(cur: CVPixelBuffer, prev: CVPixelBuffer, dirtyTiles: [Int32]?, changed: inout [Int32], keySAD: inout [UInt32]) {
        submitStart = HostClock.now()
        guard let ct = ctx.planeTextures(cur), let pt = cur === prev ? ct : ctx.planeTextures(prev) else { return }
        swap(&rowCur, &rowPrev)
        guard run(cur: ct, prev: pt, blitRects: nil, blitFrom: nil) else { return }
        let out = tileOut.contents().bindMemory(to: TileOut.self, capacity: grid.count)
        // The GPU looked at every tile; dirty rects are not needed.
        for t in 0..<grid.count {
            keySAD[t] = out[t].sadKey
            if out[t].sadPrev != 0 { changed.append(Int32(t)) }
        }
    }

    /// Luma-only tile signature from the row signatures (so it can be computed for the reference
    /// too).
    private func signature(_ t: Int, rows buf: MTLBuffer) -> UInt64 {
        let rows = buf.contents().bindMemory(to: UInt32.self, capacity: grid.height * grid.tilesX)
        let r = grid.rect(t), tx = t % grid.tilesX
        var h: UInt64 = 0x5BD1_E995
        for y in r.y..<r.bottom { h = combineSignature(h, rows[y * grid.tilesX + tx]) }
        return h | 1
    }

    func signature(tile t: Int) -> UInt64 { signature(t, rows: rowCur) }

    func referenceSignature(tile t: Int) -> UInt64 { signature(t, rows: rowRef) }

    func rowSignatures(tx: Int, y0: Int, y1: Int, source: RowSource, into out: UnsafeMutablePointer<UInt32>) {
        let buf: MTLBuffer = switch source {
        case .current: rowCur
        case .previous: rowPrev
        case .reference: rowRef
        }
        let rows = buf.contents().bindMemory(to: UInt32.self, capacity: grid.height * grid.tilesX)
        for y in y0..<y1 { out[y - y0] = rows[y * grid.tilesX + tx] }
    }

    func updateReference(from latest: CVPixelBuffer, rects: [IRect]?, keySAD: inout [UInt32]) {
        guard let lt = ctx.planeTextures(latest) else { return }
        // Blit into the reference, then re-run the kernel (latest vs latest) to refresh keySAD and
        // the reference row signatures. Row signatures of `latest` are unchanged.
        guard run(cur: lt, prev: lt, blitRects: rects, blitFrom: lt) else { return }
        let out = tileOut.contents().bindMemory(to: TileOut.self, capacity: grid.count)
        for t in 0..<grid.count { keySAD[t] = out[t].sadKey }
    }
}
