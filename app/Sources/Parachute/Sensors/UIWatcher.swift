import AppKit
import ApplicationServices
import ParachuteKit

/// Event-driven view of the frontmost app: an `AXObserver` on whichever app is in front (it follows
/// app switches) records every UI change — windows, sheets, focus, values, layout, page loads — so
/// the session knows *when* the UI reacted instead of sleeping, and can keep its accessibility map
/// fresh in the background.
@MainActor
final class UIWatcher {
    /// Host-clock time of the latest event.
    private(set) var lastEvent: Double = 0
    /// Incremented on every event (cheap "did anything change since…" check).
    private(set) var generation: UInt64 = 0
    /// Called (debounced by the receiver) after events.
    var onChange: (() -> Void)?
    /// The latest new window or sheet (a dialog, an alert, a save panel): host time and kind.
    private(set) var lastStructural: (time: Double, kind: String)?

    private var observer: AXObserver?
    private var pid: pid_t = 0
    private var activation: NSObjectProtocol?

    private static let notifications: [String] = [
        kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXWindowCreatedNotification,
        kAXSheetCreatedNotification, kAXFocusedUIElementChangedNotification, kAXValueChangedNotification,
        kAXTitleChangedNotification, kAXLayoutChangedNotification, kAXUIElementDestroyedNotification,
        kAXCreatedNotification, kAXMenuOpenedNotification, kAXMenuClosedNotification,
        kAXSelectedChildrenChangedNotification, kAXSelectedTextChangedNotification, "AXLoadComplete",
    ]

    func start() {
        guard activation == nil else { return }
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                self?.attach(pid)
                self?.bump()
            }
        }
        attach(NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }

    func stop() {
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        detach()
    }

    private func bump() {
        lastEvent = HostClock.now()
        generation &+= 1
        onChange?()
    }

    private func attach(_ pid: pid_t?) {
        guard let pid, pid != self.pid || observer == nil, pid != getpid() else { return }
        detach()
        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon else { return }
            let watcher = Unmanaged<UIWatcher>.fromOpaque(refcon).takeUnretainedValue()
            let name = notification as String
            MainActor.assumeIsolated {
                if name == kAXSheetCreatedNotification { watcher.lastStructural = (HostClock.now(), "sheet") }
                if name == kAXWindowCreatedNotification { watcher.lastStructural = (HostClock.now(), "window") }
                watcher.bump()
            }
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created else { return }
        self.pid = pid
        // Registering is one IPC call per notification; an app that is still launching (or showing
        // a first-run sheet) can take seconds to answer each. Off the main thread, briefly bounded.
        nonisolated(unsafe) let observer = created
        let refcon = UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        DispatchQueue.global(qos: .userInitiated).async {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            let ref = UnsafeMutableRawPointer(bitPattern: refcon)
            for n in Self.notifications { AXObserverAddNotification(observer, app, n as CFString, ref) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.pid == pid, self.observer == nil else { return }
                    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                    self.observer = observer
                }
            }
        }
    }

    private func detach() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil
        pid = 0
    }
}
