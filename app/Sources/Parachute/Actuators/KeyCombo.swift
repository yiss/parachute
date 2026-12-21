import CoreGraphics

/// A key combination as the model writes it: modifier names and a key joined by "+"
/// ("cmd+shift+t", "return", "ctrl+cmd+n").
struct KeyCombo: Equatable {
    enum Modifier: Hashable, CaseIterable {
        case control, option, shift, command, function

        /// "cmd", "command", "⌘"… nil for anything that isn't a modifier.
        init?(name: String) {
            switch name.lowercased() {
            case "cmd", "command", "⌘", "meta", "super": self = .command
            case "shift", "⇧": self = .shift
            case "alt", "option", "opt", "⌥": self = .option
            case "ctrl", "control", "⌃": self = .control
            case "fn": self = .function
            default: return nil
            }
        }

        var flag: CGEventFlags {
            switch self {
            case .command: .maskCommand
            case .shift: .maskShift
            case .option: .maskAlternate
            case .control: .maskControl
            case .function: .maskSecondaryFn
            }
        }

        var symbol: String {
            switch self {
            case .command: "⌘"
            case .shift: "⇧"
            case .option: "⌥"
            case .control: "⌃"
            case .function: "fn "
            }
        }
    }

    /// The key, lowercased ("t", "return", "left").
    let key: String
    let modifiers: Set<Modifier>

    /// nil when there is no key, or a part before the key isn't a modifier.
    init?(_ combo: String) {
        let parts = combo.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let key = parts.last, !key.isEmpty else { return nil }
        var modifiers: Set<Modifier> = []
        for name in parts.dropLast() {
            guard let m = Modifier(name: name) else { return nil }
            modifiers.insert(m)
        }
        self.key = key
        self.modifiers = modifiers
    }

    var flags: CGEventFlags { Self.flags(modifiers) }

    /// The combos of a `key` action, pressed in order ("down left down" → three).
    static func sequence(_ combos: String) -> [String] {
        combos.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Length of the shortest unit `keys` repeats (the whole sequence when it doesn't repeat).
    static func cycleLength(_ keys: [String]) -> Int {
        guard keys.count > 1 else { return 1 }
        for n in 1...keys.count / 2 where keys.count % n == 0 {
            if (0..<keys.count).allSatisfy({ keys[$0] == keys[$0 % n] }) { return n }
        }
        return keys.count
    }

    /// "↓ ← ×10", "↓ → ↓ ←", "⌘T": a sequence as the HUD shows it.
    static func label(_ combos: String) -> String {
        let keys = sequence(combos)
        let symbols = keys.map { KeyCombo($0)?.symbols ?? $0 }
        guard keys.count > 1 else { return symbols.first ?? combos }
        let n = cycleLength(keys)
        if n < keys.count { return symbols.prefix(n).joined(separator: " ") + " ×\(keys.count / n)" }
        return keys.count <= 6 ? symbols.joined(separator: " ") : symbols.prefix(5).joined(separator: " ") + " … (\(keys.count) keys)"
    }

    /// "⇧⌘T", "Return", "⌘←": modifiers in the order macOS menus show them.
    var symbols: String {
        let names = ["return": "Return", "enter": "Return", "esc": "Esc", "escape": "Esc", "space": "Space", "tab": "Tab",
                     "delete": "Delete", "backspace": "Delete", "left": "←", "right": "→", "up": "↑", "down": "↓"]
        let mods = Modifier.allCases.filter(modifiers.contains).map(\.symbol).joined()
        return mods + (names[key] ?? key.uppercased())
    }

    static func flags(_ modifiers: Set<Modifier>) -> CGEventFlags {
        modifiers.reduce(into: CGEventFlags()) { $0.insert($1.flag) }
    }

    /// Modifier names held during a click or drag ("cmd", "shift"); unknown names are ignored.
    static func flags(names: [String]) -> CGEventFlags {
        flags(Set(names.compactMap(Modifier.init(name:))))
    }
}
