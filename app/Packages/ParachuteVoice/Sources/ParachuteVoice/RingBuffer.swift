import Foundation
import Synchronization

/// Single-producer single-consumer float ring buffer. The producer is the real-time audio thread (no locks, no
/// allocation); the consumer is the processing queue. Overflow drops the newest samples.
final class SPSCRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)
    let dropped = Atomic<Int>(0)

    init(capacityPowerOfTwo: Int = 1 << 17) {
        precondition(capacityPowerOfTwo > 0 && capacityPowerOfTwo & (capacityPowerOfTwo - 1) == 0)
        capacity = capacityPowerOfTwo
        mask = capacityPowerOfTwo - 1
        storage = .allocate(capacity: capacityPowerOfTwo)
        storage.initialize(repeating: 0, count: capacityPowerOfTwo)
    }

    deinit { storage.deallocate() }

    /// Real-time safe.
    func write(_ src: UnsafePointer<Float>, count: Int) {
        let w = writeIndex.load(ordering: .relaxed)
        let r = readIndex.load(ordering: .acquiring)
        let free = capacity - (w - r)
        let n = min(count, free)
        if n < count { dropped.add(count - n, ordering: .relaxed) }
        for i in 0..<n { storage[(w + i) & mask] = src[i] }
        writeIndex.store(w + n, ordering: .releasing)
    }

    /// Appends everything available to `out`.
    func drain(into out: inout [Float]) {
        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
        let n = w - r
        guard n > 0 else { return }
        out.reserveCapacity(out.count + n)
        for i in 0..<n { out.append(storage[(r + i) & mask]) }
        readIndex.store(r + n, ordering: .releasing)
    }

    func reset() {
        readIndex.store(writeIndex.load(ordering: .acquiring), ordering: .releasing)
    }
}
