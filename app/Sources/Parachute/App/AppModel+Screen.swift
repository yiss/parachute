import AppKit
import ParachuteD1
import ParachuteKit
import ParachuteVision

/// What the engine sees: screen capture, the UI graph (with text read from the screen), keyframes
/// and on-device readings.
extension AppModel {
    /// Screen capture runs only while a session is active (macOS shows its recording indicator
    /// exactly then).
    func startCapture() async {
        guard Permissions.screenRecording else {
            report("Turn on Screen & System Audio Recording for Parachute so it can see your screen")
            return
        }
        if capture == nil {
            let cap = ScreenCapture()
            let vision = vision
            cap.onFrame = { pb, display, time, dirty, frame in
                vision.push(pb, display: display, time: time, dirty: dirty, displayFrame: frame)
            }
            // Recording → only the changes → the checks (in the background) and the uploader.
            let perceiver = perceiver
            vision.onKeyframe = { [weak self] kf, frame in
                let captured = Self.captured(kf, displayFrame: frame)
                Task { await perceiver?.submit(kf) }
                Task { @MainActor in self?.engine.frameProduced(captured) }
            }
            cap.onError = { [weak self] error in
                Task { @MainActor in self?.report("Screen capture stopped: \(error.localizedDescription)") }
            }
            capture = cap
        }
        do {
            try await capture?.start()
            capture?.setActive(true)
            AppLog.write("capture: on")
        } catch {
            report("Screen capture failed: \(error.localizedDescription)")
        }
    }

    func focusedDisplay() -> DisplayID {
        WindowList.current().first(where: \.focused)?.display ?? CGMainDisplayID()
    }

    func windows() -> [WindowInfo] { WindowList.current() }

    // MARK: The UI graph

    func axSnapshot() async -> AXSnapshot? {
        // The background copy is only good if nothing happened since: no accessibility event (some
        // apps send few), no action of ours and no visible change; never reuse an empty map
        // (Chromium builds its tree lazily).
        if let p = prefetched, p.generation == watcher.generation, p.time > lastActionTime,
           !p.snapshot.elements.isEmpty, !vision.changed(display: focusedDisplay(), since: p.time) {
            return await withScreenText(p.snapshot)
        }
        let generation = watcher.generation, time = HostClock.now()
        var snap = await ax.snapshot()
        if snap?.elements.isEmpty == true {
            // A freshly enabled Chromium or Electron tree needs a moment.
            try? await Task.sleep(for: .milliseconds(120))
            snap = await ax.snapshot() ?? snap
        }
        if let snap { prefetched = (snap, generation, time) }
        guard let snap else { return nil }
        return await withScreenText(snap)
    }

    /// The snapshot with the text read from the screen where its tree has gaps.
    func withScreenText(_ snap: AXSnapshot, wait: Double = 0.25) async -> AXSnapshot {
        await screenText.merge(snap, display: focusedDisplay(), lastAction: lastActionTime, wait: wait)
    }

    /// Re-reads the accessibility map shortly after the UI changes, so a decision starts from a
    /// fresh map without walking the tree on the critical path.
    func schedulePrefetch() {
        guard sessionActive else { return }
        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled, self.sessionActive else { return }
            let generation = self.watcher.generation, time = HostClock.now()
            guard let snap = await self.ax.snapshot(), !Task.isCancelled else { return }
            self.prefetched = (snap, generation, time)
            self.screenText.start(snap, display: self.focusedDisplay(), lastAction: self.lastActionTime)
        }
    }

    func pageText(query: String?) async -> String { await ax.pageText(query: query) }

    func structuralChange(since: Double) -> String? {
        guard let s = watcher.lastStructural, s.time >= since else { return nil }
        return s.kind
    }

    /// Finds something on screen from a description with the checks model's grounding: a `v` id
    /// and its frame.
    func locate(_ what: String) async -> (id: String, frame: CGRect)? {
        guard let decider, decider.ready, decider.backend == .local, let f = await fullFrame(display: nil) else { return nil }
        guard let answers = try? await decider.client.ask(state: nil, images: [f.jpeg], questions: D1Questions.locate(what)),
              case let .box(box, _)? = answers["target"], let box else { return nil }
        let r = box.rect(in: f.displayFrame.size).offsetBy(dx: f.displayFrame.minX, dy: f.displayFrame.minY)
        let node = visual.located(what, frame: r)
        AppLog.write("locate: \(what) → \(node.id) \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)) found \(String(format: "%.2f", box.found))")
        return (node.id, r)
    }

    // MARK: Keyframes

    nonisolated static func captured(_ kf: Keyframe, displayFrame: CGRect) -> CapturedFrame {
        CapturedFrame(jpeg: kf.jpeg, imageSize: CGSize(width: kf.width, height: kf.height), display: kf.display,
                      displayFrame: displayFrame, isMain: kf.display == CGMainDisplayID(), time: kf.time, keyframeID: kf.id,
                      full: kf.full,
                      regions: kf.regions.map { FrameRegion(label: $0.label, src: $0.src, dst: $0.dst, note: $0.note) },
                      srcSize: CGSize(width: kf.srcWidth, height: kf.srcHeight), reason: kf.reason.rawValue)
    }

    func screenChanges(after: [DisplayID: UInt64]) async -> [CapturedFrame] {
        let target = focusedDisplay()
        guard let capture, capture.running, let frame = vision.displayFrame(target) else {
            return await fullFrame(display: target).map { [$0] } ?? []
        }
        // Nothing shown yet on this display, a gap in the history, or too many steps: one full frame.
        guard let last = after[target], let changes = await vision.changes(after: last, display: target),
              changes.count <= 4 else {
            return await fullFrame(display: target).map { [$0] } ?? []
        }
        return changes.map { Self.captured($0, displayFrame: frame) }
    }

    func fullFrame(display: DisplayID?) async -> CapturedFrame? {
        guard let capture else { return nil }
        let target = display ?? focusedDisplay()
        let main = CGMainDisplayID()
        if capture.running, let kf = await vision.full(display: target), let frame = vision.displayFrame(target) {
            return Self.captured(kf, displayFrame: frame)
        }
        return await Task.detached(priority: .userInitiated) {
            guard let (jpeg, size, frame, time) = capture.keyframe(display: target) ?? capture.keyframe(display: main) else { return nil }
            return CapturedFrame(jpeg: jpeg, imageSize: size, display: target, displayFrame: frame, isMain: target == main, time: time)
        }.value
    }

    func latestKeyframe(after time: Double) -> CapturedFrame? {
        let target = focusedDisplay()
        guard let kf = vision.engine.latest(display: target), kf.time >= time, let frame = vision.displayFrame(target) else { return nil }
        return Self.captured(kf, displayFrame: frame)
    }

    func screenRead(_ keyframeID: UInt64, timeout: Double) async -> ScreenRead? {
        await perceiver?.read(keyframeID, timeout: timeout)
    }

    func setExpectation(_ text: String?) async {
        await perceiver?.setExpectation(text, since: HostClock.now())
    }
}
