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
        if deferred != nil {
            deferred?.append((callID, text, image))
        } else {
            try? conversation.appendToolResult(callID: callID, text: text, image: image)
        }
    }

    /// Runs one step. With `verify`, an action's `expect` is checked by d1 on the recorded change
    /// before the batch goes on; the batch stops when it fails or an error appears.
    func execute(_ step: Step, verify: Bool = false) async -> Outcome {
        guard let host else { return Outcome(stop: true) }
        switch step {
        case let .act(callID, plan):
            nextActionID += 1
            var request = plan.request(id: nextActionID, toGlobal: toGlobal)
            request.label = describe(request.action, modifiers: request.modifiers)
            host.phaseChanged(.acting)
            // Parachute names the action itself, from the UI graph: consistent, never repeated.
            let label = request.label
            await host.overlay(.step(id: request.id, label: label, state: .running))
            await host.setExpectation(request.expect)
            if let e = request.expect { lastExpect = e }
            let started = HostClock.now()
            let result = await host.perform(request)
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
            host.log("todo: " + items.map { ($0.done ? "✓ " : "· ") + $0.text }.joined(separator: " | "))
            return Outcome(followUp: true)

        case let .done(callID, summary):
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
            host.log("done: \(summary)")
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
        guard let kf = host.latestKeyframe(after: since), let id = kf.keyframeID else {
            return (expect == nil ? text : text + " · no visible change", false)
        }
        guard let read = await host.screenRead(id, timeout: expect == nil ? 0.05 : 0.8) else { return (text, false) }
        if expect == nil, read.modal >= 0.85 {
            return (text + " · STOPPED: a dialog or menu opened; see f\(id)", true)
        }
        if let p = read.expectMet, p < 0.35 {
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
        case .openApp, .openURL: 3.0
        case .press, .click, .clickElement, .key, .setValue: 0.6
        case .select: 0.3
        case .dragElements: 0.8
        case let .type(_, _, submit): submit ? 0.6 : nil
        case .scroll, .moveTo, .drag: nil
        }
    }
}
