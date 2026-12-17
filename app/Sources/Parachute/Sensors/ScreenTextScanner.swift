import CoreGraphics
import Foundation
import ParachuteKit

/// Reads on-screen text where the accessibility tree has gaps and merges it into snapshots:
/// labels for unlabelled controls, `v` nodes for the rest. Reads run in the background, one per
/// window at a time; they are repeated after the screen changes (at once after an action, at most
/// every 3 s otherwise) and never cover video or animations.
@MainActor
final class ScreenTextScanner {
    struct Scan {
        let task: Task<Void, Never>
        let key: String
        let started: Double
        let id: Int
    }

    private let visual: VisualNodes
    private let vision: VisionHub
    private let capture: () -> ScreenCapture?
    private var scan: Scan?
    private var scans = 0
    private var finished = 0
    /// Labels found for unlabelled elements (element id → text), and the window they were read in.
    private var labels: [String: String] = [:]
    private var key = ""

    init(visual: VisualNodes, vision: VisionHub, capture: @escaping () -> ScreenCapture?) {
        self.visual = visual
        self.vision = vision
        self.capture = capture
    }

    func reset() {
        cancel()
        labels = [:]
        key = ""
    }

    func cancel() {
        scan?.task.cancel()
        scan = nil
    }

    /// Vision loads its text model on first use (~150 ms): pay that when a session starts.
    nonisolated static func warmUp() {
        Task.detached(priority: .utility) {
            let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            guard let image = ctx?.makeImage() else { return }
            let all = CGRect(x: 0, y: 0, width: 64, height: 32)
            _ = TextReader.read(image: image, imageFrame: all, regions: [all])
        }
    }

    /// Whether the text read last is older than the last change on `display`.
    func isStale(display: DisplayID) -> Bool {
        vision.changed(display: display, since: visual.textTime)
    }

    /// The snapshot with screen text merged in. Waits at most `wait` seconds (from the read's
    /// start) for a read in progress; otherwise uses what is known and lets the read finish.
    /// (A task group can't do this: it waits for every child, and awaiting a task's value ignores
    /// cancellation.)
    func merge(_ snap: AXSnapshot, display: DisplayID, lastAction: Double, wait: Double = 0.25) async -> AXSnapshot {
        if let scan = start(snap, display: display, lastAction: lastAction) {
            while finished != scan.id, HostClock.now() - scan.started < wait, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
        let current = key == Self.key(snap)
        var found: [Int: String] = [:]
        if current {
            for (i, e) in snap.elements.enumerated() where e.label.isEmpty {
                if let l = labels[e.id] { found[i] = l }
            }
        }
        // Text read in another window never shows up in this one's graph.
        return visual.merge(into: snap, labels: found, includeText: current)
    }

    /// Starts reading `snap`'s window unless what was read is still current (same window, no
    /// screen change since) or a read for it is running. Returns the running read.
    @discardableResult
    func start(_ snap: AXSnapshot, display: DisplayID, lastAction: Double) -> Scan? {
        guard let capture = capture(), capture.running, !snap.windowFrame.isEmpty else { return nil }
        let key = Self.key(snap)
        if let scan, scan.key == key {
            // Screens that keep changing a little (counters, live pages): one read every 3 s
            // between actions; right after an action, at once.
            let fresh = !vision.changed(display: display, since: scan.started)
            if fresh || (scan.started > lastAction && HostClock.now() - scan.started < 3) { return scan }
        }
        if self.key == key, visual.textTime > 0, !isStale(display: display) { return nil }
        scan?.task.cancel()
        // Only elements that say what they are cover their area; empty buttons get read. Video
        // and animations aren't read either: their text is gone a moment later.
        let elements = snap.elements
        let covered = elements.filter { !$0.container && (!$0.label.isEmpty || !($0.value ?? "").isEmpty) }.map(\.frame)
            + vision.liveRegions(display: display)
        let window = snap.windowFrame
        let started = HostClock.now()
        scans += 1
        let id = scans
        let task = Task { [weak self] in
            defer { self?.finished = id }
            let read = Task.detached(priority: .userInitiated) { () -> Read? in
                guard let (image, frame, _) = capture.image(display: display) else { return nil }
                let t = HostClock.now()
                let regions = TextReader.uncoveredRegions(window: window.intersection(frame), covered: covered, image: image, imageFrame: frame)
                guard !Task.isCancelled else { return nil }
                let lines = regions.isEmpty ? [] : TextReader.read(image: image, imageFrame: frame, regions: regions)
                let fused = TextReader.fuse(elements: elements, text: lines)
                return Read(labels: fused.labels, extra: fused.extra, ms: (HostClock.now() - t) * 1000, regions: regions.count)
            }
            // Cancelling this read (a newer one replaced it) reaches the Vision work.
            let result = await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
            guard let self, !Task.isCancelled, let result else { return }
            var labels: [String: String] = [:]
            for (i, l) in result.labels where elements.indices.contains(i) { labels[elements[i].id] = l }
            self.labels = labels
            self.key = key
            self.visual.replaceText(result.extra.map { ($0.text, $0.kind == .button, $0.frame) }, time: started)
            if result.regions > 0 {
                AppLog.write("screen text: \(result.regions) regions, \(result.extra.count) nodes, \(labels.count) labels, \(Int(result.ms)) ms")
            }
        }
        scan = Scan(task: task, key: key, started: started, id: id)
        return scan
    }

    private struct Read: Sendable {
        var labels: [Int: String]
        var extra: [TextNode]
        var ms: Double
        var regions: Int
    }

    private static func key(_ snap: AXSnapshot) -> String {
        let f = snap.windowFrame
        return "\(snap.pid)|\(snap.windowTitle)|\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),\(Int(f.height))"
    }
}
