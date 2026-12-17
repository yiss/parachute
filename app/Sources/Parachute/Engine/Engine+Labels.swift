import CoreGraphics
import Foundation
import ParachuteCore
import ParachuteKit

/// The one line the HUD shows while an action runs, named after its target in the UI graph.
extension Engine {
    /// The one line shown while an action runs, named after its target in the UI graph:
    /// `Clicking “Play”`, `Setting “Seek slider” to 1:20`, `Typing in “Search”`, `Pressing ⌘L`.
    func describe(_ action: Action, modifiers: [String] = []) -> String {
        func name(_ id: String) -> String? {
            guard let e = lastAX?.elements.first(where: { $0.id == id }) else { return nil }
            var l = e.label.trimmingCharacters(in: .whitespacesAndNewlines)
            // "Play (k)" → "Play": keyboard hints read as noise.
            if let r = l.range(of: #"\s*\([^()]{1,14}\)$"#, options: .regularExpression) { l.removeSubrange(r) }
            if l.isEmpty { return nil }
            return "“" + (l.count > 36 ? String(l.prefix(35)) + "…" : l) + "”"
        }
        switch action {
        case let .press(id): return name(id).map { "Clicking \($0)" } ?? "Clicking"
        case let .setValue(id, value): return name(id).map { "Setting \($0) to \(value)" } ?? "Setting to \(value)"
        case let .click(x, y, _, count):
            // Named after what is under the point: the smallest labelled element holding it.
            let p = CGPoint(x: x, y: y)
            let hit = lastAX?.elements.filter { !$0.label.isEmpty && $0.frame.width > 1 && $0.frame.contains(p) }
                .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
            let n = hit.flatMap { name($0.id) }.map { " " + $0 } ?? ""
            return (count > 1 ? "Opening" : "Clicking") + n
        case let .clickElement(id, button, count):
            let n = name(id).map { " " + $0 } ?? ""
            if count > 1 { return "Opening" + n }
            if button == .right { return "Right-clicking" + n }
            if !modifiers.isEmpty { return "Selecting" + n }
            return "Clicking" + n
        case let .select(ids):
            if ids.count == 1, let n = name(ids[0]) { return "Selecting \(n)" }
            return "Selecting \(ids.count) items"
        case let .dragElements(from, to):
            if let a = name(from), let b = name(to) { return "Moving \(a) to \(b)" }
            return "Dragging"
        case .moveTo: return "Moving"
        case let .type(text, into, submit):
            if let into, let n = name(into) { return (submit ? "Searching in " : "Typing in ") + n }
            let t = text.count > 24 ? String(text.prefix(23)) + "…" : text
            return "Typing “\(t)”"
        case let .key(combo): return "Pressing " + (KeyCombo(combo)?.symbols ?? combo)
        case let .scroll(_, _, _, dy): return dy < 0 ? "Scrolling up" : "Scrolling down"
        case .drag: return "Dragging"
        case let .openApp(app): return "Opening \(app)"
        case let .openURL(url, _, _):
            let host = URL(string: url)?.host() ?? url
            return "Going to " + (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)
        }
    }
}
