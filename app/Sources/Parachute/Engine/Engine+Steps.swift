import CoreGraphics
import Foundation
import ParachuteCore
import ParachuteKit

/// Running one step: the action through the host, its checks, and its result for the model.
extension Engine {
    struct Outcome { var followUp = false; var finished = false; var stop = false }

    /// Folds the results of a `steps` call's actions into one result for the call.
    func combine(_ callID: String, parts: [String]) {
        guard var list = deferred else { return }
        var lines: [String] = []
        var image: ScreenImage?
        for (i, part) in parts.enumerated() {
            if let k = list.firstIndex(where: { $0.callID == part }) {
                let r = list.remove(at: k)
                lines.append("\(i + 1). " + r.text)
                if let img = r.image { image = img }
            } else {
                lines.append("\(i + 1). not run (the batch stopped)")
            }
        }
        if parts.isEmpty { lines = ["error: `steps` needs a non-empty array of actions"] }
        list.append((callID, lines.joined(separator: "\n"), image))
        deferred = list
    }

    func record(_ callID: String, _ text: String, image: ScreenImage? = nil) {
        guard !Task.isCancelled else { return }
        if deferred != nil {
            deferred?.append((callID, text, image))
        } else {
            try? conversation.appendToolResult(callID: callID, text: text, image: image)
        }
    }

    /// Used both before a batch and immediately before dispatch. Never silently change a
    /// model-selected display or reinterpret the whitespace between packed image regions.
    func inputIssue(_ plan: PlannedAction) -> String? {
        let targets = plan.action.targetIDs.filter { !$0.hasPrefix("v") }
        if !targets.isEmpty {
            let available = Set(lastAXSent?.snapshot.elements.filter { !$0.container }.map(\.id) ?? [])
            guard targets.allSatisfy(available.contains) else { return "Unknown target. Use IDs in the current graph." }
        }
        if case let .key(combo) = plan.action {
            let keys = KeyCombo.sequence(combo)
            guard !keys.isEmpty, keys.allSatisfy({ KeyCombo($0).flatMap { KeyCodes.code(for: $0.key) } != nil }) else {
                return "Unrecognized key in sequence."
            }
        }
        guard plan.usesImageCoordinates else { return nil }
        let invalid = "Use coordinates in a current screenshot of the requested display."
        let reference: CapturedFrame?
        if let id = plan.frame { reference = shown[id] }
        else { reference = (plan.display ?? currentDisplay).flatMap { lastFull[$0] } }
        guard config.llm.supportsImages, let reference, let current = lastFull[reference.display],
              plan.display == nil || plan.display == reference.display,
              displays.contains(where: { $0.id == reference.display && ($0.frame == reference.displayFrame || host?.desktopTrial?.window?.frame == reference.displayFrame) }),
              reference.full ? current.keyframeID == reference.keyframeID : lastShown[reference.display] == reference.keyframeID else { return invalid }
        let bounds = CGRect(origin: .zero, size: reference.imageSize)
        func inside(_ x: Double, _ y: Double) -> Bool {
            let p = CGPoint(x: x, y: y)
            return bounds.contains(p) && (reference.full || reference.regions.contains { $0.dst.contains(p) })
        }
        switch plan.action {
        case let .drag(x, y, x2, y2):
            guard reference.full && inside(x,y) && inside(x2,y2) else { return "Both drag endpoints must be inside the latest full screenshot." }
        case let .click(x, y, _, _), let .scroll(x, y, _, _), let .moveTo(x, y):
            guard inside(x,y) else { return invalid }
        default: break
        }
        return nil
    }

    /// Runs one step. With `verify`, an action's `expect` is checked by d1 on the recorded change
    /// before the batch goes on; the batch stops when it fails or an error appears.
    func execute(_ step: Step, verify: Bool = false) async -> Outcome {
        guard let host, !Task.isCancelled else { return Outcome(stop: true) }
        switch step {
        case let .act(callID, plan):
            if host.scopedRun == nil, let issue = inputIssue(plan) {
                record(callID, "No input sent: " + issue)
                return Outcome(followUp: true, stop: true)
            }
            nextActionID += 1
            var request = plan.request(id: nextActionID, toGlobal: toGlobal)
            request.label = describe(request.action, modifiers: request.modifiers)
            host.phaseChanged(.acting)
            // Parachute names the action itself, from the UI graph: consistent, never repeated.
            let label = request.label
            await host.overlay(.step(id: request.id, label: label, state: .running))
            lastExpect = request.expect
            let started = HostClock.now()
            let result = await host.perform(request)
            guard !Task.isCancelled else { return Outcome(stop: true) }
            var text = (result.ok ? "ok: " : "failed: ") + result.detail
            var surprise = false
            if result.ok, verify {
                (text, surprise) = await check(text, expect: request.expect, since: started)
            }
            await host.setExpectation(nil)
            await host.overlay(.step(id: request.id, label: label, state: result.ok && !surprise ? .done : .failed))
            record(callID, text)
            // The rest of the batch likely depended on this step.
            return Outcome(followUp: true, stop: !result.ok || surprise)

        case let .overlay(callID, intent):
            switch intent {
            case let .say(text, at, arrowTo):
                if text.trimmingCharacters(in: .whitespaces).hasSuffix("?") { awaitingAnswer = true }
                await say(text, at: at, arrowTo: arrowTo)
            }
            record(callID, "shown")
            return Outcome()

        case let .look(callID, display, _):
            // The batch already waited for the UI; a look is just a fresh full frame.
            if let f = await host.fullFrame(display: display) {
                var read: ScreenRead?
                if let id = f.keyframeID { read = await host.screenRead(id, timeout: 0) }
                guard !Task.isCancelled else { return Outcome(stop: true) }
                register(f)
                record(callID, header(for: f, read: read) + textOnlySuffix,
                       image: config.llm.supportsImages ? image(for: f, fileID: uploadedID(f)) : nil)
                upload(f)
            } else {
                record(callID, "screen capture unavailable")
            }
            return Outcome(followUp: true)

        case let .locate(callID, what):
            await host.overlay(.step(id: nextActionID &+ 1, label: "Looking for “\(what)”", state: .running))
            if let found = await host.locate(what) {
                let f = found.frame
                record(callID, "\(found.id) “\(what)” at \(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height)) (global points); click it by id")
            } else {
                record(callID, "not found on the current screen")
            }
            await host.overlay(.step(id: nextActionID &+ 1, label: "Looking for “\(what)”", state: .done))
            return Outcome(followUp: true)

        case let .read(callID, query):
            await host.waitForSettle(timeout: 1.0)
            record(callID, await host.pageText(query: query))
            return Outcome(followUp: true)

        case let .askUser(callID, question):
            awaitingAnswer = true
            await say(question)
            record(callID, "asked; waiting for the user")
            return Outcome(finished: true, stop: true)

        case let .todo(callID, items):
            if task == nil { task = TaskState(request: "") }
            task?.todo = items
            let open = items.filter { !$0.done }.count
            record(callID, "ok, \(open) open")
            host.log("todo: \(open) open of \(items.count)")
            return Outcome(followUp: true)

        case let .done(callID, summary):
            if let evidence = await host.scopedRun?.reviewCompletion() {
                guard !Task.isCancelled else { return Outcome(stop: true) }
                guard evidence.passed else {
                    if let correction = evidence.correction, var open = task, open.doneRefusals == 0 {
                        open.doneRefusals += 1
                        task = open
                        record(callID, "Independent visual check: \(evidence.detail). \(correction) Inspect the new image and correct only the missing connection, then recheck. Do not replay earlier steps.")
                        host.log("completion: one revision requested after visual check")
                        return Outcome(followUp: true, stop: true)
                    }
                    record(callID, "Visual check inconclusive. Pausing for review.")
                    host.log("completion unverified: \(evidence.detail)")
                    return Outcome(finished: true, stop: true)
                }
                CommandTiming.current?.confirm()
            }
            // Long checklists only: on a short task the model rarely ticks items off as it goes,
            // and refusing cost two extra turns (update the list, call done again).
            if var t = task, !t.open.isEmpty, t.todo.count > 3, t.doneRefusals < 2 {
                t.doneRefusals += 1
                task = t
                record(callID, "not done: your checklist has open items\(Self.openList(t)). Finish them, or update the checklist (tick what is done, drop what no longer applies) and call done again.")
                host.log("done refused: open checklist items")
                return Outcome(followUp: true)
            }
            task = nil
            record(callID, "ok")
            host.log(host.scopedRun != nil ? "done: \(summary)" : "done: model reported completion")
            return Outcome(finished: true)
        }
    }

    /// d1's verdict on the change an action caused. Returns the result text and whether the batch
    /// should stop (expectation not met, or an error appeared).
    /// With `expect`: waits for the screen to settle and d1's reading of it. Without: only a
    /// reading that is already there (no waiting), to catch a dialog or an error that popped up.
    func check(_ text: String, expect: String?, since: Double) async -> (String, Bool) {
        guard let host else { return (text, false) }
        // A sheet or window opened: known from accessibility events within milliseconds.
        if let kind = host.structuralChange(since: since) {
            let wanted = expect.map { e in ["sheet", "dialog", "window", "alert", "panel"].contains { e.lowercased().contains($0) } } ?? false
            if !wanted { return (text + " · STOPPED: a new \(kind) opened; see the graph", true) }
        }
        if expect != nil { await host.waitForSettle(timeout: 1.5) }
        let unknown = (text + " · STOPPED: outcome unverified; inspect current state before continuing", true)
        guard let kf = host.latestKeyframe(after: since), let id = kf.keyframeID else {
            return expect == nil ? (text, false) : unknown
        }
        guard let read = await host.screenRead(id, timeout: expect == nil ? 0 : 0.8) else { return expect == nil ? (text, false) : unknown }
        if let expect, read.expectation != expect || read.expectMet == nil { return unknown }
        if expect == nil, read.modal >= 0.85 {
            return (text + " · STOPPED: a dialog or menu opened; see f\(id)", true)
        }
        if expect != nil, let p = read.expectMet, p < 0.5 {
            return (text + " · STOPPED: the screen check says \"\(expect ?? "")\" did not happen (\(String(format: "%.2f", p))); see f\(id)", true)
        }
        if read.error >= 0.8 {
            return (text + " · STOPPED: an error appeared on screen; see f\(id)", true)
        }
        return (text, false)
    }

    static func openList(_ t: TaskState) -> String {
        let open = t.open.map(\.text)
        return open.isEmpty ? "" : "; open items: " + open.joined(separator: "; ")
    }

    /// How long to let `action` take effect before the next action of the same batch (nil: none).
    static func interStepWait(after action: Action) -> Double? {
        switch action {
        case let .key(combo) where combo.contains(" "): 0.25
        case .openApp, .openURL: 3.0
        case .press, .click, .clickElement, .key, .setValue: 0.6
        case .select: 0.3
        case .dragElements: 0.8
        case let .type(_, _, submit): submit ? 0.6 : nil
        case .scroll, .moveTo, .drag: nil
        }
    }

    /// How long to wait for the UI after a batch: a burst of keys (a game) needs the result, not the
    /// end of every animation it set off.
    static func batchSettle(after action: Action?) -> Double {
        if case let .key(combo)? = action, combo.contains(" ") { return 0.25 }
        return 1.2
    }
}
