import AppKit
import ParachuteCore
import ParachuteKit
import WebKit

/// Scope a development run to the live game's window. The usual Engine, LLM, Step decoder,
/// overlay and Executor handle each turn. This object supplies observations and records evidence.
@MainActor final class GridSession: ScopedRun {
    // `avoid` is a note authored by the model and carried forward with observations.
    // Only combo and repeat produce inputs, via the regular Step decoder.
    let toolsJSON = #"[{"type":"function","function":{"name":"key","description":"Choose all arrows, in order. Record the one direction you intend to avoid for the whole game to keep your large tiles on one edge. This is your memory only. The app may stop the batch but will never change an arrow.","parameters":{"type":"object","properties":{"avoid":{"type":"string","enum":["up","down","left","right"]},"combo":{"type":"string","description":"Short cycle of plain arrow names separated by spaces. Use three directions within the cycle to avoid stalls."},"repeat":{"type":"integer","minimum":1,"maximum":16}},"required":["avoid","combo","repeat"]}}}]"#
    let maxTurns = 24
    func accepts(_ name: String, actions: Int) -> Bool { name == "key" && actions == 0 }
    static let request = "Play 2048 until a 256 tile appears in under 20 seconds. Use only the arrow keys."
    let instructions = """
        You are Parachute controlling a live keyboard game on play2048.co. Choose the strategy and every action yourself. \
        A valid arrow slides all tiles, merges equal neighbors once and spawns a random 2 or 4. \
        Return exactly one `key` tool call. Never respond in plain text. Pass space-separated arrow names in the combo argument and use repeat for cycles. \
        Each decision takes about 750 ms, each key 15 ms. Aim for 140 effective slides in 20 seconds. Maximum 32 keys per observation. \
        Pick one edge and keep your high tiles there. Record the direction away from it as avoid. Never repeat this direction in a cycle. If it is the ONLY legal move, use it once and recover your edge immediately. \
        Prior games: two-direction cycles wasted up to 23 of 24 keys. The fastest win alternated horizontal and vertical every key, always packing toward the same edge between crosswise moves. Use three directions WITHIN each short cycle. Favor one corner but include an occasional move toward the other corner on that edge. Avoid consecutive opposite arrows. \
        Use repeat for 24–32 keys per batch while there is room. If a cycle stops making progress, change the balance of the crosswise moves. When crowded, shorten batches to bring matching high tiles together. If all remaining keys are blocked the app returns a new observation. \
        Input stops when the requested tile appears. No restart, undo or other input is available.
        """

    private let capture = ScreenCapture()
    private var window: NSWindow?
    var cancelled = false
    private(set) var ownedView: WKWebView?
    private var desktopID: CGWindowID?
    private var desktopFrame: CGRect?
    private var desktopPID: pid_t?
    private func focusedGame(_ ax: AXSnapshotter, window: WindowInfo) async -> Bool {
        guard ProtectedUI.desktopAvailable, window.title.contains("2048"),
              let state = await ax.pageState(generation: UInt64(samples)),
              let url = state.url.flatMap(URL.init(string:)), url.scheme == "https", url.host == "play2048.co",
              let front = WindowList.current().first(where: \.focused) else { return false }
        return window.pid == front.pid && window.windowID == front.windowID && front.frame == window.frame
    }

    func desktopCurrent(_ ax: AXSnapshotter) async -> Bool {
        guard let front = WindowList.current().first(where: \.focused), front.windowID == desktopID, front.pid == desktopPID else { return false }
        return await focusedGame(ax, window: front)
    }
    private var latest: (grid: NumericGrid, image: CGImage, capturedAt: Double)?
    private var newestTimestamp = 0.0
    private var stableSince = 0.0
    private var origin = 0.0
    private var firstKey: Int?
    private var lastInput = 0.0
    private var sent = "", count = 0
    private var counts: [Character:Int] = [:]
    private var avoided: String?
    private var cutShort = false
    private struct Turn: Codable {
        var model: String, modelMs: Int, requested: [String], sent: String
        var elapsedMs: Int?, board: [Int]?
        var blocked: Bool
    }
    private var turns: [Turn] = []
    private var pending: ToolCall?
    func willExecute(_ call: ToolCall) { if call.name == "key" { pending = call } }
    private var initialBoard: [Int] = []
    private var finishMs: Int?
    private var verifiedImageSHA256: String?
    func recordTurn(_ turn: AssistantTurn) {
        pending = nil
        turns.append(Turn(model: turn.reportedModel ?? "unknown", modelMs: Int(RunTrace.ms(turn.timings.total)),
                          requested: turn.toolCalls.map(\.rawArgs), sent: sent, blocked: cutShort))
        guard avoided == nil, let note = turn.toolCalls.first?.args["avoid"]?.stringValue,
              ["up","down","left","right"].contains(note) else { return }
        avoided = note
    }
    private var previous: NumericGrid?
    private(set) var verified: Int?
    private(set) var over = false
    private var samples = 0
    private var reject: TextNode?
    private let output: BenchmarkOutput?

    init(output: BenchmarkOutput?) { self.output = output }
    private var ms: Int { Int((HostClock.now() - origin) * 1000) }
    var expired: Bool { origin > 0 && ms >= 20_000 }

    private func image(_ cg: CGImage, name: String) {
        guard let output else { return }
        guard let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return }
        do {
            try data.write(to: output.directory.appendingPathComponent(name + ".png"), options: .atomic)
            if name == "verified" {
                verifiedImageSHA256 = BenchmarkOutput.digest(data)
            }
        } catch { AppLog.write("grid: image write failed") }
    }

    private func receive(_ grid: NumericGrid?, image: CGImage, at time: Double) {
        guard time > newestTimestamp else { return }
        newestTimestamp = time
        samples += 1
        if latest?.grid != grid { stableSince = time }
        latest = grid.map { ($0, image, time) }
    }

    func prepare(vision: VisionHub, ax: AXSnapshotter, engine: Engine, monitor: HumanOverrideMonitor) async throws {
        let id: CGWindowID
        if CommandLine.arguments.contains("--embedded") {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 960, height: 820), configuration: config)
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Parachute • play2048.co"
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.center(); window.orderFrontRegardless(); window.makeFirstResponder(view)
            self.window = window; ownedView = view
            monitor.hoverWindow = window
            id = CGWindowID(window.windowNumber)
            view.load(URLRequest(url: URL(string: "https://play2048.co/")!))
            // Wait until the window is published and WebKit has committed navigation.
            let readyBy = HostClock.now() + 10
            while view.url == nil || view.estimatedProgress < 0.4 {
                guard !cancelled, window.isVisible, HostClock.now() < readyBy else { throw Failure.unreadable }
                try await Task.sleep(for: .milliseconds(50))
            }
        } else {
            guard let front = WindowList.current().first(where: \.focused), await focusedGame(ax, window: front) else {
                throw Failure.needsFocusedGame
            }
            desktopPID = front.pid
            desktopID = front.windowID; desktopFrame = front.frame; id = front.windowID
        }
        vision.setActive(true)
        capture.onFrame = { [weak self] pb, display, time, dirty, frame in
            vision.push(pb, display: display, time: time, dirty: dirty, displayFrame: frame)
            guard let image = ScreenCapture.image(from: pb) else { return }
            let grid = SlidingGrid.read(image)
            Task { @MainActor in self?.receive(grid, image: image, at: time) }
        }
        try await capture.start(windowID: id)
        capture.setActive(true); capture.burst(seconds: 48)
        let deadline = HostClock.now() + 18
        var checkedBanner = false
        while !Task.isCancelled, !cancelled, HostClock.now() < deadline {
            // An initial board can render before the site's consent layer. Wait for initial
            // page setup before treating a pair of tiles as a playable game.
            if !checkedBanner {
                if deadline - HostClock.now() < (ownedView == nil ? 17 : 14), let (image, _, _) = capture.image(display: CGMainDisplayID()) {
                    checkedBanner = true
                    if latest == nil { try await preparePage(image, engine: engine) }
                }
                try await Task.sleep(for: .milliseconds(60))
                continue
            }
            if let latest, HostClock.now() - stableSince > 0.15 {
                let tiles = latest.grid.cells.compactMap { $0 }
                guard tiles.count == 2, tiles.allSatisfy({ $0 == 2 || $0 == 4 }) else { throw Failure.requiresFreshGame }
                image(latest.image, name: "start")
                return
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        if ownedView != nil, !cancelled, let (last, _, _) = capture.image(display: CGMainDisplayID()) { image(last, name: "unreadable") }
        throw Failure.unreadable
    }

    enum Failure: Error { case needsFocusedGame, requiresFreshGame, unreadable, setup }

    // The fresh nonpersistent view may start behind a cookie notice. Expose only the relevant
    // OCR labels to the model. Only an explicit rejection on the still-visible button can run.
    private static func rejection(in image: CGImage) -> TextNode? {
        let frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let labels = TextReader.read(image: image, imageFrame: frame, regions: [frame])
        guard labels.contains(where: { $0.text.localizedCaseInsensitiveContains("consent to cookies") }),
              labels.contains(where: { $0.text.lowercased() == "accept all" }) else { return nil }
        let matches = labels.filter { $0.text.lowercased() == "reject all" }
        return matches.count == 1 ? matches.first : nil
    }

    private func preparePage(_ image: CGImage, engine: Engine) async throws {
        guard let button = Self.rejection(in: image) else { return }
        var setup = Conversation(systemPrompt: Prompt.system, toolsJSON: Tools.schema(names: ["click"]))
        setup.appendNote("[ax] play2048.co — Consent to Cookies\nv1 Button \"Accept all\"\nv2 Button \"Reject All\"")
        setup.appendUser("Prepare the game by rejecting optional cookies. Only click Reject All.")
        let turn = try await engine.llm.decide(setup)
        AppLog.write("grid: setup model=\(turn.reportedModel ?? "-") ms=\(Int(RunTrace.ms(turn.timings.total))) calls=\(turn.toolCalls.count)")
        guard !cancelled, turn.toolCalls.count == 1, let call = turn.toolCalls.first, let step = try? Step(call),
              case let .act(_, plan) = step, plan.action == .press(id: "v2"),
              let (current, _, _) = capture.image(display: CGMainDisplayID()),
              let now = Self.rejection(in: current), button.frame.intersects(now.frame) else { throw Failure.setup }
        reject = now
        defer { reject = nil }
        let outcome = await engine.execute(step)
        guard !outcome.stop else { throw Failure.setup }
        try await Task.sleep(for: .milliseconds(350))
    }

    func perform(_ req: ActionRequest, executor: Executor) async -> ActionResult {
        guard let view = ownedView, view.url?.scheme == "https", view.url?.host == "play2048.co",
              let window, window.isVisible, !cancelled, !ScreenLock.isLocked, !Task.isCancelled else {
            return ActionResult(id: req.id, ok: false, detail: "window unavailable")
        }
        guard let reject else {
            let (ok, detail) = await executor.perform(req.action, modifiers: req.modifiers, arrows: target(view: view))
            return ActionResult(id: req.id, ok: ok, detail: detail)
        }
        guard req.action == .press(id: "v2") else { return ActionResult(id: req.id, ok: false, detail: "unexpected setup input") }
        let point = CGPoint(x: reject.frame.midX, y: window.frame.height - reject.frame.midY)
        let ok = executor.clickInView(view, point: point)
        return ActionResult(id: req.id, ok: ok, detail: "Reject All")
    }

    /// For a fresh external browser tab, only the model's exact OCR rejection target may
    /// receive a setup click. A changed URL, dialog or window invalidates the target.
    func desktopSetup(_ req: ActionRequest, ax: AXSnapshotter, executor: Executor) async -> ActionResult? {
        guard let reject, ownedView == nil else { return nil }
        let stopped = ActionResult(id: req.id, ok: false, detail: "Game window or banner changed")
        guard req.action == .press(id: "v2"), !cancelled, !Task.isCancelled, ProtectedUI.desktopAvailable,
              await desktopCurrent(ax), let (image, frame, _) = capture.image(display: CGMainDisplayID()),
              frame == desktopFrame, let button = Self.rejection(in: image), reject.frame.intersects(button.frame),
              let front = WindowList.current().first(where: \.focused), front.pid == desktopPID,
              front.windowID == desktopID, front.frame == frame, !cancelled, !Task.isCancelled else { return stopped }
        let point = CGPoint(x: frame.minX + button.frame.midX * frame.width / CGFloat(image.width),
                            y: frame.minY + button.frame.midY * frame.height / CGFloat(image.height))
        let click = Action.click(x: point.x, y: point.y, button: .left, count: 1)
        guard !ProtectedUI.blocks(click), front.frame.contains(point) else { return stopped }
        let result = await executor.perform(click)
        return ActionResult(id: req.id, ok: result.0, detail: "Reject All")
    }

    func begin() { origin = HostClock.now() }

    func target(view: NSView?) -> Executor.ArrowTarget {
        .init(responder: view, limit: 32, active: { [self] in
            guard !ScreenLock.isLocked, !cancelled, !expired else { return false }
            if let ownedView {
                return view === ownedView && ownedView.window?.isVisible == true && ownedView.url?.host == "play2048.co"
            }
            guard let front = WindowList.current().first(where: \.focused), front.pid == desktopPID, front.windowID == desktopID, front.frame == desktopFrame,
                  front.title.contains("2048"), !ProtectedUI.isProtected(pid: front.pid) else { return false }
            return true
        }, sent: { [self] name in
            if firstKey == nil { firstKey = ms }
            lastInput = HostClock.now(); count += 1
            sent += name.prefix(1).uppercased()
            if let letter = sent.last { counts[letter, default: 0] += 1 }
        }, stop: { [self] remaining in
            guard let current = latest else { return false }
            if current.grid.cells.contains(256) { return true }
            guard SlidingGrid.exhausted(remaining, on: current.grid) else { return false }
            // For a short suffix, finishing the model's keys is cheaper than waiting. For
            // a longer stalled cycle pause once, then recheck fresh pixels before pruning.
            if !sent.isEmpty {
                guard remaining.count >= 10, current.capturedAt - stableSince >= 0.09 else { return false }
                try? await Task.sleep(for: .milliseconds(155))
            }
            guard let next = latest,
                  SlidingGrid.settled(capturedAt: next.capturedAt, stableSince: stableSince, lastInput: lastInput),
                  SlidingGrid.exhausted(remaining, on: next.grid) else { return false }
            cutShort = true
            return true
        })
    }

    /// Include the final animation in the measured time. Ambiguous frames never count as success.
    func observe() async -> ScopedObservation? {
        let deadline = HostClock.now() + 1.2
        while !Task.isCancelled, !cancelled, HostClock.now() < deadline {
            if let latest, SlidingGrid.settled(capturedAt: latest.capturedAt, stableSince: stableSince, lastInput: lastInput) {
                let grid = latest.grid
                let elapsed = ms
                finishMs = elapsed
                if turns.isEmpty { initialBoard = grid.cells.map { $0 ?? 0 } }
                else {
                    turns[turns.count-1].elapsedMs = elapsed
                    turns[turns.count-1].board = grid.cells.map { $0 ?? 0 }
                }
                if grid.cells.contains(256) { verified = elapsed; image(latest.image, name: "verified") }
                over = SlidingGrid.blocked(grid).count == 4
                let sum = grid.cells.compactMap { $0 }.reduce(0, +)
                let progress = previous.flatMap { SlidingGrid.progress(from: $0, to: grid, sent: sent.count) } ?? ""
                let frequent = Dictionary(grouping: grid.cells.compactMap { $0 }, by: { $0 })
                let histogram = frequent.keys.sorted(by: >).map { "\($0)×\(frequent[$0]?.count ?? 0)" }.joined(separator: " ")
                let history = "UDLR".map { "\($0):\(counts[$0, default: 0])" }.joined(separator: " ")
                let memory = avoided.map { "\nYour original plan: avoid \($0). Last keys: \(sent)." } ?? ""
                let reason = cutShort ? "\nAll remaining directions in the batch were blocked. The remainder was cancelled." : ""
                let text = SlidingGrid.describe(grid, previous: previous) + "\nTile counts: \(histogram). Total tile value \(sum). Keys so far \(history). \(max(0, 20000 - elapsed)) ms left." + memory + " " + progress + reason
                cutShort = false
                let changed = previous != grid
                AppLog.write("grid: t=\(elapsed) keys=\(sent) board=\(grid.cells.map { $0 ?? 0 }) changed=\(changed)")
                sent = ""; previous = grid
                return ScopedObservation(text: text, changed: changed)
            }
            try? await Task.sleep(for: .milliseconds(12))
        }
        return nil
    }

    func finish() async {
        // A tool can start while its turn is streaming. Preserve the exact authorized
        // prefix even if a cancellation prevents the normal assistant turn from closing.
        if let pending {
            turns.append(Turn(model: "stream interrupted", modelMs: 0, requested: [pending.rawArgs], sent: sent, blocked: cutShort))
            self.pending = nil
        }
        if !cancelled, let last = latest { image(last.image, name: "end") }
        await capture.stop()
        window?.close()
        if let output {
            struct Report: Encodable {
                let trial = UUID()
                var executableSHA256: String, embedded: Bool, initialBoard: [Int], turns: [Turn]
                var verifiedImageSHA256: String?
                var keys: Int, firstKeyMs: Int?, lastObservationMs: Int?, verifiedMs: Int?, cancelled: Bool, passed: Bool
            }
            do {
                let result = Report(executableSHA256: output.executableSHA256, embedded: ownedView != nil, initialBoard: initialBoard, turns: turns,
                                    verifiedImageSHA256: verifiedImageSHA256, keys: count, firstKeyMs: firstKey, lastObservationMs: finishMs, verifiedMs: verified,
                                    cancelled: cancelled, passed: !cancelled && count > 0 && verifiedImageSHA256 != nil && (verified ?? .max) < 20000)
                try output.write(result)
            } catch { AppLog.write("grid: report write failed") }
        }
        AppLog.write("grid: end mode=\(ownedView == nil ? "desktop" : "embedded") samples=\(samples) firstKeyMs=\(firstKey ?? -1) keys=\(count) verifiedMs=\(verified ?? -1)")
    }
}

extension AppModel {
    func benchmarkGrid() async {
        let output: BenchmarkOutput?
        do {
            output = try ProcessInfo.processInfo.environment["PARACHUTE_GRID_RESULTS"].map {
                try BenchmarkOutput(URL(fileURLWithPath: $0))
            }
        } catch { log("grid: use a fresh output directory"); return }
        let previous = engine.config
        var benchmark = previous
        benchmark.llm.temperature = 0
        engine.updateConfig(benchmark)
        defer { engine.updateConfig(previous) }
        let session = GridSession(output: output)
        scopedRun = session
        engine.startSession()
        phaseChanged(.thinking)
        do {
            try await session.prepare(vision: vision, ax: ax, engine: engine, monitor: override)
            guard !session.cancelled else { throw CancellationError() }
            session.begin()
            engine.userSaid(GridSession.request)
            await engine.current?.value
        } catch { log("grid: preparation failed \((error as? GridSession.Failure).map { String(describing: $0) } ?? String(describing: type(of: error)))") }
        engine.endSession()
        override.hoverWindow = nil
        await session.finish()
        vision.setActive(false)
        scopedRun = nil
    }
}
