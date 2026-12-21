import AppKit
import ParachuteKit

/// Acting on the UI: the safety checks every action passes first, and the wait for the UI to
/// settle afterwards.
extension AppModel {
    func perform(_ req: ActionRequest) async -> ActionResult {
        guard !Task.isCancelled else { return ActionResult(id: req.id, ok: false, detail: "cancelled") }
        let trial = desktopTrial
        trial?.requested += 1
        if let trial, !trial.allows(req, snapshot: engine.lastAXSent?.snapshot) {
            return ActionResult(id: req.id, ok: false, detail: "Outside the test document")
        }
        var gridSession: GridSession?
        if let scope = scopedRun {
            guard let game = scope as? GridSession, game.ownedView == nil else {
                return await scope.perform(req, executor: executor)
            }
            if let setup = await game.desktopSetup(req, ax: ax, executor: executor) { return setup }
            gridSession = game
        }
        if !engine.sessionActive || ScreenLock.isLocked || ProtectedUI.blocks(req.action) {
            return ActionResult(id: req.id, ok: false, detail: "The screen is locked or showing protected UI")
        }
        if let gridSession, !(await gridSession.desktopCurrent(ax)) {
            gridSession.cancelled = true
            return ActionResult(id: req.id, ok: false, detail: "The game window changed")
        }
        switch req.action {
        case .press, .click, .clickElement, .key, .openURL, .type(_, _, true):
            navBaseline = await ax.pageState(generation: watcher.generation)
        default: navBaseline = nil
        }
        if let refusal = await refusal(for: req) {
            trial?.refused += 1
            return ActionResult(id: req.id, ok: false, detail: refusal)
        }
        guard !Task.isCancelled else { return ActionResult(id: req.id, ok: false, detail: "cancelled") }
        let target: CGRect?
        switch req.action {
        case let .click(x, y, _, _), let .scroll(x, y, _, _), let .moveTo(x, y), let .drag(_, _, x, y):
            target = CGRect(x: x - 16, y: y - 16, width: 32, height: 32)
        default:
            target = req.action.targetIDs.last.flatMap { id in
                visual.frame(id) ?? engine.lastAX?.elements.first(where: { $0.id == id })?.frame
            }
        }
        let display = target.map { ScreenGeometry.display(containing: $0) } ?? focusedDisplay()
        actionDisplay = display; readyAt = nil
        switch req.action {
        case .type(_, _, false), .setValue: localTarget = target
        default: localTarget = nil
        }
        await setExpectation(req.expect)
        guard !Task.isCancelled, engine.sessionActive, !ScreenLock.isLocked, !ProtectedUI.blocks(req.action),
              trial?.focused != false else {
            return ActionResult(id: req.id, ok: false, detail: "Action interrupted before dispatch")
        }
        lastActionTime = HostClock.now()
        trial?.dispatched += 1
        vision.noteAction(display: display, time: lastActionTime, target: target)
        capture?.burst()
        let (ok, detail) = await executor.perform(req.action, modifiers: req.modifiers, until: req.until,
                                                 arrows: gridSession?.target(view: nil))
        actionFinished = HostClock.now()
        return ActionResult(id: req.id, ok: ok, detail: detail)
    }

    /// Why `req` must not run now, or nil: a locked screen, a macOS security or permission prompt,
    /// a target that is gone, disabled or has moved, or keys that would only beep.
    private func refusal(for req: ActionRequest) async -> String? {
        if ScreenLock.isLocked { return "the screen is locked; not acting" }
        let protected = "refused: that is a macOS security/permission prompt; ask the user to answer it"
        if req.action.targetsElement, let app = ax.lastBundleID, ProtectedUI.bundleIDs.contains(app) { return protected }
        if ProtectedUI.blocks(req.action) { return protected }
        // Keyboard and pixel actions also depend on the window where the decision began.
        // A different document in the same process has the same PID.
        switch req.action {
        case .key, .type, .click, .moveTo, .scroll, .drag:
            if let expected = engine.lastAXSent?.snapshot {
                let ax = ax
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == expected.pid,
                      await Task.detached(priority: .userInitiated, operation: { ax.isFocusedWindow(expected) }).value else {
                    return "The focused window changed. Observe again before acting."
                }
            }
        default: break
        }
        // The screen may have changed since the model saw it.
        let visualIDs = req.action.targetIDs.filter { $0.hasPrefix("v") }
        if !visualIDs.isEmpty {
            let generation = watcher.generation
            guard let snap = await ax.snapshot() else { return "Cannot confirm the current window" }
            let display = focusedDisplay()
            if visualIDs.contains(where: { visual.isText($0) && !screenText.isCurrent($0, snapshot: snap, display: display) }) {
                _ = await withScreenText(snap, wait: 0.6)
            }
            guard generation == watcher.generation, let window = WindowList.current().first(where: \.focused), window.pid == snap.pid,
                  window.display == display, !ScreenLock.isLocked, !ProtectedUI.blocks(req.action) else { return "The active window changed" }
            for id in visualIDs where !screenText.isCurrent(id, snapshot: snap, display: display) {
                return "\(id) may have moved. Use the current graph or locate it again."
            }
        }
        let native = req.action.targetIDs.filter { !$0.hasPrefix("v") }
        if !native.isEmpty {
            guard let snapshot = engine.lastAXSent?.snapshot,
                  snapshot.pid == NSWorkspace.shared.frontmostApplication?.processIdentifier else { return "The active app changed" }
            let known = Set(snapshot.elements.filter { !$0.container }.map(\.id))
            guard native.allSatisfy(known.contains) else { return "Target outside the current UI graph; refresh the target" }
            let ax = ax
            let problem: String? = await Task.detached(priority: .userInitiated) {
                guard ax.isFocusedWindow(snapshot) else { return "The active window changed" }
                for id in native {
                    let expected = snapshot.elements.first { $0.id == id }
                    if let problem = ax.problem(with: id, expected: expected) { return problem }
                }
                return nil
            }.value
            if let problem { return problem }
            guard snapshot.pid == NSWorkspace.shared.frontmostApplication?.processIdentifier else { return "The active app changed" }
        }
        if req.action.isKeyboard {
            await ensureExternalAppInFront()
            if let problem = KeyboardGuard.problem(for: req.action) {
                AppLog.write("keyboard guard: refused")
                return problem
            }
        }
        return nil
    }

    /// Keystrokes go to the frontmost app. If that is Parachute itself (right after its menu or
    /// settings were used), macOS would beep at each key: bring the user's app back first.
    private func ensureExternalAppInFront() async {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(),
              let app = lastExternalApp, !app.isTerminated else { return }
        app.activate()
        for _ in 0..<20 where NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    /// Returns once the UI has reacted to the last action: the screen settled, no page is loading,
    /// and accessibility events have gone quiet. A page that is loading extends the wait up to 8 s;
    /// otherwise it gives up after `timeout`.
    func waitForSettle(timeout: Double) async {
        let maxLoad = 8.0
        let start = HostClock.now()
        let display = actionDisplay ?? focusedDisplay()
        guard lastActionTime > 0 else { return }
        if let readyAt, readyAt.generation == watcher.generation, readyAt.time >= actionFinished,
           !vision.changed(display: display, since: readyAt.time) { return }
        var deadline = start + timeout
        var settledAt: Double?
        var loading = false
        var navigated = navBaseline == nil
        var lastLoadCheck = 0.0
        try? await Task.sleep(for: .milliseconds(40))
        while HostClock.now() < deadline, !Task.isCancelled {
            let now = HostClock.now()
            if now - lastLoadCheck >= 0.1 && (lastLoadCheck == 0 || loading || localTarget == nil) {
                lastLoadCheck = now
                let page = await ax.pageState(generation: watcher.generation)
                loading = page?.loading ?? false
                if loading { deadline = max(deadline, start + maxLoad) }
                if loading || page?.url != navBaseline?.url { navigated = true }
            }
            // A link or key press may start loading a moment later: give it 400 ms to begin.
            if !navigated, now - actionFinished < 0.4 {
                try? await Task.sleep(for: .milliseconds(20))
                continue
            }
            let localReady: Bool
            if let target = localTarget, watcher.lastLocalEdit >= lastActionTime,
               structuralChange(since: lastActionTime) == nil, let pixels = vision.pixels(target, display: display),
               let changed = vision.engine.lastChange(display: display, pixels: pixels) {
                localReady = changed >= lastActionTime && now - changed >= 0.12 && now - watcher.lastEvent >= 0.12
            } else { localReady = false }
            let screenSettled: Bool = if let capture, capture.running {
                localReady || vision.isSettled(display: display, since: lastActionTime)
            } else {
                (capture?.secondsSinceChange ?? 1) >= 0.15
            }
            if screenSettled, !loading {
                let since = settledAt ?? now
                settledAt = since
                // Accessibility quiet for 120 ms, or the screen still for 300 ms (some apps emit
                // value changes forever, such as clocks and progress bars).
                if HostClock.now() - watcher.lastEvent >= 0.12 || now - since >= 0.3 {
                    readyAt = (now, watcher.generation)
                    return
                }
            } else {
                settledAt = nil
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

extension Action {
    /// The graph ids the action acts on.
    var targetIDs: [String] {
        switch self {
        case let .press(id), let .setValue(id, _), let .clickElement(id, _, _): [id]
        case let .select(ids): ids
        case let .dragElements(from, to): [from, to]
        case let .type(_, into, _): into.map { [$0] } ?? []
        default: []
        }
    }

    var isKeyboard: Bool {
        switch self {
        case .type, .key: true
        default: false
        }
    }
}
