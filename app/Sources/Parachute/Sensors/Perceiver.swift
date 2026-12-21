import CoreGraphics
import Foundation
import ImageIO
import ParachuteD1
import ParachuteKit
import ParachuteVision
import UniformTypeIdentifiers

/// d1's reading of one keyframe (a full frame or an image of only the changed regions).
struct ScreenRead: Sendable {
    var modal: Double
    var loading: Double
    var error: Double
    /// The step's postcondition this keyframe was checked against, and P(met).
    var expectation: String?
    var expectMet: Double?
    var ms: Double

    /// Compact text for the model, e.g. `dialog open · expect "Save sheet" met (0.94)`.
    var summary: String {
        var parts: [String] = []
        if modal >= 0.6 { parts.append("dialog/menu open") }
        if loading >= 0.6 { parts.append("loading") }
        if error >= 0.6 { parts.append("error shown") }
        if let expectation, let p = expectMet {
            parts.append("expect \"\(expectation.prefix(60))\" " + (p >= 0.5 ? "met" : "NOT met") + String(format: " (%.2f)", p))
        }
        return parts.isEmpty ? "nothing notable" : parts.joined(separator: " · ")
    }
}

/// The local decision stage between the screen recording and the LLM: every keyframe the vision
/// pipeline emits — only when the screen changed — is read by d1 in the background (≈0.35 s at
/// ≤768 px): dialog open, loading, error shown, and whether the running step's `expect` came true.
/// The engine attaches these readings to what it sends the LLM, and stops a batch early when a
/// step's expectation fails.
actor Perceiver {
    private var client: any DecisionClient
    private var available = false
    private var reads: [UInt64: ScreenRead] = [:]
    private var queued: [UInt64] = []
    private struct Job {
        let frame: Keyframe
        let expectation: String?
        let submitted: Double
    }
    private var frames: [UInt64: Job] = [:]
    private var worker: Task<Void, Never>?
    private var expectation: (text: String, since: Double)?
    private var recent: [(time: Double, frame: UInt64, display: DisplayID, summary: String)] = []

    func events(display: DisplayID, since: Double, excluding: Set<UInt64>) -> [String] {
        let start = max(since, HostClock.now() - 5)
        return recent.filter { $0.display == display && $0.time > start && !excluding.contains($0.frame) }
            .suffix(3).map { "earlier f\($0.frame): \($0.summary)" }
    }

    static let maxSide = 768

    func setClient(_ client: any DecisionClient) { self.client = client }

    init(client: any DecisionClient) {
        self.client = client
    }

    func setAvailable(_ on: Bool) { available = on }

    /// d1 only reads while the agent works; just talking or browsing costs no GPU.
    private var working = false
    private var speechActive = false
    func setSpeechActive(_ active: Bool) {
        speechActive = active
        if active {
            let drop = queued.filter { frames[$0]?.expectation == nil }
            queued.removeAll { drop.contains($0) }
            for id in drop { frames[id] = nil }
        }
    }
    func setWorking(_ on: Bool) { working = on }

    /// The postcondition of the step being executed; checked on keyframes taken from `since` on.
    func setExpectation(_ text: String?, since: Double) {
        expectation = text.map { ($0, since) }
    }

    func reset() {
        reads = [:]; queued = []; frames = [:]; expectation = nil; recent = []; speechActive = false
    }

    /// A keyframe was encoded. Heartbeats (taken while idle) are skipped.
    func submit(_ kf: Keyframe) {
        guard available, working, kf.reason != .heartbeat else { return }
        let exp = expectation.flatMap { kf.time >= $0.since ? $0.text : nil }
        guard !speechActive || exp != nil else { return }
        // Preserve pending postconditions. Older advisory work for this display is obsolete.
        let obsolete = queued.filter { frames[$0]?.frame.display == kf.display && frames[$0]?.expectation == nil }
        for id in obsolete { frames[id] = nil }
        queued.removeAll { obsolete.contains($0) }
        frames[kf.id] = Job(frame: kf, expectation: exp, submitted: HostClock.now())
        queued.append(kf.id)
        // Keep the backlog short: the newest changes matter most.
        while queued.count > 3 {
            let index = queued.firstIndex { frames[$0]?.expectation == nil } ?? 0
            let drop = queued.remove(at: index)
            frames[drop] = nil
        }
        if worker == nil { worker = Task { await self.drain() } }
    }

    /// d1's reading of keyframe `id`, waiting up to `timeout` if it is queued or running.
    func read(_ id: UInt64, timeout: Double) async -> ScreenRead? {
        let deadline = HostClock.now() + timeout
        while true {
            if let r = reads[id] { return r }
            guard !Task.isCancelled, frames[id] != nil, HostClock.now() < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    private func drain() async {
        // Newest first: the latest change is what decisions need.
        while !queued.isEmpty {
            let index = queued.lastIndex { frames[$0]?.expectation != nil } ?? queued.count - 1
            let id = queued.remove(at: index)
            guard let job = frames[id] else { continue }
            let queueMs = Int((HostClock.now() - job.submitted) * 1000)
            if let r = await readFrame(job.frame, expectation: job.expectation), frames[id] != nil {
                AppLog.write("screen check: f\(id) queued \(queueMs) ms, infer \(Int(r.ms)) ms, required=\(job.expectation != nil)")
                reads[id] = r
                if r.modal >= 0.6 || r.error >= 0.6 {
                    recent.append((HostClock.now(), id, job.frame.display, r.summary))
                    if recent.count > 8 { recent.removeFirst() }
                }
                if reads.count > 128, let oldest = reads.keys.min() { reads[oldest] = nil }
            }
            frames[id] = nil
        }
        worker = nil
    }

    private func readFrame(_ kf: Keyframe, expectation: String?) async -> ScreenRead? {
        guard let jpeg = Self.downscale(kf.jpeg, maxSide: Self.maxSide) else { return nil }
        let start = HostClock.now()
        guard let a = try? await client.ask(state: nil, images: [jpeg], questions: D1Questions.keyframe(expect: expectation.map(Self.question))) else {
            return nil
        }
        return ScreenRead(modal: a.probability("modal_open") ?? 0, loading: a.probability("loading") ?? 0,
                          error: a.probability("error_visible") ?? 0, expectation: expectation,
                          expectMet: expectation == nil ? nil : a.probability("expectation_met"),
                          ms: (HostClock.now() - start) * 1000)
    }

    /// "new empty tab" → "Does the screen show this: new empty tab?"
    private static func question(_ expect: String) -> String {
        expect.hasSuffix("?") ? expect : "Does the screen show this: \(expect)?"
    }

    static func downscale(_ jpeg: Data, maxSide: Int) -> Data? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0, h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        if max(w, h) <= maxSide { return jpeg }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxSide,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return out as Data
    }
}
