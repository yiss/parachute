import Foundation
import ParachuteCore
import ParachuteKit

/// Per-run timing and token accounting, written to the app log (`engine: ⏱ …` lines). With
/// `PARACHUTE_TRACE=<dir>`, every request body is also saved there verbatim (for offline replay).
struct RunTrace {
    private let start = ContinuousClock.now
    private let log: (String) -> Void
    private let id: String
    private let includeContent: Bool
    private var prompt = 0, hit = 0, miss = 0, completion = 0
    private var modelMs = 0.0, actMs = 0.0, lookMs = 0.0, perceiveMs = 0.0
    /// USD per 1M tokens (cache hit, cache miss, output), when known for the model: the log then
    /// estimates each run's cost.
    private let prices: (hit: Double, miss: Double, output: Double)?

    static let traceDir: URL? = ProcessInfo.processInfo.environment["PARACHUTE_TRACE"].map { URL(fileURLWithPath: $0) }

    init(text: String, model: String, includeContent: Bool = false, log: @escaping (String) -> Void) {
        self.includeContent = includeContent
        self.log = log
        prices = Self.prices[model]
        id = String(Int(Date().timeIntervalSince1970))
        log("⏱ run \(id): " + (includeContent ? "\"\(text)\"" : "\(text.count) characters"))
    }

    @MainActor static func timed<T>(_ op: @MainActor () async -> T) async -> (T, Double) {
        let s = ContinuousClock.now
        let r = await op()
        return (r, ms(s.duration(to: .now)))
    }

    static func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    private func f(_ v: Double) -> String { String(Int(v.rounded())) }

    private func axDesc(_ ax: AXSnapshot?) -> String {
        guard let ax else { return "none" }
        return "\(ax.elements.count) el / \(Prompt.renderAX(ax).count) ch\(ax.truncated ? " (truncated)" : "")"
    }

    private func framesDesc(_ frames: [CapturedFrame], _ notes: [String]) -> String {
        guard !frames.isEmpty else { return "unchanged" }
        return zip(frames, notes + Array(repeating: "", count: max(0, frames.count - notes.count))).map { fr, note in
            let kind = fr.full ? "full" : "Δ\(fr.regions.count)"
            let extra = includeContent ? " [\(note)]" : ""
            return "f\(fr.keyframeID ?? 0) \(kind) \(Int(fr.imageSize.width))x\(Int(fr.imageSize.height)) \(fr.jpeg.count / 1024) KB" + extra
        }.joined(separator: ", ")
    }

    mutating func perception(axMs: Double, ax: AXSnapshot?, frameMs: Double, frames: [CapturedFrame], notes: [String]) {
        perceiveMs += max(axMs, frameMs)
        log("⏱   perceive: ax \(f(axMs)) ms (\(axDesc(ax))) · screen \(f(frameMs)) ms: \(framesDesc(frames, notes))")
    }

    mutating func turn(_ n: Int, _ t: AssistantTurn, requestBytes: Int, images: Int, serializationMs: Double) {
        let total = Self.ms(t.timings.total)
        modelMs += total
        let u = t.usage ?? Usage()
        prompt += u.promptTokens; hit += u.promptCacheHitTokens; miss += u.promptCacheMissTokens; completion += u.completionTokens
        let ft = t.timings.firstToken.map { f(Self.ms($0)) } ?? "-"
        let ftc = t.timings.firstToolCall.map { f(Self.ms($0)) } ?? "-"
        let hdr = t.timings.headers.map { f(Self.ms($0)) } ?? "-"
        log("⏱   turn \(n): \(t.toolCalls.map(\.name).joined(separator: ", ")) · headers \(hdr) / first token \(ft) / first tool \(ftc) / total \(f(total)) ms · prompt \(u.promptTokens) (hit \(u.promptCacheHitTokens), miss \(u.promptCacheMissTokens)) · out \(u.completionTokens) · body \(requestBytes / 1024) KB, \(images) img · serialize \(f(serializationMs)) ms · model \(t.reportedModel ?? "unknown")")
    }

    mutating func action(_ name: String, ms: Double, args: String) {
        actMs += ms
        log("⏱     \(name) \(f(ms)) ms" + (includeContent ? " \(args.prefix(140))" : ""))
    }

    mutating func look(settleMs: Double, axMs: Double, ax: AXSnapshot?, frameMs: Double, frames: [CapturedFrame], notes: [String]) {
        lookMs += settleMs + max(axMs, frameMs)
        log("⏱   look: settle \(f(settleMs)) ms · ax \(f(axMs)) ms (\(axDesc(ax))) · screen \(f(frameMs)) ms: \(framesDesc(frames, notes))")
    }

    func finish(turns: Int) {
        let total = Self.ms(start.duration(to: .now))
        let cost = prices.map { p in
            " · ≈$" + String(format: "%.5f", (Double(hit) * p.hit + Double(miss) * p.miss + Double(completion) * p.output) / 1e6)
        } ?? ""
        log("⏱ done \(id): \(f(total)) ms, \(turns) turns · perceive \(f(perceiveMs)) · model \(f(modelMs)) · act \(f(actMs)) · look \(f(lookMs)) ms · tokens in \(prompt) (hit \(hit), miss \(miss)) out \(completion)\(cost)")
    }

    /// List prices of models whose cost the log estimates.
    private static let prices: [String: (hit: Double, miss: Double, output: Double)] = [
        "deepseek-flash": (0.006, 0.30, 1.20),
    ]

    func dump(_ body: Data, turn: Int) {
        guard let dir = Self.traceDir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? body.write(to: dir.appendingPathComponent("\(id)-turn\(turn).json"))
    }
}
