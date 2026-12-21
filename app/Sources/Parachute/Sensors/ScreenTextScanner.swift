import CoreGraphics
import Foundation
import ParachuteKit
import ParachuteVision

/// Reads on-screen text where the accessibility tree has gaps and merges it into snapshots:
/// labels for unlabelled controls, `v` nodes for the rest. Reads run in the background, one per
/// window at a time. Raw tile versions determine freshness even when a caret or video is suppressed.
@MainActor
final class ScreenTextScanner {
    struct Scan {
        let task: Task<Void, Never>
        let started: Double
        let id: Int
    }

    private let visual: VisualNodes
    private let vision: VisionHub
    private let capture: () -> ScreenCapture?
    private var scan: Scan?
    private var scans = 0
    private var pending: (AXSnapshot, DisplayID)?
    private var version: TileSnapshot.Version?
    private var lines: [TextNode] = []
    private var coverage: [CGRect] = []
    private var lastElements: [UIElementInfo] = []
    private var located: [String: (String, TileSnapshot.Version)] = [:]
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
        lines = []; coverage = []; lastElements = []; version = nil; located = [:]
        key = ""
    }

    func cancel() {
        scan?.task.cancel()
        scan = nil
        pending = nil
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

    func rememberLocation(_ label: String, rect: CGRect, snapshot: AXSnapshot, display: DisplayID, version: TileSnapshot.Version) -> String {
        let window = Self.key(snapshot, display)
        let node = visual.located(label, frame: rect, window: window)
        located[node.id] = (window, version)
        return node.id
    }

    func isCurrent(_ id: String, snapshot: AXSnapshot, display: DisplayID) -> Bool {
        guard let frame = vision.displayFrame(display),
              let now = vision.engine.observation(display: display)?.tiles else { return false }
        return current(id, expected: Self.key(snapshot, display), frame: frame, now: now)
    }

    private func current(_ id: String, expected: String, frame: CGRect, now: TileSnapshot) -> Bool {
        guard let rect = visual.frame(id), frame.contains(rect) else { return false }
        let source: TileSnapshot.Version?
        if visual.isText(id) {
            guard key == expected else { return false }
            source = version
        } else {
            guard let location = located[id], location.0 == expected else { return false }
            source = location.1
        }
        return now.changes(since: source, in: rect.insetBy(dx: -6, dy: -6), displayFrame: frame, limit: 0).isEmpty
    }

    func freshText(snapshot: AXSnapshot, display: DisplayID) -> [String] {
        guard key == Self.key(snapshot, display), let frame = vision.displayFrame(display),
              let now = vision.engine.observation(display: display)?.tiles else { return [] }
        return lines.filter { now.changes(since: version, in: $0.frame.insetBy(dx: -6, dy: -6), displayFrame: frame, limit: 0).isEmpty }.map(\.text)
    }

    /// The snapshot with screen text merged in. Waits at most `wait` seconds (from the read's
    /// start) for a read in progress; otherwise uses what is known and lets the read finish.
    /// (A task group can't do this: it waits for every child, and awaiting a task's value ignores
    /// cancellation.)
    func merge(_ snap: AXSnapshot, display: DisplayID, wait: Double = 0.25) async -> AXSnapshot {
        let requested = HostClock.now()
        if let scan = start(snap, display: display) {
            let deadline = wait > 0.25 ? requested + wait : scan.started + wait
            while self.scan != nil, HostClock.now() < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        guard let frame = vision.displayFrame(display), let tiles = vision.engine.observation(display: display)?.tiles else { return snap }
        let expected = Self.key(snap, display)
        var found: [Int: String] = [:]
        if key == expected && lastElements == snap.elements {
            for (i, e) in snap.elements.enumerated() where e.label.isEmpty {
                if let l = labels[e.id], tiles.changes(since: version, in: e.frame, displayFrame: frame, limit: 0).isEmpty { found[i] = l }
            }
        }
        // Text read in another window never shows up in this one's graph.
        return visual.merge(into: snap, labels: found) { self.current($0.id, expected: expected, frame: frame, now: tiles) }
    }

    /// Starts reading `snap`'s window unless what was read is still current (same window, no
    /// screen change since) or a read for it is running. Returns the running read.
    @discardableResult
    func start(_ snap: AXSnapshot, display: DisplayID) -> Scan? {
        guard let capture = capture(), capture.running, !snap.windowFrame.isEmpty else { return nil }
        let key = Self.key(snap, display)
        if let scan {
            pending = (snap, display)
            return scan
        }
        guard let frame = vision.displayFrame(display), let source = vision.engine.observation(display: display) else { return nil }
        // Only elements that say what they are cover their area; empty buttons get read. Video
        // and animations aren't read either: their text is gone a moment later.
        let elements = snap.elements
        let covered = elements.filter { !$0.container && (!$0.label.isEmpty || !($0.value ?? "").isEmpty) }.map(\.frame)
            + vision.liveRegions(display: display)
        let window = snap.windowFrame.intersection(frame)
        guard !window.isEmpty else { return nil }
        let reusable = self.key == key && coverage == covered && version != nil
        let damage = source.tiles.changes(since: reusable ? version : nil, in: window, displayFrame: frame)
        if reusable && damage.isEmpty && lastElements == elements { return nil }
        let prior = reusable ? lines : []
        let started = HostClock.now()
        scans += 1
        let id = scans
        let task = Task { [weak self] in
            defer {
                if let self, self.scan?.id == id {
                    self.scan = nil
                    if let next = self.pending {
                        self.pending = nil
                        self.start(next.0, display: next.1)
                    }
                }
            }
            let read = Task.detached(priority: .userInitiated) { () -> Read? in
                let t = HostClock.now()
                let lines: [TextNode], regions: Int, partial: Bool
                if damage.isEmpty {
                    lines = prior; regions = 0; partial = false
                } else {
                    guard let image = ScreenCapture.image(from: source.buffer) else { return nil }
                    if let patches = RegionalOCR.plan(lines: prior, damage: damage, window: window),
                       let refreshed = RegionalOCR.refresh(image: image, frame: frame, lines: prior, patches: patches) {
                        lines = refreshed; regions = patches.count; partial = true
                    } else {
                        guard let grid = TextReader.ContentGrid(window: window, covered: covered, image: image, imageFrame: frame, tile: 32) else { return nil }
                        let gaps = grid.regions()
                        guard let full = TextReader.readChecked(image: image, imageFrame: frame, regions: gaps) else { return nil }
                        lines = full; regions = gaps.count; partial = false
                    }
                }
                guard !Task.isCancelled else { return nil }
                let fused = TextReader.fuse(elements: elements, text: lines)
                return Read(labels: fused.labels, extra: fused.extra, ms: (HostClock.now() - t) * 1000, regions: regions, lines: lines, partial: partial)
            }
            // Cancelling this read (a newer one replaced it) reaches the Vision work.
            let result = await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
            guard let self, !Task.isCancelled, self.scan?.id == id, let result,
                  self.vision.displayFrame(display) == frame else { return }
            // Keep the original revision: even a change during recognition invalidates that line
            // at merge and before execution. Unaffected results remain available immediately.
            self.lines = result.lines; self.version = source.tiles.version
            self.coverage = covered; self.lastElements = elements
            var labels: [String: String] = [:]
            for (i, l) in result.labels where elements.indices.contains(i) { labels[elements[i].id] = l }
            self.labels = labels
            self.key = key
            self.visual.replaceText(result.extra.map { ($0.text, $0.kind == .button, $0.frame) }, time: source.time, window: key)
            if result.regions > 0 {
                AppLog.write("screen text: \(result.regions) regions, \(result.extra.count) nodes, \(labels.count) labels, \(Int(result.ms)) ms · regional=\(result.partial)")
            }
        }
        scan = Scan(task: task, started: started, id: id)
        return scan
    }

    private struct Read: Sendable {
        var labels: [Int: String]
        var extra: [TextNode]
        var ms: Double
        var regions: Int
        var lines: [TextNode]
        var partial: Bool
    }

    private static func key(_ snap: AXSnapshot, _ display: DisplayID) -> String {
        let f = snap.windowFrame
        return "\(display)|\(snap.pid)|\(snap.windowID ?? "")|\(snap.windowTitle)|\(snap.url ?? "")|\(f)"
    }
}
