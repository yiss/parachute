import AppKit
import ApplicationServices
import ParachuteKit

/// Keystrokes that nothing can take make macOS beep: typing into an app without a window, a
/// shortcut whose menu item is disabled (New Folder with Selection with nothing selected), Return
/// on a Finder desktop with nothing selected. Such keys are refused before they are sent, with
/// a reason the model can act on.
@MainActor
enum KeyboardGuard {
    static func problem(for action: Action) -> String? {
        if case .key(let combo) = action {
            let keys = KeyCombo.sequence(combo)
            if keys.count > 1 {
                // The entire sequence is validated against the same pre-dispatch state. Repeated
                // keys only need one AX/menu inspection per distinct combo.
                var checked: Set<String> = []
                for key in keys where checked.insert(key).inserted {
                    if let error = problem(for: .key(combo: key)) { return error }
                }
                return nil
            }
        }
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return nil }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.3)
        let name = app.localizedName ?? "The app"
        let isFinder = app.bundleIdentifier == "com.apple.finder"
        let windows = (appEl.attribute(kAXWindowsAttribute) as? [AXUIElement])?.count
        let focused = appEl.attribute(kAXFocusedUIElementAttribute).map { $0 as! AXUIElement }
        let focusedRole = focused.flatMap { $0.attribute(kAXRoleAttribute) as? String }
        let editing = focusedRole.map(textRoles.contains) ?? false

        switch action {
        case let .type(_, into, _):
            if into != nil || editing { return nil }
            if isFinder {
                return "refused (would beep): nothing in Finder is being edited. Click a text field first, or use type_text with `into`; to name a new folder, type right after creating it."
            }
            if windows == 0 { return "refused (would beep): \(name) has no open window to type into. Open one first." }
            return nil

        case let .key(combo):
            guard let parsed = KeyCombo(combo) else { return nil }
            let key = parsed.key, mods = parsed.modifiers
            if browsers.contains(app.bundleIdentifier ?? ""), devTools.contains(where: { $0 == (key, mods) }) {
                return "refused: a browser's developer tools are off limits (no scripts); work through the page itself."
            }
            if mods.contains(.command) {
                if let item = menuItem(appEl, key: key, mods: mods), !item.enabled {
                    return "refused (would beep): “\(item.title)” (\(combo)) is unavailable right now" + (isFinder && item.title.localizedCaseInsensitiveContains("selection") ? "; select the files first." : ".")
                }
                return nil
            }
            if editing { return nil }
            if windows == 0, !isFinder {
                return "refused (would beep): \(name) has no open window for \(combo). Open one first."
            }
            if isFinder, ["return", "enter", "delete", "backspace", "space"].contains(key), mods.isEmpty, !hasSelection(focused) {
                return "refused (would beep): nothing is selected in Finder for \(combo). Click a file first."
            }
            return nil

        default:
            return nil
        }
    }

    private static let browsers: Set<String> = ["com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox", "com.microsoft.edgemac",
                                                "company.thebrowser.Browser", "com.brave.Browser"]
    /// Developer tools, the console, the element inspector and the page source.
    private static let devTools: [(String, Set<KeyCombo.Modifier>)] = [
        ("i", [.option, .command]), ("j", [.option, .command]), ("c", [.option, .command]), ("u", [.option, .command]),
        ("c", [.shift, .command]), ("f12", []),
    ]

    private static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField", "AXWebArea"]

    private static func hasSelection(_ el: AXUIElement?) -> Bool {
        guard let el else { return false }
        for a in ["AXSelectedChildren", "AXSelectedRows"] {
            if let items = el.attribute(a) as? [AXUIElement], !items.isEmpty { return true }
        }
        return false
    }

    /// The app's menu item for a ⌘ shortcut (top-level menus only), if it has one.
    private static func menuItem(_ app: AXUIElement, key: String, mods: Set<KeyCombo.Modifier>) -> (title: String, enabled: Bool)? {
        guard key.count == 1, let bar = app.attribute(kAXMenuBarAttribute).map({ $0 as! AXUIElement }) else { return nil }
        // AX modifier mask: 0 = ⌘ alone; +1 ⇧, +2 ⌥, +4 ⌃.
        var want = 0
        if mods.contains(.shift) { want |= 1 }
        if mods.contains(.option) { want |= 2 }
        if mods.contains(.control) { want |= 4 }
        let names = ["AXMenuItemCmdChar", "AXMenuItemCmdModifiers", kAXEnabledAttribute, kAXTitleAttribute] as CFArray
        let deadline = Date().addingTimeInterval(0.25)
        for barItem in (bar.attribute(kAXChildrenAttribute) as? [AXUIElement] ?? []).dropFirst() {
            guard Date() < deadline else { return nil }
            for menu in barItem.attribute(kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                for item in menu.attribute(kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    var values: CFArray?
                    guard AXUIElementCopyMultipleAttributeValues(item, names, [], &values) == .success,
                          let v = values as? [AnyObject], v.count == 4,
                          let char = v[0] as? String, char.lowercased() == key,
                          let m = v[1] as? Int, m & 7 == want, m & 8 == 0 else { continue }
                    return ((v[3] as? String) ?? key, (v[2] as? Bool) ?? true)
                }
            }
        }
        return nil
    }
}
