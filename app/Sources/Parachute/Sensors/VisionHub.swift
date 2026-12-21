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
    private var events: [(display: DisplayID, time: Double, text: String)] = []
    private var scrolls: [(display: DisplayID, time: Double, pixels: CGRect, dy: Double)] = []
    private var lastPrefetch: [DisplayID: Double] = [:]
    var onDirty: (@Sendable (DisplayID) -> Void)?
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
            guard let frame = self.lock.withLock({ self.displayFrames[kf.display] }) else { return }
            self.onKeyframe?(kf, frame)
        }
    }

    /// Capture queue, synchronously while SCK hands over the buffer.
    func push(_ pb: CVPixelBuffer, display: DisplayID, time: Double, dirty: [CGRect], displayFrame: CGRect) {
        guard engine.isActive else { return }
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
        let first = lock.withLock { () -> Bool in
            let changed = displayFrames[display] != displayFrame
            displayFrames[display] = displayFrame
            return changed
        }
        if first { engine.removeDisplay(display) }
        let updates = engine.push(pb, display: display, time: time, dirty: rects)
        record(updates)
        if first { onDirty?(display) }
    }

    private func record(_ events: [VisionEvent]) {
        guard !events.isEmpty else { return }
        var refresh: Set<DisplayID> = []
        lock.withLock {
            for e in events {
                switch e {
                case let .changed(d, t, _, _), let .scrolled(d, t, _, _), let .appeared(d, t, _):
                    lastChange[d] = max(lastChange[d] ?? 0, t)
                    if t - (lastPrefetch[d] ?? 0) > 0.5 { refresh.insert(d); lastPrefetch[d] = t }
                    switch e {
                    case .scrolled(_, _, let region, let dy):
                        scrolls.append((d, t, region, dy))
                        if scrolls.count > 16 { scrolls.removeFirst(scrolls.count - 16) }
                        if self.events.last?.display != d || self.events.last?.text != "scroll dy=\(Int(dy))" {
                            self.events.append((d, t, "scroll dy=\(Int(dy))"))
                        }
                    case .appeared(_, _, let r): self.events.append((d, t, "region appeared at \(Int(r.minX)),\(Int(r.minY)) (source pixels)"))
                    default: break
                    }
                case let .settled(d, t):
                    lastSettled[d] = t
                    refresh.insert(d)
                default:
                    break
                }
            }
            if self.events.count > 16 { self.events.removeFirst(self.events.count - 16) }
        }
        for display in refresh { onDirty?(display) }
    }

    func recentEvents(display: DisplayID, since: Double) -> [String] {
        let start = max(since, HostClock.now() - 5)
        return lock.withLock { events.filter { $0.display == display && $0.time > start }.suffix(4).map(\.text) }
    }

    func scrollTime(display: DisplayID, near point: CGPoint, dy: Double, since: Double) -> Double? {
        guard let target = pixels(CGRect(x: point.x - 8, y: point.y - 8, width: 16, height: 16), display: display) else { return nil }
        return lock.withLock {
            scrolls.first { $0.display == display && $0.time >= since && $0.dy * dy > 0 && $0.pixels.intersects(target) }?.time
        }
    }

    func pixels(_ region: CGRect, display: DisplayID) -> CGRect? {
        guard let frame = displayFrame(display), !frame.isEmpty, let size = engine.observation(display: display)?.tiles.size else { return nil }
        return region.offsetBy(dx: -frame.minX, dy: -frame.minY)
            .applying(CGAffineTransform(scaleX: size.width / frame.width, y: size.height / frame.height))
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
            lock.withLock {
                displayFrames = [:]; lastPrefetch = [:]; lastChange = [:]; lastSettled = [:]; events = []; scrolls = []
            }
            engine.resetSession()
        }
    }

    func noteAction(display: DisplayID, time: Double, target: CGRect?) {
        engine.noteAction(display: display, time: time, target: target.flatMap { pixels($0, display: display) })
    }

    /// Has the display changed since `time` (host seconds)?
    func changed(display: DisplayID, since time: Double) -> Bool {
        lock.withLock { (lastChange[display] ?? 0) > time }
    }

    func changed(display: DisplayID, in region: CGRect, since time: Double) -> Bool {
        guard !region.isEmpty, let pixels = pixels(region, display: display),
              let last = engine.lastChange(display: display, pixels: pixels) else { return true }
        return last > time
    }

    func isSettled(display: DisplayID, since: Double) -> Bool {
        lock.withLock { (lastSettled[display] ?? 0) >= max(since, lastChange[display] ?? 0) }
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
