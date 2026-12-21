import Foundation
import ParachuteKit

/// Encoded keyframes, readable from any thread (lock held only briefly).
public final class KeyframeStore: @unchecked Sendable {
    private let cond = NSCondition()
    private var frames: [Keyframe] = []
    private var latestFullByDisplay: [DisplayID: Keyframe] = [:]
    private var latestByDisplay: [DisplayID: Keyframe] = [:]
    private let history: Int
    private var discardedThrough: UInt64 = 0

    init(history: Int) {
        self.history = max(1, history)
    }

    func discard(through id: UInt64) {
        cond.lock(); defer { cond.unlock() }
        discardedThrough = id
        frames.removeAll(); latestFullByDisplay = [:]; latestByDisplay = [:]
        cond.broadcast()
    }

    func insert(_ kf: Keyframe) -> Bool {
        cond.lock(); defer { cond.unlock() }
        guard kf.id > discardedThrough else { return false }
        if kf.full { latestFullByDisplay[kf.display] = kf }
        latestByDisplay[kf.display] = kf
        let pos = (frames.lastIndex { $0.id < kf.id }).map { $0 + 1 } ?? 0
        frames.insert(kf, at: pos)
        if frames.count > history { frames.removeFirst(frames.count - history) }
        cond.broadcast()
        return true
    }

    /// A keyframe by id, if encoded and still in the history.
    public func keyframe(id: UInt64) -> Keyframe? {
        cond.lock(); defer { cond.unlock() }
        return frames.last { $0.id == id }
    }

    /// Block until keyframe `id` is encoded (a few ms after its `.keyframe` event) or `timeout`.
    public func wait(id: UInt64, timeout: Double) -> Keyframe? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        cond.lock(); defer { cond.unlock() }
        while true {
            if id <= discardedThrough { return nil }
            if let f = frames.last(where: { $0.id == id }) { return f }
            if !cond.wait(until: deadline) { return frames.last { $0.id == id } }
        }
    }

    /// The most recent full keyframe of a display (never evicted by the history limit).
    public func latestFull(display: DisplayID) -> Keyframe? {
        cond.lock(); defer { cond.unlock() }
        return latestFullByDisplay[display]
    }

    /// The most recent keyframe (full or delta) of a display.
    public func latest(display: DisplayID) -> Keyframe? {
        cond.lock(); defer { cond.unlock() }
        return latestByDisplay[display]
    }

    /// Id of the oldest keyframe still in the history.
    public var oldestID: UInt64? {
        cond.lock(); defer { cond.unlock() }
        return frames.first?.id
    }

    /// Keyframes in the history with id > `after`, oldest first.
    public func since(_ after: UInt64) -> [Keyframe] {
        cond.lock(); defer { cond.unlock() }
        return frames.filter { $0.id > after }
    }
}
