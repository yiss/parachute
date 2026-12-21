import CoreGraphics
import CoreVideo
import Foundation
import ParachuteKit

/// Parachute's screen pipeline: from captured frames to the changes worth showing the model.
///
/// ScreenCaptureKit delivers each display as NV12 (`420v`) at logical resolution. Call
/// `push` synchronously from the SCK sample handler queue; the engine analyses the frame in place
/// and turns the stream into a sparse visual timeline:
///
/// * a **change map** over 32 px tiles (restricted to SCK dirty rects) against the previous frame
///   (the previous SCK buffer, retained — no copies) and against the last keyframe the model saw;
/// * **motion classes**: changed, scrolled(dy), appeared, live (suppressed), blinking caret (ignored);
/// * a **settle detector**, and a **keyframe selector** producing full frames or labelled delta
///   atlases, composed by Core Image on the GPU and JPEG-encoded by the hardware encoder on a
///   background queue.
///
/// Threading: the engine is a plain class guarded by an internal lock rather than an actor. The
/// hot path must run synchronously while SCK hands us the buffer, an actor hop per frame would add
/// a task and latency for nothing, and the lock is uncontended in practice (push on the capture
/// queue; `noteAction`/`requestKeyframe`/`tick` occasionally from elsewhere). Keyframe reads go
/// through `store`, which never waits on the engine.
public final class VisionEngine: @unchecked Sendable {
    public let config: VisionConfig
    /// Encoded keyframes; safe to read from any thread.
    public let store: KeyframeStore
    /// Called on the encoder queue whenever a keyframe has been encoded.
    public var onKeyframe: (@Sendable (Keyframe) -> Void)? {
        get { lock.withLock { _onKeyframe } }
        set { lock.withLock { _onKeyframe = newValue } }
    }

    private let lock = NSLock()
    private var _onKeyframe: (@Sendable (Keyframe) -> Void)?
    private var displays: [DisplayState] = []
    private var recorders: [DisplayID: ClipRecorder] = [:]
    private var active = false
    private var t0: Double?
    private var nextID: UInt64 = 0
    private var queued: [VisionEvent] = []
    private let encodeQueue = DispatchQueue(label: "app.parachute.vision.encode", qos: .userInitiated)
    private let renderer: KeyframeRenderer

    public init(config: VisionConfig = VisionConfig(), encoder: JPEGEncoderKind = .videoToolbox) {
        self.config = config
        store = KeyframeStore(history: config.keyframeHistory)
        renderer = KeyframeRenderer(quality: config.jpegQuality, encoder: encoder)
    }

    public var isActive: Bool { lock.withLock { active } }

    /// End the capture session. Do not reuse IDs: the encoder may still finish older jobs.
    public func resetSession() {
        lock.withLock {
            active = false; displays = []; recorders = [:]; queued = []; t0 = nil
            store.discard(through: nextID)
        }
    }

    /// Start/stop a session. Activation schedules a full keyframe per display (taken at the next
    /// frame or tick) and resets the timeline clock (`+0.00s`).
    public func setActive(_ on: Bool) {
        lock.withLock {
            if on && !active {
                t0 = nil
                for d in displays { d.want = (.start, true) }
            }
            active = on
        }
    }

    /// Hot path: analyse one frame in place and return events (usually none). `dirty` are SCK
    /// dirty rects in pixels of this buffer; empty means unknown (the whole frame is checked).
    public func push(_ pixelBuffer: CVPixelBuffer, display: DisplayID, time: Double, dirty: [CGRect]) -> [VisionEvent] {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        else { return [] }
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        guard w >= 2, h >= 2 else { return [] }
        lock.lock(); defer { lock.unlock() }
        var out = queued
        queued.removeAll()
        let state: DisplayState
        if let i = displays.firstIndex(where: { $0.id == display }), displays[i].matches(width: w, height: h) {
            state = displays[i]
        } else {
            if !config.encodeSynchronously {
                let renderer = renderer, maxSide = config.maxImageSide
                encodeQueue.async { renderer.warmUp(width: w, height: h, maxSide: maxSide) }
            }
            state = DisplayState(id: display, width: w, height: h, config: config)
            if active || config.keyframesWhenIdle { state.want = (.start, true) }
            if let i = displays.firstIndex(where: { $0.id == display }) { displays[i] = state } else { displays.append(state) }
            recorders[display] = config.ringSeconds > 0
                ? ClipRecorder(sourceWidth: w, sourceHeight: h, maxSide: config.ringMaxSide, fps: config.ringFPS,
                               bitrate: config.ringBitrate, seconds: config.ringSeconds)
                : nil
        }
        if t0 == nil { t0 = time }
        state.push(pixelBuffer, time: time, dirty: dirty, ctx: context(), out: &out)
        recorders[display]?.offer(pixelBuffer, time: time)
        return out
    }

    /// Regions of a display that change continuously (video, animation), in pixels of its frames,
    /// with the frame size.
    public func liveRegions(display: DisplayID) -> (rects: [CGRect], size: CGSize)? {
        lock.lock(); defer { lock.unlock() }
        guard let d = displays.first(where: { $0.id == display }) else { return nil }
        return (d.liveRects(), CGSize(width: d.grid.width, height: d.grid.height))
    }

    /// The last `lastSeconds` of a display (from the preceding keyframe) as a fragmented MP4,
    /// muxed in memory. Requires `config.ringSeconds > 0`.
    public func exportClip(display: DisplayID, lastSeconds: Double) async throws -> Data {
        guard let rec = lock.withLock({ recorders[display] }) else { throw ClipRecorder.ExportError.empty }
        return try await rec.exportClip(lastSeconds: lastSeconds)
    }

    /// The display's ring recorder, if enabled (size/duration diagnostics).
    public func recorder(display: DisplayID) -> ClipRecorder? {
        lock.withLock { recorders[display] }
    }

    /// Advance timers without a frame (SCK sends nothing while the screen is static). Call every
    /// ~30 ms while waiting for `.settled`, or at least every `settle` interval during a session.
    public func tick(time: Double = HostClock.now()) -> [VisionEvent] {
        lock.lock(); defer { lock.unlock() }
        var out = queued
        queued.removeAll()
        if t0 == nil { t0 = time }
        let ctx = context()
        for d in displays {
            d.evaluate(ctx: ctx, now: max(time, d.lastTime), out: &out)
            d.differ.endFrame()
        }
        return out
    }

    /// An agent action just happened (all displays if nil). When the UI has reacted and gone
    /// quiet, `.settled` is emitted with a keyframe of what changed; if nothing changes within
    /// `actionTimeout`, `.settled` is emitted alone.
    public func noteAction(display: DisplayID?, time: Double, target: CGRect? = nil) {
        lock.withLock {
            for d in displays where display == nil || d.id == display { d.noteAction(time: time, target: target) }
        }
    }

    public func observation(display: DisplayID) -> ObservedFrame? {
        lock.withLock {
            guard let d = displays.first(where: { $0.id == display }), let pb = d.latest else { return nil }
            return ObservedFrame(buffer: pb, tiles: d.tileSnapshot, time: d.lastTime)
        }
    }

    public func lastChange(display: DisplayID, pixels: CGRect) -> Double? {
        lock.withLock { displays.first(where: { $0.id == display })?.lastChange(in: pixels) }
    }

    /// Take a keyframe now from the latest frame (e.g. the model called `look()`). With
    /// `full: false` a delta atlas is produced when possible; returns nil if the display is unknown,
    /// or nothing changed since the last keyframe and `full` is false. The `.keyframe` event comes
    /// with the next `push`/`tick`.
    @discardableResult
    public func requestKeyframe(display: DisplayID, full: Bool) -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        guard let d = displays.first(where: { $0.id == display }) else { return nil }
        let id = d.makeKeyframe(ctx: context(), now: d.lastTime, reason: .requested, forceFull: full, analysis: nil, out: &queued)
        d.differ.endFrame()
        return id
    }

    /// Forget a display (unplugged); releases its retained frame.
    public func removeDisplay(_ display: DisplayID) {
        lock.withLock {
            displays.removeAll { $0.id == display }
            recorders[display] = nil
        }
    }

    /// An encoded keyframe by id (nil while still encoding; see `waitForKeyframe`).
    public func keyframe(id: UInt64) -> Keyframe? { store.keyframe(id: id) }

    /// Block until keyframe `id` is encoded (typically 2–3 ms after its event) or `timeout`.
    public func waitForKeyframe(id: UInt64, timeout: Double = 1) -> Keyframe? { store.wait(id: id, timeout: timeout) }

    public func latestFull(display: DisplayID) -> Keyframe? { store.latestFull(display: display) }

    /// The most recent keyframe (full or delta) of a display.
    public func latest(display: DisplayID) -> Keyframe? { store.latest(display: display) }

    /// Encoded keyframes of `display` after `after`, oldest first; nil when the history no longer
    /// reaches back to `after` (some changes would be missing).
    public func keyframes(after: UInt64, display: DisplayID) -> [Keyframe]? {
        if let oldest = store.oldestID, oldest > after, store.keyframe(id: after) == nil { return nil }
        return store.since(after).filter { $0.display == display }
    }

    // MARK: Internals

    private func context() -> EngineContext {
        EngineContext(config: config, active: active, t0: t0 ?? 0,
                      nextID: { [unowned self] in nextID += 1; return nextID },
                      submit: { [unowned self] in submit($0) })
    }

    private func submit(_ p: PendingKeyframe) {
        let renderer = renderer, store = store, cb = _onKeyframe
        let work = { @Sendable in
            let start = HostClock.now()
            var kf = p.meta
            kf.jpeg = renderer.render(p.job)
            kf.encodeDuration = HostClock.now() - start
            if store.insert(kf) { cb?(kf) }
        }
        if config.encodeSynchronously {
            encodeQueue.sync(execute: work)
        } else {
            encodeQueue.async(execute: work)
        }
    }
}

extension KeyframeRenderer: @unchecked Sendable {}
