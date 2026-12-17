import Foundation

/// Tuning knobs. Times are in seconds (host clock, same as ScreenCaptureKit PTS).
public struct VisionConfig: Sendable {
    /// Tile size in pixels. The GPU change map requires 32 (one SIMD group per tile row).
    public var tile = 32
    /// Mean absolute difference per tile sample (Y + CbCr) against the last keyframe for a tile to
    /// count as "changed since the model last saw it".
    public var diffThreshold = 2
    /// Quiet time after the last change before the display counts as settled.
    public var settle = 0.120
    /// After `noteAction`, emit `settled` anyway if nothing changed for this long.
    public var actionTimeout = 0.600
    /// Heartbeat keyframes while active (only when something differs from the last keyframe).
    public var heartbeat = 2.0
    /// Longest side of encoded images.
    public var maxImageSide = 1280
    /// Delta atlases smaller than this (long side) get crops grown with surrounding context,
    /// since the API upscales small images anyway.
    public var minAtlasSide = 544
    public var jpegQuality = 0.7
    /// A tile changing in this many frames of one run (gaps ≤ `liveGap`) …
    public var liveAfterFrames = 10
    /// … for at least this long becomes *live* (suppressed).
    public var liveMinDuration = 0.5
    public var liveGap = 0.25
    /// A live tile that has not changed for this long is un-suppressed.
    public var liveRelease = 1.5
    /// Minimum changed-area fraction that counts as significant (keyframe-worthy).
    public var minChangeFraction = 0.002
    /// Above this changed-area fraction a full keyframe is sent instead of a delta atlas.
    public var fullFraction = 0.35
    /// A region counts as *appeared* if its tiles were quiet this long before changing.
    public var appearQuiet = 0.5
    /// Max crops in a delta atlas (≤ 26).
    public var maxRegions = 12
    /// Padding around each crop, in pixels.
    public var cropPad = 8
    /// Encoded keyframes kept in memory (the latest full keyframe per display is always kept).
    public var keyframeHistory = 64
    /// Take settle/appeared keyframes even while not active.
    public var keyframesWhenIdle = false
    /// Change-map backend. The CPU is faster on this workload: dirty regions are small, and a GPU
    /// round trip costs more than the comparison.
    public var backend: Backend = .cpu
    /// Encode keyframes on the calling thread (tests, benches) instead of the encoder queue.
    public var encodeSynchronously = false

    /// Keep the last `ringSeconds` of every display as hardware H.264 in RAM (0 = off), for
    /// `exportClip`. Encoded at `ringFPS`, longest side `ringMaxSide`, `ringBitrate` bits/s.
    public var ringSeconds = 0.0
    public var ringFPS = 10.0
    public var ringMaxSide = 1280
    public var ringBitrate = 1_000_000

    public enum Backend: Sendable {
        /// Compare in place on the CPU (SIMD), restricted to SCK dirty rects. Default.
        case cpu
        /// Metal compute over all tiles (synchronous wait), tile size 32.
        case gpu
    }

    public init() {}
}
