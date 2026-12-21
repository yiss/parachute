import CoreVideo
import Foundation

/// A short-lived, immutable view of the raw tile revisions, independent of keyframe selection.
public struct TileSnapshot: Sendable {
    public struct Version: Sendable, Equatable {
        let epoch: UUID
        let sequence: UInt64
    }
    public let version: Version
    let grid: TileGrid
    let stamps: [UInt64]
    public var size: CGSize { CGSize(width: grid.width, height: grid.height) }

    /// Global points, including displays whose origin is negative. A discontinuity invalidates
    /// the whole region. A limit bounds the work for callers that will fall back to a full read.
    public func changes(since old: Version?, in region: CGRect, displayFrame: CGRect, limit: Int = 64) -> [CGRect] {
        let clipped = region.intersection(displayFrame)
        guard !clipped.isEmpty else { return [] }
        guard let old, old.epoch == version.epoch, old.sequence <= version.sequence else { return [clipped] }
        guard old != version else { return [] }
        let sx = displayFrame.width / size.width, sy = displayFrame.height / size.height
        let tw = CGFloat(grid.tile) * sx, th = CGFloat(grid.tile) * sy
        let x0 = max(0, Int((clipped.minX - displayFrame.minX) / tw))
        let x1 = min(grid.tilesX, Int(((clipped.maxX - displayFrame.minX) / tw).rounded(.up)))
        let y0 = max(0, Int((clipped.minY - displayFrame.minY) / th))
        let y1 = min(grid.tilesY, Int(((clipped.maxY - displayFrame.minY) / th).rounded(.up)))
        var result: [CGRect] = []
        for y in y0..<y1 {
            for x in x0..<x1 where stamps[y * grid.tilesX + x] > old.sequence {
                let tile = grid.rect(y * grid.tilesX + x).cgRect
                let rect = CGRect(x: displayFrame.minX + tile.minX * sx, y: displayFrame.minY + tile.minY * sy,
                                  width: tile.width * sx, height: tile.height * sy).intersection(clipped)
                if !rect.isEmpty {
                    guard result.count < limit else { return [clipped] }
                    result.append(rect)
                }
            }
        }
        return result
    }
}

/// SCK buffers are read-only for their lifetime. Capture revision and pixels under one lock.
public struct ObservedFrame: @unchecked Sendable {
    public let buffer: CVPixelBuffer
    public let tiles: TileSnapshot
    public let time: Double
}
