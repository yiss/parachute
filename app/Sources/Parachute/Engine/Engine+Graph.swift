import CoreGraphics
import Foundation
import ParachuteCore
import ParachuteKit

/// The UI graph in the conversation: full maps or changes, the focused view, other windows.
extension Engine {
    func appendAX(_ ax: AXSnapshot) -> Bool {
        lastAX = ax
        // The user's notes for this app, once per conversation.
        if !notesSent.contains(ax.app), let notes = AppNotes.notes(for: ax.app) {
            notesSent.insert(ax.app)
            conversation.appendNote("[notes from the user for \(ax.app)] \(notes)")
        }
        recordGraphChanges(from: lastAXSent, to: ax)
        // Big windows: what the task needs in full, the rest collapsed per container.
        let full = Prompt.renderAXFocused(ax, targets: focusTargets())
        var changed = true
        if let prev = lastAXSent, diffsSinceFull < 5, let diff = Prompt.renderAXDiff(from: prev, to: ax),
           diff.count * 10 < full.count * 6 {
            conversation.appendNote(diff)
            changed = diff != "[ax] unchanged"
            if changed { diffsSinceFull += 1 }
        } else {
            if let prev = lastAXSent { changed = Prompt.renderAX(prev) != Prompt.renderAX(ax) }
            conversation.appendNote(full)
            diffsSinceFull = 0
        }
        lastAXSent = ax
        return changed
    }

    func appendOtherWindows() {
        let windows = WindowList.current().filter { !$0.focused && !$0.title.isEmpty }.prefix(6)
        let line = windows.map { "\($0.app) — “\($0.title.prefix(60))”" }.joined(separator: " · ")
        guard line != lastOtherWindows else { return }
        lastOtherWindows = line
        if !line.isEmpty { conversation.appendNote("[other windows] " + line) }
    }

    func recordGraphChanges(from old: AXSnapshot?, to new: AXSnapshot) {
        guard let old, old.pid == new.pid, old.windowTitle == new.windowTitle else { graphChangeFrames = []; return }
        let before = Dictionary(old.elements.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var frames: [CGRect] = []
        for e in new.elements {
            if let b = before[e.id] {
                if b.label != e.label || b.value != e.value || b.range != e.range || b.enabled != e.enabled || b.focused != e.focused || b.frame != e.frame {
                    frames += [e.frame, b.frame]
                }
            } else {
                frames.append(e.frame)
            }
        }
        let now = Set(new.elements.map(\.id))
        frames += old.elements.filter { !now.contains($0.id) }.map(\.frame)
        graphChangeFrames = frames.filter { $0.width > 1 && $0.height > 1 }
    }

    /// Every change region is (almost) entirely covered by graph elements that changed: the text
    /// already tells the model what happened, so the image can stay home.
    func explainedByGraph(_ f: CapturedFrame, read: ScreenRead?) -> Bool {
        guard !f.full, !f.regions.isEmpty, !graphChangeFrames.isEmpty else { return false }
        if let read, read.modal >= 0.6 || read.error >= 0.6 { return false }
        let changed = graphChangeFrames
        for rect in changeRects(f) {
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
