import AppKit
import ParachuteKit

/// Acting on the UI: the safety checks every action passes first, and the wait for the UI to
/// settle afterwards.
extension AppModel {
    func perform(_ req: ActionRequest) async -> ActionResult {
        if let refusal = await refusal(for: req) { return ActionResult(id: req.id, ok: false, detail: refusal) }
        switch req.action {
        case .press, .click, .clickElement, .key, .openURL: navBaseline = await ax.pageState()
        default: navBaseline = nil
        }
        lastActionTime = HostClock.now()
        vision.noteAction(display: nil)
        capture?.burst()
        let (ok, detail) = await executor.perform(req.action, modifiers: req.modifiers)
        lastActionTime = HostClock.now()
        vision.noteAction(display: nil)
        return ActionResult(id: req.id, ok: ok, detail: detail)
    }

    /// Why `req` must not run now, or nil: a locked screen, a macOS security or permission prompt,
    /// a target that is gone, disabled or has moved, or keys that would only beep.
    private func refusal(for req: ActionRequest) async -> String? {
        if ScreenLock.isLocked { return "the screen is locked; not acting" }
        let protected = "refused: that is a macOS security/permission prompt; ask the user to answer it"
        if req.action.targetsElement, let app = ax.lastBundleID, ProtectedUI.bundleIDs.contains(app) { return protected }
        if ProtectedUI.blocks(req.action) { return protected }
        // The screen may have changed since the model saw it.
        for id in req.action.targetIDs {
            if id.hasPrefix("v") {
                // Text read before the screen last changed may have moved: read it again first.
                if visual.isText(id), screenText.isStale(display: focusedDisplay()), let snap = await ax.snapshot() {
                    _ = await withScreenText(snap, wait: 0.6)
                    if screenText.isStale(display: focusedDisplay()) {
                        return "\(id) may have moved: the screen changed since it was read; act on the current graph"
                    }
                }
                if visual.frame(id) == nil { return "\(id) is no longer on screen; act on the current graph" }
            } else if let problem = ax.problem(with: id) {
                return problem
            }
        }
        if req.action.isKeyboard {
            await ensureExternalAppInFront()
            if let problem = KeyboardGuard.problem(for: req.action) {
                AppLog.write("keyboard guard: \(problem)")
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
        var deadline = start + timeout
        var settledAt: Double?
        var loading = false
        var navigated = navBaseline == nil
        var lastLoadCheck = 0.0
        try? await Task.sleep(for: .milliseconds(40))
        while HostClock.now() < deadline, !Task.isCancelled {
            let now = HostClock.now()
            if now - lastLoadCheck >= 0.1 {
                lastLoadCheck = now
                let page = await ax.pageState()
                loading = page?.loading ?? false
                if loading { deadline = max(deadline, start + maxLoad) }
                if loading || page?.url != navBaseline?.url { navigated = true }
            }
            // A link or key press may start loading a moment later: give it 400 ms to begin.
            if !navigated, now - lastActionTime < 0.4 {
                try? await Task.sleep(for: .milliseconds(20))
                continue
            }
            let screenSettled: Bool = if let capture, capture.running {
                vision.isSettled(display: nil, since: lastActionTime)
            } else {
                (capture?.secondsSinceChange ?? 1) >= 0.15
            }
            if screenSettled, !loading {
                let since = settledAt ?? now
                settledAt = since
                // Accessibility quiet for 120 ms, or the screen still for 300 ms (some apps emit
                // value changes forever, such as clocks and progress bars).
                if HostClock.now() - watcher.lastEvent >= 0.12 || now - since >= 0.3 { return }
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
