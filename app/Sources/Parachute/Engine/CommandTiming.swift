import Foundation
import ParachuteKit

/// One monotonic timeline inherited by the host and executor. No utterances, labels or IDs.
@MainActor final class CommandTiming {
    @TaskLocal static var current: CommandTiming?
    let origin: Double, final: Double, release: Double?
    let source: String
    var route = "model", fallback = "none", outcome = "unknown"
    var planned: Double?, dispatched: Double?, reaction: Double?, verified: Double?

    init(speechEnd: UInt64? = nil, release: UInt64? = nil, final: UInt64? = nil) {
        self.final = final.map { Double($0) / 1e9 } ?? HostClock.now()
        self.release = release.map { Double($0) / 1e9 }
        let estimate = speechEnd.map { Double($0) / 1e9 } ?? self.final
        self.origin = min(estimate, self.release ?? self.final)
        source = release != nil ? "hold" : speechEnd == nil ? "text" : "voice"
    }

    func markDispatch() { if dispatched == nil { dispatched = HostClock.now() } }
    func confirm() { verified = HostClock.now(); outcome = "verified" }

    func summary() -> String {
        func ms(_ time: Double?) -> String {
            guard let time else { return "-" }
            return String(Int(((time - origin) * 1000).rounded()))
        }
        let status = Task.isCancelled ? "cancelled" : outcome
        return "latency: source=\(source) route=\(route) outcome=\(status) fallback=\(fallback) release=\(ms(release)) final=\(ms(final)) plan=\(ms(planned)) dispatch=\(ms(dispatched)) reaction=\(ms(reaction)) verified=\(ms(verified)) end=\(ms(HostClock.now())) ms"
    }
}
