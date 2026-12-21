import AppKit
import ParachuteCore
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
            vision.onDirty = { [weak self] display in
                Task { @MainActor in
                    guard let self, self.sessionActive, self.prefetchTask == nil,
                          self.focusedDisplay() == display else { return }
                    self.schedulePrefetch(delay: 45)
                }
            }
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
            if let trial = desktopTrial {
                guard let target = trial.window, trial.focused else { return }
                try await capture?.start(windowID: target.windowID, windowDisplay: target.display)
            } else { try await capture?.start() }
            guard sessionActive else { await capture?.stop(); return }
            capture?.setActive(true)
            if prefetchTask == nil { schedulePrefetch(delay: 0) }
            AppLog.write("capture: on")
        } catch {
            report("Screen capture failed: \(error.localizedDescription)")
        }
    }

    func focusedDisplay() -> DisplayID {
        WindowList.current().first(where: \.focused)?.display ?? CGMainDisplayID()
    }

    func windows() -> [WindowInfo] { desktopTrial == nil ? WindowList.current() : [] }

    // MARK: The UI graph

    /// A page-specific pixel vocabulary for a canvas without accessible tile labels. Other
    /// pages keep the ordinary AX/OCR graph. Unknown frames fall back to the screen image.
    func visibleGrid(in window: AXSnapshot) -> NumericGrid? {
        guard let url = window.url.flatMap(URL.init(string:)), url.scheme == "https", url.host == "play2048.co",
              let front = WindowList.current().first(where: \.focused), front.pid == window.pid,
              let (image, frame, _) = capture?.image(display: front.display), frame.contains(window.windowFrame) else { return nil }
        let bounds = window.windowFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
            .applying(CGAffineTransform(scaleX: CGFloat(image.width) / frame.width, y: CGFloat(image.height) / frame.height))
        guard let crop = image.cropping(to: bounds) else { return nil }
        return SlidingGrid.read(crop)
    }

    /// Raw samples locate small controls before the model image gets scaled down. Attach
    /// centers only to a full screen in the same coordinate space and the same focused window.
    func canvasInsights(in window: AXSnapshot, for frame: CapturedFrame) -> String? {
        guard frame.full, let url = window.url.flatMap(URL.init(string:)), url.scheme == "https",
              ["jspaint.app", "excalidraw.com"].contains(url.host ?? ""),
              let front = WindowList.current().first(where: \.focused), front.pid == window.pid,
              front.display == frame.display, frame.displayFrame.contains(window.windowFrame),
              !window.windowFrame.isEmpty, front.frame.intersection(window.windowFrame).width >= window.windowFrame.width - 4 else { return nil }
        let guidance = Prompt.canvasGuidance(host: url.host ?? "")
        if url.host == "excalidraw.com" { return guidance }
        guard let (raw, display, _) = capture?.image(display: frame.display), frame.displayFrame == display,
              !vision.changed(display: frame.display, in: window.windowFrame, since: frame.time) else { return nil }
        let bounds = window.windowFrame.offsetBy(dx: -display.minX, dy: -display.minY)
            .applying(CGAffineTransform(scaleX: CGFloat(raw.width) / display.width, y: CGFloat(raw.height) / display.height)).integral
        guard let sampled = raw.cropping(to: bounds), let map = CanvasMap.classicPaint(sampled) else { return nil }
        let scale = CGAffineTransform(scaleX: frame.imageSize.width / CGFloat(raw.width), y: frame.imageSize.height / CGFloat(raw.height))
        let transform = scale.translatedBy(x: bounds.minX, y: bounds.minY)
        return map.describe(transform: transform) + "\n" + map.state + "\n" + guidance
    }

    func axSnapshot() async -> AXSnapshot? {
        guard desktopTrial?.focused != false else { return nil }
        // The background copy is only good if nothing happened since: no accessibility event (some
        // apps send few), no action of ours and no visible change; never reuse an empty map
        // (Chromium builds its tree lazily).
        if let p = prefetched, p.generation == watcher.generation, p.time > max(lastActionTime, actionFinished),
           !p.snapshot.elements.isEmpty, !vision.changed(display: focusedDisplay(), in: p.snapshot.windowFrame, since: p.time) {
            return await withScreenText(p.snapshot)
        }
        let generation = watcher.generation, time = HostClock.now()
        var snap = await ax.snapshot()
        if snap?.elements.isEmpty == true {
            // A freshly enabled Chromium or Electron tree needs a moment.
            try? await Task.sleep(for: .milliseconds(120))
            snap = await ax.snapshot() ?? snap
        }
        if let trial = desktopTrial, snap?.pid != trial.pid || !trial.focused { return nil }
        if let snap { prefetched = (snap, generation, time) }
        guard let snap else { return nil }
        return await withScreenText(snap)
    }

    /// The snapshot with the text read from the screen where its tree has gaps.
    func withScreenText(_ snap: AXSnapshot, wait: Double = 0.25) async -> AXSnapshot {
        await screenText.merge(snap, display: focusedDisplay(), wait: wait)
    }

    /// Re-reads the accessibility map shortly after the UI changes, so a decision starts from a
    /// fresh map without walking the tree on the critical path.
    func schedulePrefetch(delay: Int = 150) {
        guard sessionActive else { return }
        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            guard let self, !Task.isCancelled, self.sessionActive, self.desktopTrial?.focused != false else { return }
            defer { if !Task.isCancelled { self.prefetchTask = nil } }
            let generation = self.watcher.generation, time = HostClock.now()
            if let p = self.prefetched, p.generation == generation, p.time > max(self.actionFinished, self.lastActionTime),
               !self.vision.changed(display: self.focusedDisplay(), in: p.snapshot.windowFrame, since: p.time) { return }
            guard let snap = await self.ax.snapshot(), !Task.isCancelled, self.watcher.generation == generation else { return }
            self.prefetched = (snap, generation, time)
            self.screenText.start(snap, display: self.focusedDisplay())
        }
    }

    func pageText(query: String?) async -> String { desktopTrial == nil ? await ax.pageText(query: query) : "unavailable" }

    func structuralChange(since: Double) -> String? {
        guard let s = watcher.lastStructural, s.time >= since else { return nil }
        return s.kind
    }

    func recentEvents(since time: Double, excluding: Set<UInt64>) async -> [String] {
        let display = focusedDisplay()
        let alerts = await perceiver?.events(display: display, since: time, excluding: excluding) ?? []
        return watcher.events(since: time) + vision.recentEvents(display: display, since: time) + alerts
    }

    /// Finds something on screen from a description with the checks model's grounding: a `v` id
    /// and its frame.
    func locate(_ what: String) async -> (id: String, frame: CGRect)? {
        let display = focusedDisplay()
        guard let decider, decider.ready, decider.backend == .local, let snap = await ax.snapshot(),
              let source = vision.engine.observation(display: display)?.tiles.version,
              let f = await fullFrame(display: display) else { return nil }
        guard let answers = try? await decider.client.ask(state: nil, images: [f.jpeg], questions: D1Questions.locate(what)),
              case let .box(box, _)? = answers["target"], let box else { return nil }
        let r = box.rect(in: f.displayFrame.size).offsetBy(dx: f.displayFrame.minX, dy: f.displayFrame.minY)
        guard !Task.isCancelled, display == focusedDisplay(),
              vision.engine.observation(display: display)?.tiles.changes(since: source, in: r, displayFrame: f.displayFrame).isEmpty == true else { return nil }
        let id = screenText.rememberLocation(what, rect: r, snapshot: snap, display: display, version: source)
        AppLog.write("locate: found \(String(format: "%.2f", box.found))")
        return (id, r)
    }

    // MARK: Keyframes

    nonisolated static func captured(_ kf: Keyframe, displayFrame: CGRect) -> CapturedFrame {
        CapturedFrame(jpeg: kf.jpeg, imageSize: CGSize(width: kf.width, height: kf.height), display: kf.display,
                      displayFrame: displayFrame, isMain: kf.display == CGMainDisplayID(), time: kf.time, keyframeID: kf.id,
                      full: kf.full,
                      regions: kf.regions.map { FrameRegion(label: $0.label, src: $0.src, dst: $0.dst, note: $0.note) },
                       srcSize: CGSize(width: kf.srcWidth, height: kf.srcHeight), reason: kf.reason.rawValue, damage: kf.damage)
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
        guard ProtectedUI.desktopAvailable, let capture else { return nil }
        let target = display ?? focusedDisplay()
        let main = CGMainDisplayID()
        if capture.running, let kf = await vision.full(display: target), let frame = vision.displayFrame(target) {
            return Self.captured(kf, displayFrame: frame)
        }
        return await Task.detached(priority: .userInitiated) {
            guard let (jpeg, size, frame, time) = capture.keyframe(display: target) else { return nil }
            return CapturedFrame(jpeg: jpeg, imageSize: size, display: target, displayFrame: frame, isMain: target == main, time: time)
        }.value
    }

    func latestKeyframe(after time: Double) -> CapturedFrame? {
        let target = actionDisplay ?? focusedDisplay()
        guard let kf = vision.engine.latest(display: target), kf.time >= max(time, lastActionTime), let frame = vision.displayFrame(target) else { return nil }
        return Self.captured(kf, displayFrame: frame)
    }

    func screenRead(_ keyframeID: UInt64, timeout: Double) async -> ScreenRead? {
        await perceiver?.read(keyframeID, timeout: timeout)
    }

    func setExpectation(_ text: String?) async {
        await perceiver?.setExpectation(text, since: HostClock.now())
    }

    /// Whether `text` shows in the focused window now: in its accessibility graph, else in the
    /// text recognised from its pixels (canvas content, games). A single word must match a whole
    /// word ("256" isn't found in "2560").
    func textOnScreen(_ text: String) async -> Bool {
        let needle = text.lowercased().trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return false }
        guard let snap = await ax.snapshot() else { return false }
        if snap.elements.contains(where: { Self.mentions($0.label, needle) || Self.mentions($0.value ?? "", needle) }) { return true }
        let display = focusedDisplay()
        if screenText.freshText(snapshot: snap, display: display).contains(where: { Self.mentions($0, needle) }) { return true }
        guard let capture, capture.running, !snap.windowFrame.isEmpty else { return false }
        let window = snap.windowFrame
        return await Task.detached(priority: .userInitiated) {
            guard let (image, frame, _) = capture.image(display: display) else { return false }
            let region = window.intersection(frame)
            guard !region.isEmpty else { return false }
            return TextReader.read(image: image, imageFrame: frame, regions: [region]).contains { Self.mentions($0.text, needle) }
        }.value
    }

    /// `needle` (lowercased) in `haystack`; a single word must match a whole word, and a number the
    /// whole text (a cell reading "256", not "Memory usage - 256 MB").
    nonisolated static func mentions(_ haystack: String, _ needle: String) -> Bool {
        let h = haystack.lowercased()
        guard !needle.contains(" ") else { return h.contains(needle) }
        let words = h.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        if needle.allSatisfy(\.isNumber) { return words.count == 1 && words[0] == needle }
        return words.contains { $0 == needle }
    }
}
