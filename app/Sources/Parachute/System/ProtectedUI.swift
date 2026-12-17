import AppKit
import ParachuteKit

/// macOS security and permission UI the agent must never operate (it would be granting itself
/// access or typing into a password prompt).
enum ProtectedUI {
    static let bundleIDs: Set<String> = [
        "com.apple.UserNotificationCenter", "com.apple.SecurityAgent", "com.apple.loginwindow",
        "com.apple.coreautha", "com.apple.CoreServicesUIAgent", "com.apple.LocalAuthentication.UIAgent",
    ]

    static func isProtected(pid: pid_t) -> Bool {
        guard let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return false }
        return bundleIDs.contains(id)
    }

    /// Whether `action` would land on protected UI: the frontmost app for keyboard input and
    /// presses, the app under the point for pointer actions.
    @MainActor static func blocks(_ action: Action) -> Bool {
        if let front = NSWorkspace.shared.frontmostApplication, isProtected(pid: front.processIdentifier) {
            switch action {
            case .press, .setValue, .click, .clickElement, .select, .type, .key, .drag, .dragElements: return true
            default: break
            }
        }
        let point: CGPoint? = switch action {
        case let .click(x, y, _, _): CGPoint(x: x, y: y)
        case let .drag(fx, fy, _, _): CGPoint(x: fx, y: fy)
        default: nil
        }
        guard let point else { return false }
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &el) == .success,
              let el else { return false }
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        return isProtected(pid: pid)
    }
}

extension Action {
    /// Acts on an element of the UI graph by id.
    var targetsElement: Bool {
        switch self {
        case .press, .setValue, .clickElement, .select, .dragElements: true
        case let .type(_, into, _): into != nil
        default: false
        }
    }
}
