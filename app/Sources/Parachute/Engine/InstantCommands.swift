import AppKit
import ParachuteKit

/// Requests that need no model: "scroll down", "next tab", "zoom in", "press command t",
/// "open Safari", "again". They run locally in milliseconds; anything else goes to the model.
/// Only short, unambiguous phrasings match, so a real request is never cut short.
enum InstantCommands {
    struct Match {
        var actions: [Action]
        var label: String
        /// For "again" / "a little more" after a scroll.
        var scroll: Double?
    }

    /// The last instant scroll (screen pages, >0 down) and when it ran.
    struct LastScroll { var dy: Double; var at: Date }

    @MainActor
    static func match(_ utterance: String, scrollAt point: CGPoint, last: LastScroll?) -> Match? {
        let t = normalize(utterance)
        guard !t.isEmpty, t.split(separator: " ").count <= 6 else { return nil }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let browser = Executor.browserIDs.contains(front)

        func key(_ combo: String, _ label: String) -> Match { Match(actions: [.key(combo: combo)], label: label) }
        func scroll(_ dy: Double) -> Match {
            Match(actions: [.scroll(x: point.x, y: point.y, dx: 0, dy: dy)], label: dy < 0 ? "Scrolling up" : "Scrolling down", scroll: dy)
        }

        // Scrolling.
        let amounts: [String: Double] = ["": 0.8, " a bit": 0.35, " a little": 0.35, " a little bit": 0.35, " a lot": 2.0, " more": 0.8]
        for (dir, sign) in [("down", 1.0), ("up", -1.0)] {
            for (suffix, size) in amounts where t == "scroll \(dir)\(suffix)" || t == "page \(dir)\(suffix)" {
                return scroll(sign * (t.hasPrefix("page") ? 1.0 : size))
            }
        }
        if let last, Date().timeIntervalSince(last.at) < 15 {
            if ["again", "more", "keep scrolling", "scroll more", "once more"].contains(t) { return scroll(last.dy) }
            if ["a little more", "a bit more", "little more", "bit more"].contains(t) { return scroll(last.dy / 2) }
        }

        // Keys that mean the same in every app.
        switch t {
        case "next tab": return key("ctrl+tab", "Next tab")
        case "previous tab", "last tab", "prev tab": return key("ctrl+shift+tab", "Previous tab")
        case "zoom in": return key("cmd+=", "Zooming in")
        case "zoom out": return key("cmd+-", "Zooming out")
        case "reset zoom", "actual size": return key("cmd+0", "Actual size")
        case "undo", "undo that": return key("cmd+z", "Undo")
        case "redo": return key("cmd+shift+z", "Redo")
        case "select all": return key("cmd+a", "Selecting all")
        case "copy", "copy that": return key("cmd+c", "Copying")
        case "paste", "paste it", "paste that": return key("cmd+v", "Pasting")
        default: break
        }
        // Browser navigation (elsewhere these keys mean other things).
        if browser {
            switch t {
            case "go back", "back": return key("cmd+[", "Going back")
            case "go forward", "forward": return key("cmd+]", "Going forward")
            case "reload", "refresh", "reload the page", "refresh the page", "reload page", "refresh page": return key("cmd+r", "Reloading")
            case "new tab", "open a new tab", "open new tab": return key("cmd+t", "New tab")
            case "close tab", "close this tab", "close the tab": return key("cmd+w", "Closing the tab")
            default: break
            }
        }

        // "press command shift t", "press return".
        if t.hasPrefix("press "), let combo = keyCombo(String(t.dropFirst(6))) {
            return key(combo, "Pressing " + (KeyCombo(combo)?.symbols ?? combo))
        }

        // "open Safari" — only an app that exists, so "open the first video" still goes to the model.
        if t.hasPrefix("open ") || t.hasPrefix("launch ") || t.hasPrefix("start ") {
            var name = String(t.drop(while: { $0 != " " }).dropFirst())
            for article in ["the ", "my "] where name.hasPrefix(article) { name.removeFirst(article.count) }
            if name.hasSuffix(" app") { name.removeLast(4) }
            let display = name.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
            if !name.isEmpty, name.split(separator: " ").count <= 3, Executor.appURL(display) != nil || Executor.appURL(name) != nil {
                return Match(actions: [.openApp(name: Executor.appURL(display) != nil ? display : name)], label: "Opening \(display)")
            }
        }
        return nil
    }

    /// Lowercase, no punctuation, without "hey Parachute", "can you", "please", "for me".
    static func normalize(_ s: String) -> String {
        var t = s.lowercased()
        t = String(t.map { ".,!?…;:\"“”".contains($0) ? " " : $0 })
        t = t.split(separator: " ").joined(separator: " ")
        let prefixes = ["hey parachute ", "parachute ", "ok ", "okay ", "now ", "can you ", "could you ", "would you ", "will you ",
                        "please ", "just ", "and "]
        var changed = true
        while changed {
            changed = false
            for p in prefixes where t.hasPrefix(p) { t.removeFirst(p.count); changed = true }
        }
        for s in [" please", " for me", " now"] where t.hasSuffix(s) { t.removeLast(s.count) }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// "command shift t" → "cmd+shift+t"; nil unless every word is a key.
    static func keyCombo(_ words: String) -> String? {
        let names: [String: String] = [
            "command": "cmd", "cmd": "cmd", "shift": "shift", "option": "option", "alt": "option", "control": "ctrl", "ctrl": "ctrl",
            "return": "return", "enter": "return", "escape": "esc", "esc": "esc", "space": "space", "spacebar": "space", "tab": "tab",
            "delete": "delete", "backspace": "delete", "up": "up", "down": "down", "left": "left", "right": "right",
            "plus": "=", "minus": "-",
        ]
        let parts = words.replacingOccurrences(of: "+", with: " ").split(separator: " ").map(String.init).filter { $0 != "and" && $0 != "key" }
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var out: [String] = []
        for p in parts {
            if let n = names[p] { out.append(n) } else if p.count == 1 { out.append(p) } else { return nil }
        }
        guard let last = out.last, KeyCodes.code(for: last) != nil else { return nil }
        return out.joined(separator: "+")
    }
}
