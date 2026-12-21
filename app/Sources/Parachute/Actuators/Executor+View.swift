import AppKit
import ParachuteKit

extension Executor {
    static func supportsViewText(_ text: String) -> Bool {
        (1...64).contains(text.count) && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || " -.,".contains($0)) }
    }
    /// Translate a window capture (top left origin) to native events inside a specific view.
    /// Never fall back to the system event queue when a target disappears.
    func performInView(_ action: Action, view: NSView, fast: Bool, active: () -> Bool) async -> Bool {
        guard let window = view.window, active() else { return false }
        func point(_ x: Double, _ y: Double) -> CGPoint? {
            let p = CGPoint(x: x, y: window.frame.height - y)
            return x.isFinite && y.isFinite && view.bounds.contains(view.convert(p, from: nil)) ? p : nil
        }
        func mouse(_ type: NSEvent.EventType, at p: CGPoint, count: Int = 1) -> Bool {
            guard let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseUp ? 0 : 1) else { return false }
            switch type {
            case .mouseMoved: view.mouseMoved(with: e)
            case .leftMouseDown: view.mouseDown(with: e)
            case .leftMouseDragged: view.mouseDragged(with: e)
            case .leftMouseUp: view.mouseUp(with: e)
            default: return false
            }
            return true
        }
        func character(_ name: String) -> Bool {
            let special = ["return": "\r", "enter": "\r", "esc": "\u{1b}", "escape": "\u{1b}", "space": " ", "delete": "\u{8}", "backspace": "\u{8}"]
            let letter = special[name] ?? name
            let key = name == " " ? "space" : name.lowercased()
            guard letter.count == 1, let code = KeyCodes.code(for: key) else { return false }
            for type: NSEvent.EventType in [.keyDown, .keyUp] {
                guard let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: letter == letter.lowercased() ? [] : [.shift],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code) else { return false }
                // WebKit can return an unhandled key to the app's local monitor. cgEvent
                // is a copy, so dispatch the event reconstructed from the tagged copy.
                guard let cg = e.cgEvent else { return false }
                cg.setIntegerValueField(.eventSourceUserData, value: Self.marker)
                guard let tagged = NSEvent(cgEvent: cg), tagged.windowNumber == window.windowNumber,
                      tagged.characters == letter, tagged.keyCode == code else { return false }
                if type == .keyDown { view.keyDown(with: tagged) } else { view.keyUp(with: tagged) }
            }
            return true
        }
        switch action {
        case let .click(x, y, .left, count):
            guard let p = point(x, y), (1...2).contains(count) else { return false }
            CommandTiming.current?.markDispatch()
            guard mouse(.mouseMoved, at: p) else { return false }
            for index in 1...count {
                guard active(), mouse(.leftMouseDown, at: p, count: index), mouse(.leftMouseUp, at: p, count: index) else { return false }
            }
        case let .drag(x, y, x2, y2):
            guard let a = point(x, y), let b = point(x2, y2) else { return false }
            CommandTiming.current?.markDispatch()
            guard mouse(.mouseMoved, at: a), mouse(.leftMouseDown, at: a) else { return false }
            var last = a
            defer { _ = mouse(.leftMouseUp, at: last) }
            let n = max(4, min(fast ? 16 : 36, Int(hypot(b.x-a.x, b.y-a.y) / (fast ? 12 : 7))))
            for i in 1...n {
                try? await Task.sleep(for: .milliseconds(fast ? 3 : 5))
                let t = Double(i) / Double(n)
                let next = CGPoint(x: a.x + t * (b.x-a.x), y: a.y + t * (b.y-a.y))
                guard active(), mouse(.leftMouseDragged, at: next) else { return false }
                last = next
            }
        case .key(let key):
            guard !key.contains("+"), !key.contains(" ") else { return false }
            CommandTiming.current?.markDispatch()
            guard character(key.lowercased()) else { return false }
        case .type(let text, nil, false):
            guard Self.supportsViewText(text) else { return false }
            CommandTiming.current?.markDispatch()
            for letter in text {
                guard active(), character(String(letter)) else { return false }
                try? await Task.sleep(for: .milliseconds(12))
            }
        default: return false
        }
        try? await Task.sleep(for: .milliseconds(fast ? 45 : 75))
        return true
    }
}
