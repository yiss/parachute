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

    @MainActor static var desktopAvailable: Bool {
        guard !ScreenLock.isLocked, let front = NSWorkspace.shared.frontmostApplication else { return false }
        return !isProtected(pid: front.processIdentifier)
    }

    /// Whether `action` would land on protected UI: the frontmost app for keyboard input and
    /// presses, the app under the point for pointer actions.
    @MainActor static func blocks(_ action: Action) -> Bool {
        guard desktopAvailable else { return true }
        switch action {
        case let .click(x, y, _, _), let .scroll(x, y, _, _), let .moveTo(x, y): return blocks(point: CGPoint(x: x, y: y))
        case let .drag(fx, fy, tx, ty): return blocks(point: CGPoint(x: fx, y: fy)) || blocks(point: CGPoint(x: tx, y: ty))
        default: return false
        }
    }

    static func blocks(point: CGPoint) -> Bool {
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &el) == .success,
              let el else { return true }
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success else { return true }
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
