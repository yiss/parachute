import CoreGraphics
import CoreVideo
import Foundation
import ParachuteKit
import ParachuteVision

/// Owns the vision pipeline: receives every captured frame on the capture queue, ticks the settle
/// detector while a session is active, and exposes what the engine needs (fresh keyframes, settle
/// waits, "changed since?").
final class VisionHub: @unchecked Sendable {
    let engine: VisionEngine
    private let lock = NSLock()
    private var lastChange: [DisplayID: Double] = [:]
    private var lastSettled: [DisplayID: Double] = [:]
    private var displayFrames: [DisplayID: CGRect] = [:]
    private var timer: DispatchSourceTimer?
    private let tickQueue = DispatchQueue(label: "app.parachute.vision.tick", qos: .userInteractive)
    private var loggedDirty = false
    /// Called (on a background queue) for every encoded keyframe — full frames and images of only
    /// the changed regions — with the display's frame in global points.
    var onKeyframe: (@Sendable (Keyframe, CGRect) -> Void)?

    init() {
        var config = VisionConfig()
        // The H.264 ring buffer (for d1 video clips) stays off until something reads it: it
        // encoded every display continuously.
        config.ringSeconds = 0
        engine = VisionEngine(config: config)
        engine.onKeyframe = { [weak self] kf in
            guard let self else { return }
            let frame = self.lock.withLock { self.displayFrames[kf.display] } ?? .zero
            self.onKeyframe?(kf, frame)
        }
    }

    /// Capture queue, synchronously while SCK hands over the buffer.
    func push(_ pb: CVPixelBuffer, display: DisplayID, time: Double, dirty: [CGRect], displayFrame: CGRect) {
        let width = Double(CVPixelBufferGetWidth(pb)), height = Double(CVPixelBufferGetHeight(pb))
        var rects = dirty
        // SCK documents dirty rects in pixels; if they come in display pixels rather than the
        // (logical-size) output buffer's, scale them down.
        if let maxX = rects.map(\.maxX).max(), let maxY = rects.map(\.maxY).max(), maxX > width + 2 || maxY > height + 2 {
            let sx = width / max(maxX, displayFrame.width * 2), sy = height / max(maxY, displayFrame.height * 2)
            let s = min(sx, sy)
            rects = rects.map { CGRect(x: $0.minX * s, y: $0.minY * s, width: $0.width * s, height: $0.height * s) }
            if !loggedDirty { loggedDirty = true; AppLog.write("vision: dirty rects scaled by \(s) (buffer \(width)x\(height))") }
        }
        lock.withLock { displayFrames[display] = displayFrame }
        record(engine.push(pb, display: display, time: time, dirty: rects))
    }

    private func record(_ events: [VisionEvent]) {
        guard !events.isEmpty else { return }
        lock.withLock {
            for e in events {
                switch e {
                case let .changed(d, t, _, _), let .scrolled(d, t, _, _), let .appeared(d, t, _):
                    lastChange[d] = max(lastChange[d] ?? 0, t)
                case let .settled(d, t):
                    lastSettled[d] = t
                default:
                    break
                }
            }
        }
    }

    func setActive(_ active: Bool) {
        engine.setActive(active)
        if active, timer == nil {
            let t = DispatchSource.makeTimerSource(queue: tickQueue)
            t.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(5))
            t.setEventHandler { [weak self] in
                guard let self else { return }
                self.record(self.engine.tick(time: HostClock.now()))
            }
            t.resume()
            timer = t
        } else if !active {
            timer?.cancel()
            timer = nil
        }
    }

    func noteAction(display: DisplayID?) {
        engine.noteAction(display: display, time: HostClock.now())
    }

    /// Has the display changed since `time` (host seconds)?
    func changed(display: DisplayID, since time: Double) -> Bool {
        lock.withLock { (lastChange[display] ?? 0) > time }
    }

    /// Whether the screen has settled after `since` (any display when `display` is nil).
    func isSettled(display: DisplayID?, since: Double) -> Bool {
        lock.withLock {
            if let display { return (lastSettled[display] ?? 0) >= since }
            return lastSettled.values.contains { $0 >= since }
        }
    }

    /// Keyframes of `display` after keyframe `after`, oldest first, ending with one that reflects
    /// the screen now (a fresh image of the regions changed since the last keyframe, if any).
    /// nil when the history no longer covers everything since `after`.
    func changes(after: UInt64, display: DisplayID) async -> [Keyframe]? {
        if let id = engine.requestKeyframe(display: display, full: false) {
            let engine = engine
            _ = await Task.detached(priority: .userInitiated) { engine.waitForKeyframe(id: id, timeout: 0.25) }.value
        }
        return engine.keyframes(after: after, display: display)
    }

    /// A fresh full keyframe of `display`.
    func full(display: DisplayID) async -> Keyframe? {
        guard let id = engine.requestKeyframe(display: display, full: true) else { return engine.latestFull(display: display) }
        let engine = engine
        return await Task.detached(priority: .userInitiated) { engine.waitForKeyframe(id: id, timeout: 0.25) }.value
            ?? engine.latestFull(display: display)
    }

    /// Regions that change continuously (video, animation), in global points.
    func liveRegions(display: DisplayID) -> [CGRect] {
        guard let frame = displayFrame(display), let (rects, size) = engine.liveRegions(display: display),
              size.width > 0, size.height > 0 else { return [] }
        let sx = frame.width / size.width, sy = frame.height / size.height
        return rects.map { CGRect(x: frame.minX + $0.minX * sx, y: frame.minY + $0.minY * sy, width: $0.width * sx, height: $0.height * sy) }
    }

    func displayFrame(_ display: DisplayID) -> CGRect? {
        lock.withLock { displayFrames[display] }
    }
}
