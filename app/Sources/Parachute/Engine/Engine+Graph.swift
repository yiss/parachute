import CoreGraphics
import Foundation
import ParachuteCore
import ParachuteKit

/// The UI graph in the conversation: full maps or changes, the focused view, other windows.
extension Engine {
    func clearGraph() {
        lastAX = nil; lastAXSent = nil; lastGrid = nil; graphChangeFrames = []; diffsSinceFull = 0
    }

    @discardableResult func appendAX(_ ax: AXSnapshot, request: String? = nil) -> Bool {
        lastAX = ax
        // The user's notes for this app, once per conversation.
        if !notesSent.contains(ax.app), let notes = AppNotes.notes(for: ax.app) {
            notesSent.insert(ax.app)
            conversation.appendNote("[notes from the user for \(ax.app)] \(notes)")
        }
        let view = Prompt.graphView(ax, targets: request.map { FocusTargets([$0]) } ?? focusTargets())
        let update = view.observation(from: lastAXSent, refresh: diffsSinceFull >= 5)
        let changed = lastAXSent?.text != view.text || lastAXSent?.snapshot.elements != view.snapshot.elements
        recordGraphChanges(from: lastAXSent?.snapshot, to: view.snapshot)
        var note = update
        let grid = host?.visibleGrid(in: ax)
        let previous = lastAXSent?.snapshot
        let sameWindow = previous?.pid == ax.pid && previous?.windowID == ax.windowID && previous?.url == ax.url
        if let grid {
            note += "\n" + SlidingGrid.describe(grid, previous: sameWindow ? lastGrid : nil)
        } else if sameWindow, lastGrid != nil {
            note += "\n[grid unavailable; previous cells may be stale]"
        }
        let gridChanged = grid != lastGrid
        lastGrid = grid
        conversation.appendNote(note)
        if update.hasPrefix(view.text) { diffsSinceFull = 0 } else if changed { diffsSinceFull += 1 }
        lastAXSent = view
        return changed || gridChanged
    }

    func appendOtherWindows() {
        let windows = (host?.windows() ?? []).filter { !$0.focused && !$0.title.isEmpty }.prefix(6)
        let line = windows.map { "\($0.app) — “\($0.title.prefix(60))”" }.joined(separator: " · ")
        guard line != lastOtherWindows else { return }
        lastOtherWindows = line
        if !line.isEmpty { conversation.appendNote("[other windows] " + line) }
    }

    func recordGraphChanges(from old: AXSnapshot?, to new: AXSnapshot) {
        guard let old, old.pid == new.pid, old.windowID == new.windowID, old.windowTitle == new.windowTitle, old.url == new.url,
              old.elements.map(\.id) == new.elements.map(\.id) else { graphChangeFrames = []; return }
        var frames: [CGRect] = []
        for (b, e) in zip(old.elements, new.elements) {
            guard b.frame == e.frame, b.depth == e.depth else { graphChangeFrames = []; return }
            if !e.container, e != b, Prompt.elementText(e) != Prompt.elementText(b) { frames.append(e.frame) }
        }
        graphChangeFrames = frames.filter { $0.width > 1 && $0.height > 1 }
    }

    /// Every change region is (almost) entirely covered by graph elements that changed: the text
    /// already tells the model what happened, so the image can stay home.
    func explainedByGraph(_ f: CapturedFrame, read: ScreenRead?) -> Bool {
        guard !f.full, !f.damage.isEmpty, !graphChangeFrames.isEmpty, f.srcSize.width > 0, f.srcSize.height > 0,
              f.regions.allSatisfy({ $0.note == "changed" }) else { return false }
        if let read, read.modal >= 0.6 || read.error >= 0.6 { return false }
        let changed = graphChangeFrames
        for tile in f.damage {
            let rect = tile.applying(CGAffineTransform(scaleX: f.displayFrame.width / f.srcSize.width, y: f.displayFrame.height / f.srcSize.height))
                .offsetBy(dx: f.displayFrame.minX, dy: f.displayFrame.minY)
            guard rect.width > 0, rect.height > 0 else { continue }
            var inside = 0, total = 0
            for i in 0..<12 { for j in 0..<12 {
                let p = CGPoint(x: rect.minX + (Double(i) + 0.5) * rect.width / 12, y: rect.minY + (Double(j) + 0.5) * rect.height / 12)
                total += 1
                if changed.contains(where: { $0.contains(p) }) { inside += 1 }
            } }
            if Double(inside) < Double(total) * 0.85 { return false }
        }
        return true
    }

    /// What the task is looking for right now: the user's words, the open checklist items'
    /// `look_for`, and the expected outcome of the last step.
    func focusTargets() -> FocusTargets {
        var phrases: [String] = []
        if let t = task {
            phrases += t.request.components(separatedBy: " / ").suffix(2)
            for item in t.open.prefix(2) { phrases += item.lookFor.isEmpty ? [item.text] : item.lookFor }
        }
        if let e = lastExpect { phrases.append(e) }
        return FocusTargets(phrases)
    }
}
