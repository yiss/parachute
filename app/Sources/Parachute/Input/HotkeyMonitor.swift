import AppKit
import Carbon.HIToolbox

/// Global hotkeys, from a session event tap:
/// - **Right ⌘ tapped on its own** (pressed and released within 0.4 s, nothing else in between):
///   open a session, or close the open one. Nothing else uses a lone right ⌘, so it can't clash
///   with app or system shortcuts (macOS keeps 🌐/fn combinations for itself).
/// - **Esc Esc** (within 0.5 s): stop the agent.
@MainActor
final class HotkeyMonitor {
    var onToggleSession: (() -> Void)?
    var onEscEsc: (() -> Void)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var rightCommandDown: Date?
    private var lastEsc: Date?

    func start() {
        stop()
        var mask: CGEventMask = 0
        for t in [CGEventType.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel] {
            mask |= 1 << t.rawValue
        }
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.handle(type: type, event: event) }
            return Unmanaged.passUnretained(event)
        }
        // Listen-only: the tap never holds up or swallows input.
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                          eventsOfInterest: mask, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            AppLog.write("hotkey: event tap unavailable (accessibility trusted: \(AXIsProcessTrusted()))")
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        AppLog.write("hotkey: right ⌘ tap installed")
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
    }

    private func handle(type: CGEventType, event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        case .flagsChanged:
            if event.getIntegerValueField(.eventSourceUserData) == Executor.marker { return }
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let others: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskSecondaryFn, .maskAlphaShift]
            if code == Int64(kVK_RightCommand) {
                if event.flags.contains(.maskCommand) {
                    // Pressed alone (no other modifier held, left ⌘ not down).
                    rightCommandDown = event.flags.isDisjoint(with: others) && !leftCommandDown ? .now : nil
                } else {
                    if let down = rightCommandDown, Date.now.timeIntervalSince(down) < 0.4 {
                        AppLog.write("hotkey: right ⌘")
                        onToggleSession?()
                    }
                    rightCommandDown = nil
                }
            } else {
                if code == Int64(kVK_Command) { leftCommandDown = event.flags.contains(.maskCommand) }
                rightCommandDown = nil
            }
        case .keyDown:
            rightCommandDown = nil
            // Ignore Parachute's own synthetic keystrokes.
            if event.getIntegerValueField(.eventSourceUserData) == Executor.marker { return }
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if code == Int64(kVK_Escape), event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                if let last = lastEsc, Date.now.timeIntervalSince(last) < 0.5 {
                    lastEsc = nil
                    onEscEsc?()
                } else {
                    lastEsc = .now
                }
            }
        default:
            // A click or scroll while ⌘ is held is a ⌘-click, not a tap.
            rightCommandDown = nil
        }
    }

    private var leftCommandDown = false
}

/// Detects real (non-synthetic) user input while the agent is acting, so the human always wins.
@MainActor
final class HumanOverrideMonitor {
    var onOverride: (() -> Void)?
    var armed = false

    private var monitors: [Any] = []
    private var lastAgentMove = Date.distantPast
    private var accumulated: CGFloat = 0

    func noteAgentInput() { lastAgentMove = .now }

    func restart() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        start()
    }

    func start() {
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown, .leftMouseDragged]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
        }) { monitors.append(m) }
    }

    private func handle(_ e: NSEvent) {
        guard armed else { return }
        if let cg = e.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == Executor.marker { return }
        switch e.type {
        case .mouseMoved, .leftMouseDragged:
            // Ignore tiny jitter and the echo of our own warps.
            if Date.now.timeIntervalSince(lastAgentMove) < 0.05 { return }
            accumulated += abs(e.deltaX) + abs(e.deltaY)
            if accumulated > 12 { accumulated = 0; onOverride?() }
        case .keyDown:
            // Esc is handled by the hotkey monitor.
            if e.keyCode == UInt16(kVK_Escape) { return }
            onOverride?()
        default:
            onOverride?()
        }
    }
}
