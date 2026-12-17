import CoreVideo
import Foundation

/// Tile grid of a display.
struct TileGrid: Equatable {
    let width: Int, height: Int, tile: Int
    let tilesX: Int, tilesY: Int

    init(width: Int, height: Int, tile: Int) {
        self.width = width; self.height = height; self.tile = tile
        tilesX = (width + tile - 1) / tile
        tilesY = (height + tile - 1) / tile
    }

    var count: Int { tilesX * tilesY }

    func rect(_ t: Int) -> IRect {
        let x = (t % tilesX) * tile, y = (t / tilesX) * tile
        return IRect(x, y, min(tile, width - x), min(tile, height - y))
    }

    func pixels(_ t: Int) -> Int { rect(t).area }
}

enum RowSource { case current, previous, reference }

/// The change map: compares frames tile by tile. Two backends: Metal compute (`GPUTileDiffer`)
/// and CPU SIMD (`CPUTileDiffer`).
protocol TileDiffer: AnyObject {
    var grid: TileGrid { get }
    /// Compare `cur` with `prev` on `dirtyTiles` (nil = all). Appends tiles that differ to
    /// `changed` and stores their SAD against the keyframe reference in `keySAD` (backends may
    /// refresh `keySAD` of other tiles too).
    func analyze(cur: CVPixelBuffer, prev: CVPixelBuffer, dirtyTiles: [Int32]?, changed: inout [Int32], keySAD: inout [UInt32])
    /// Content signature of a tile of the last analysed `cur` (for blink detection).
    func signature(tile: Int) -> UInt64
    /// The same signature computed on the keyframe reference.
    func referenceSignature(tile: Int) -> UInt64
    /// Per-row signatures of tile column `tx`, rows `y0..<y1`, of the current or previous frame of
    /// the last analysis, or of the keyframe reference.
    func rowSignatures(tx: Int, y0: Int, y1: Int, source: RowSource, into: UnsafeMutablePointer<UInt32>)
    /// Copy `rects` (nil = whole frame) of `latest` into the keyframe reference and refresh
    /// `keySAD` of the affected tiles.
    func updateReference(from latest: CVPixelBuffer, rects: [IRect]?, keySAD: inout [UInt32])
    /// Release per-frame resources (locks, textures).
    func endFrame()
}

/// NV12 pixel buffers.
public enum NV12 {
    /// An IOSurface-backed, Metal-compatible `420v` buffer tagged BT.709 like ScreenCaptureKit's.
    public static func makeBuffer(width: Int, height: Int, fullRange: Bool = false) -> CVPixelBuffer? {
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var pb: CVPixelBuffer?
        let fmt = fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        guard CVPixelBufferCreate(nil, width, height, fmt, attrs as CFDictionary, &pb) == kCVReturnSuccess, let pb else { return nil }
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        return pb
    }

    /// Locked plane pointers of an NV12 buffer.
    struct Planes {
        let y: UnsafeMutablePointer<UInt8>, yStride: Int
        let uv: UnsafeMutablePointer<UInt8>, uvStride: Int
        let width: Int, height: Int
    }

    static func lock(_ pb: CVPixelBuffer, readOnly: Bool = true) -> Planes? {
        guard CVPixelBufferLockBaseAddress(pb, readOnly ? .readOnly : []) == kCVReturnSuccess else { return nil }
        guard CVPixelBufferGetPlaneCount(pb) >= 2,
              let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
              let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)
        else {
            CVPixelBufferUnlockBaseAddress(pb, readOnly ? .readOnly : [])
            return nil
        }
        return Planes(y: y.assumingMemoryBound(to: UInt8.self), yStride: CVPixelBufferGetBytesPerRowOfPlane(pb, 0),
                      uv: uv.assumingMemoryBound(to: UInt8.self), uvStride: CVPixelBufferGetBytesPerRowOfPlane(pb, 1),
                      width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
    }

    static func unlock(_ pb: CVPixelBuffer, readOnly: Bool = true) {
        CVPixelBufferUnlockBaseAddress(pb, readOnly ? .readOnly : [])
    }
}

/// FNV-1a style row signature over bytes (CPU backend).
@inline(__always)
func rowHash(_ p: UnsafePointer<UInt8>, _ n: Int) -> UInt32 {
    var h: UInt32 = 2_166_136_261
    var i = 0
    while i + 8 <= n {
        let v = UnsafeRawPointer(p + i).loadUnaligned(as: UInt64.self)
        h = (h ^ UInt32(truncatingIfNeeded: v)) &* 16_777_619
        h = (h ^ UInt32(truncatingIfNeeded: v >> 32)) &* 16_777_619
        i += 8
    }
    while i < n {
        h = (h ^ UInt32(p[i])) &* 16_777_619
        i += 1
    }
    return h
}

@inline(__always)
func combineSignature(_ h: UInt64, _ row: UInt32) -> UInt64 {
    (h &* 0x100_0000_01B3) ^ UInt64(row)
}
