import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ParachuteCore
import ParachuteKit
#if PARACHUTE_LOCAL_EVAL
import CoreTestKit
#endif

/// Executes agent actions on the user's Mac.
@MainActor
final class Executor {
    /// Tag on every synthetic event so the human-override monitor can ignore our own input.
    static let marker: Int64 = 0x5041_5241_4348 // "PARACH"
    /// Pause between the keys of a sequence (ms).
    static let keyGap = 40

    /// Pointer speed in points per second when Parachute moves the pointer visibly
    /// (`keepPointer` off); `.infinity` = instant.
    var cursorSpeed: Double = 2600
    /// Called for every pointer position Parachute posts (the override monitor ignores them).
    var onCursorMove: ((CGPoint) -> Void)?
    /// Leave the user's pointer alone: it jumps to the target only for a click, drag or scroll,
    /// and comes straight back.
    var keepPointer = true
    /// Where the user's pointer was before an action took it (restored after the action).
    private var home: CGPoint?
    /// Frames of elements read from the screen (`v` ids), global points.
    var visualFrame: ((String) -> CGRect?)?
    /// Revalidate after every suspension in a multi-event gesture. The host supplies a
    /// focus and lock check; never deliver a trailing click, typed chunk or Return on takeover.
    var inputAllowed: ((pid_t) -> Bool)?
    private var recipient: pid_t?
    private var canSend: Bool {
        guard !Task.isCancelled else { return false }
        guard let inputAllowed else { return true }
        guard let recipient else { return false }
        return inputAllowed(recipient)
    }

    private let ax: AXSnapshotter
    private let source: CGEventSource?

    init(ax: AXSnapshotter) {
        self.ax = ax
        source = CGEventSource(stateID: .privateState)
        source?.userData = Self.marker
    }

    /// A scoped keyboard task has no access to the pointer, shortcuts, text entry or other tools.
    struct ArrowTarget {
        var responder: NSView?
        var limit: Int
        var active: () -> Bool
        var sent: (String) -> Void
        var stop: @MainActor (ArraySlice<String>) async -> Bool
    }

    func perform(_ action: Action, modifiers: [String] = [], until: String? = nil, arrows: ArrowTarget? = nil) async -> (Bool, String) {
        recipient = NSWorkspace.shared.frontmostApplication?.processIdentifier
        defer { returnPointer(); recipient = nil }
        if let arrows {
            guard case let .key(combo) = action, modifiers.isEmpty else { return (false, "Only arrow keys are available") }
            let keys = KeyCombo.sequence(combo)
            guard !keys.isEmpty, keys.allSatisfy({ ["up", "down", "left", "right"].contains($0) }) else { return (false, "Expected plain arrow keys") }
            var sent = 0
            let batch = keys.prefix(arrows.limit)
            for name in batch {
                guard !Task.isCancelled, arrows.active() else { return (false, "input interrupted after \(sent) keys") }
                if await arrows.stop(batch.dropFirst(sent)) { break }
                guard !Task.isCancelled, arrows.active() else { return (false, "input interrupted after \(sent) keys") }
                CommandTiming.current?.markDispatch()
                guard key(name, in: arrows.responder) else { return (false, "could not deliver arrow") }
                arrows.sent(name)
                sent += 1
                try? await Task.sleep(for: .milliseconds(14))
            }
            return (true, "pressed \(sent) of \(keys.count) requested keys; current grid follows")
        }
        guard canSend else { return (false, "Input target unavailable") }
        CommandTiming.current?.markDispatch()
        if case let .key(combo) = action, let until, KeyCombo.sequence(combo).count > 1 {
            return await pressRun(KeyCombo.sequence(combo), until: until)
        }
        return await performAction(action, modifiers: modifiers)
    }

    #if PARACHUTE_LOCAL_EVAL
    /// A fixture binding permits exactly one native operation. Never try a coordinate click after
    /// an ambiguous native response. Only a subsequent live read can confirm success.
    func dispatchLocal(_ binding: LocalBinding) -> AXError {
        let refs = binding.targets.compactMap { ax.element(for: $0.id) }
        guard let element = refs.first, refs.count == binding.targets.count, !Task.isCancelled else { return .invalidUIElement }
        switch binding.evidence {
        case .number(let target, _):
            guard Self.isSettable(element, kAXValueAttribute) else { return .attributeUnsupported }
            CommandTiming.current?.markDispatch()
            return AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, NSNumber(value: target))
        case .selection:
            guard let parent = AXSnapshotter.commonParent(refs), Self.isSettable(parent, kAXSelectedChildrenAttribute) else { return .attributeUnsupported }
            CommandTiming.current?.markDispatch()
            return AXUIElementSetAttributeValue(parent, kAXSelectedChildrenAttribute as CFString, refs as CFArray)
        case .label, .selected, .checked:
            CommandTiming.current?.markDispatch()
            return AXUIElementPerformAction(element, kAXPressAction as CFString)
        case .highlight: return .actionUnsupported
        }
    }
    #endif

    /// Whether `text` shows on screen now (the focused window's graph or its recognised text).
    var textVisible: ((String) async -> Bool)?
    /// Whether the focused display changed since a host time.
    var screenChanged: ((Double) -> Bool)?

    /// A repeated key sequence that runs until `until` shows on screen: checked in the background
    /// after each cycle while the keys go on, so the run never waits for a check. Also stops when a
    /// whole cycle twice leaves the screen as it was (no move left), or when the run is cancelled.
    private func pressRun(_ keys: [String], until: String) async -> (Bool, String) {
        if let bad = keys.first(where: { KeyCombo($0).flatMap { KeyCodes.code(for: $0.key) } == nil }) {
            return (false, "unknown key combo \(bad)")
        }
        let cycle = KeyCombo.cycleLength(keys)
        final class Probe { var running = false; var found = false }
        let probe = Probe()
        var cycleStart = HostClock.now()
        var still = 0
        for (i, k) in keys.enumerated() {
            guard canSend else { return (false, "stopped after \(i) of \(keys.count) keys") }
            if probe.found { return (true, "pressed \(i) keys; “\(until)” is on screen") }
            guard key(k) else { return (false, "key interrupted") }
            try? await Task.sleep(for: .milliseconds(Self.keyGap))
            guard (i + 1) % cycle == 0 else { continue }
            if !probe.running, let textVisible {
                probe.running = true
                Task { @MainActor in
                    let seen = await textVisible(until)
                    probe.found = probe.found || seen
                    probe.running = false
                }
            }
            // A cycle that moved nothing, twice in a row: nothing this sequence can do any more.
            if let screenChanged {
                let changed = screenChanged(cycleStart)
                still = changed ? 0 : still + 1
                cycleStart = HostClock.now()
                if still >= 2 { return (true, "pressed \(i + 1) keys; stopped: the screen stopped changing, “\(until)” not seen") }
            }
        }
        if probe.found { return (true, "pressed \(keys.count) keys; “\(until)” is on screen") }
        let seen = await textVisible?(until) ?? false
        return (true, "pressed \(keys.count) keys; “\(until)” " + (seen ? "is on screen" : "not seen yet"))
    }

    private func performAction(_ action: Action, modifiers: [String]) async -> (Bool, String) {
        let flags = KeyCombo.flags(names: modifiers)
        switch action {
        case let .press(id):
            return await press(id)
        case let .setValue(id, value):
            return await setValue(id, value)
        case let .click(x, y, button, count):
            await moveCursor(to: CGPoint(x: x, y: y))
            guard canSend else { return (false, "interrupted") }
            click(at: CGPoint(x: x, y: y), button: button, count: max(1, count), flags: flags)
            return (true, "clicked")
        case let .clickElement(id, button, count):
            guard let c = center(of: id) else { return (false, "unknown element \(id)") }
            await moveCursor(to: c)
            guard canSend else { return (false, "interrupted") }
            click(at: c, button: button, count: max(1, count), flags: flags)
            return (true, (count > 1 ? "double-clicked " : button == .right ? "right-clicked " : "clicked ") + id)
        case let .moveTo(x, y):
            await moveCursor(to: CGPoint(x: x, y: y))
            return (true, "moved")
        case let .type(text, into, submit):
            if let into, into.hasPrefix("v") {
                let result = await press(into)
                guard result.0 else { return result }
                try? await Task.sleep(for: .milliseconds(80))
            } else if let into {
                guard let el = ax.element(for: into) else { return (false, "unknown element \(into)") }
                if AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) != .success {
                    let result = await press(into)
                    guard result.0 else { return result }
                }
                if el.attribute(kAXFocusedAttribute) as? Bool != true {
                    try? await Task.sleep(for: .milliseconds(60))
                }
                guard el.attribute(kAXFocusedAttribute) as? Bool == true else { return (false, "Cannot confirm the target field has focus") }
            }
            guard canSend, await type(text), canSend else { return (false, "interrupted; check for partial text") }
            if submit, !key("return") { return (false, "submission interrupted") }
            return (true, "typed \(text.count) chars" + (submit ? " and pressed return" : ""))
        case let .key(combo):
            let keys = KeyCombo.sequence(combo)
            if keys.count <= 1 { return key(combo) ? (true, "pressed \(combo)") : (false, "unknown key combo \(combo)") }
            if let bad = keys.first(where: { KeyCombo($0).flatMap { KeyCodes.code(for: $0.key) } == nil }) {
                return (false, "unknown key combo \(bad)")
            }
            // Back to back with a short gap, so apps (and games) register each key; one settle after.
            for (i, k) in keys.enumerated() {
                guard canSend, key(k) else { return (false, "stopped after \(i) of \(keys.count) keys") }
                if i + 1 < keys.count { try? await Task.sleep(for: .milliseconds(Self.keyGap)) }
            }
            return (true, "pressed \(keys.count) keys")
        case let .scroll(x, y, dx, dy):
            await moveCursor(to: CGPoint(x: x, y: y))
            guard canSend else { return (false, "interrupted") }
            scroll(dx: dx, dy: dy)
            return (true, "scrolled")
        case let .drag(fx, fy, tx, ty):
            guard await drag(from: CGPoint(x: fx, y: fy), to: CGPoint(x: tx, y: ty), flags: flags) else { return (false, "drag interrupted") }
            return (true, "dragged")
        case let .select(ids):
            var done = 0
            for (i, id) in ids.enumerated() {
                guard !Task.isCancelled else { return (false, "interrupted") }
                guard let c = center(of: id) else { return (false, "unknown element \(id)" + (done > 0 ? " (selected \(done) before it)" : "")) }
                await moveCursor(to: c)
                guard canSend else { return (false, "selection interrupted") }
                click(at: c, button: .left, count: 1, flags: i == 0 ? [] : .maskCommand)
                done += 1
                if done < ids.count { try? await Task.sleep(for: .milliseconds(40)) }
            }
            return (true, "selected \(done) items")
        case let .dragElements(from, to):
            guard let a = center(of: from) else { return (false, "unknown element \(from)") }
            guard let b = center(of: to) else { return (false, "unknown element \(to)") }
            guard await drag(from: a, to: b, flags: flags) else { return (false, "drag interrupted") }
            return (true, "dragged \(from) onto \(to)")
        case let .openApp(name):
            return await openApp(name)
        case let .openURL(url, app, newTab):
            guard let u = Tools.webURL(url) else { return (false, "bad url") }
            if !newTab, ["http", "https"].contains(u.scheme?.lowercased() ?? ""), let browser = Self.browserInFront(named: app) {
                return await navigateInPlace(u, browser: browser)
            }
            if let app, !app.isEmpty {
                guard let appURL = Self.appURL(app) else { return (false, "app not found: \(app)") }
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                do {
                    _ = try await NSWorkspace.shared.open([u], withApplicationAt: appURL, configuration: config)
                    return (true, "opened \(u.absoluteString) in \(app)")
                } catch {
                    return (false, "failed to open in \(app): \(error.localizedDescription)")
                }
            }
            guard NSWorkspace.shared.open(u) else { return (false, "The browser did not open the URL") }
            return (true, "opened \(u.absoluteString) in the default browser")
        }
    }

    // MARK: - Pointer

    /// Dispatch inside an owned window only, without moving the desktop pointer.
    func clickInView(_ view: NSView, point: CGPoint) -> Bool {
        guard let window = view.window, view.bounds.contains(view.convert(point, from: nil)) else { return false }
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { return false }
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
        return true
    }

    /// Every event carries its modifiers explicitly: an event from our private source otherwise
    /// inherits the modifiers of the previous one, so text typed after ⌘A or ⌃⌘N went out as
    /// ⌘-letters (shortcuts and beeps), and clicks after a ⌘-click stayed ⌘-clicks.
    private func post(_ e: CGEvent?, flags: CGEventFlags = []) {
        guard let e else { return }
        e.flags = flags
        e.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        e.post(tap: .cghidEventTap)
    }

    func currentCursor() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    func moveCursor(to target: CGPoint) async {
        guard canSend else { return }
        if keepPointer {
            if home == nil { home = currentCursor() }
            post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: target, mouseButton: .left))
            onCursorMove?(target)
            return
        }
        let start = currentCursor()
        let dist = hypot(target.x - start.x, target.y - start.y)
        guard cursorSpeed.isFinite, dist > 4 else {
            post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: target, mouseButton: .left))
            onCursorMove?(target)
            return
        }
        let duration = min(0.9, max(0.12, dist / cursorSpeed))
        let steps = max(8, Int(duration * 120))
        // Slight arc, like a hand.
        let ctrl = CGPoint(x: (start.x + target.x) / 2 + (target.y - start.y) * 0.1, y: (start.y + target.y) / 2 - (target.x - start.x) * 0.1)
        for i in 1...steps {
            guard canSend else { return }
            let t = Motion.easeInOut(Double(i) / Double(steps)), u = 1 - t
            let p = CGPoint(x: u * u * start.x + 2 * u * t * ctrl.x + t * t * target.x,
                            y: u * u * start.y + 2 * u * t * ctrl.y + t * t * target.y)
            post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
            onCursorMove?(p)
            try? await Task.sleep(for: .microseconds(Int(duration / Double(steps) * 1_000_000)))
        }
    }

    /// Centre of an element of the UI graph, in global points.
    private func center(of id: String) -> CGPoint? {
        if id.hasPrefix("v") { return visualFrame?(id).map { CGPoint(x: $0.midX, y: $0.midY) } }
        return ax.element(for: id)?.frame.map { CGPoint(x: $0.midX, y: $0.midY) }
    }

    /// Puts the user's pointer back where it was before the action borrowed it.
    private func returnPointer() {
        guard let h = home else { return }
        home = nil
        guard canSend else { return }
        post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: h, mouseButton: .left))
    }

    private func click(at p: CGPoint, button: MouseButton, count: Int, flags: CGEventFlags = []) {
        let (down, up, btn): (CGEventType, CGEventType, CGMouseButton) = switch button {
        case .left: (.leftMouseDown, .leftMouseUp, .left)
        case .right: (.rightMouseDown, .rightMouseUp, .right)
        case .middle: (.otherMouseDown, .otherMouseUp, .center)
        }
        for n in 1...count {
            let d = CGEvent(mouseEventSource: source, mouseType: down, mouseCursorPosition: p, mouseButton: btn)
            d?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            let u = CGEvent(mouseEventSource: source, mouseType: up, mouseCursorPosition: p, mouseButton: btn)
            u?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            post(d, flags: flags); post(u, flags: flags)
        }
    }

    /// `dx`/`dy` are in screen pages (0.8 of the height/width of the screen under the cursor).
    private func scroll(dx: Double, dy: Double) {
        let at = currentCursor()
        let screen = NSScreen.screens.first { NSMouseInRect(NSPoint(x: at.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - at.y), $0.frame, false) } ?? NSScreen.main
        let size = screen?.frame.size ?? CGSize(width: 1440, height: 900)
        var remY = (dy * size.height * 0.8).rounded(), remX = (dx * size.width * 0.8).rounded()
        // Large deltas in steps: some apps clamp a single wheel event.
        while remY != 0 || remX != 0 {
            let sy = max(-400, min(400, remY)), sx = max(-400, min(400, remX))
            post(CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(-sy), wheel2: Int32(-sx), wheel3: 0))
            remY -= sy; remX -= sx
        }
    }

    /// Press, hold, move, hover over the target, release: drag-and-drop targets (Finder folders,
    /// list rows) only accept a drop after the pointer has rested on them.
    private func drag(from: CGPoint, to: CGPoint, flags: CGEventFlags = []) async -> Bool {
        func event(_ type: CGEventType, _ p: CGPoint) {
            post(CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left), flags: flags)
        }
        await moveCursor(to: from)
        guard canSend else { return false }
        var last = from
        event(.leftMouseDown, from)
        defer { event(.leftMouseUp, last) }
        try? await Task.sleep(for: .milliseconds(120))
        // Short drags need fewer samples. Keep the hold and drop-target dwell for Finder.
        let distance = hypot(to.x - from.x, to.y - from.y)
        let steps = keepPointer ? Int(min(30, max(10, (distance / 25).rounded(.up)))) : 30
        for i in 1...steps {
            guard canSend else { return false }
            let t = Motion.easeInOut(Double(i) / Double(steps))
            let p = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            last = p
            event(.leftMouseDragged, p)
            onCursorMove?(p)
            try? await Task.sleep(for: .milliseconds(10))
        }
        // Rest on the target (a tiny wiggle keeps the drag session alive) before dropping.
        for dx in [1.0, -1.0, 0.0] {
            try? await Task.sleep(for: .milliseconds(90))
            guard canSend else { return false }
            last = CGPoint(x: to.x + dx, y: to.y)
            event(.leftMouseDragged, last)
        }
        try? await Task.sleep(for: .milliseconds(120))
        return canSend
    }

    // MARK: - AX

    private func press(_ id: String) async -> (Bool, String) {
        // Read from the screen: a real click at its centre.
        if id.hasPrefix("v") {
            guard let c = center(of: id) else { return (false, "\(id) is no longer on screen") }
            await moveCursor(to: c)
            guard canSend else { return (false, "interrupted") }
            click(at: c, button: .left, count: 1)
            return (true, "clicked \(id)")
        }
        guard let el = ax.element(for: id) else { return (false, "unknown element \(id)") }
        let err = AXUIElementPerformAction(el, kAXPressAction as CFString)
        if err == .success { return (true, "pressed \(id)") }
        // A timeout can mean that the press already took effect. Never dispatch it twice.
        guard err == .actionUnsupported else { return (false, "AXPress unconfirmed; inspect current state before continuing") }
        guard let c = center(of: id) else { return (false, "AXPress failed: \(err.rawValue)") }
        await moveCursor(to: c)
        guard canSend else { return (false, "interrupted") }
        click(at: c, button: .left, count: 1)
        return (true, "clicked \(id) (AXPress failed: \(err.rawValue))")
    }

    // MARK: - Keyboard

    private func type(_ text: String) async -> Bool {
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            guard canSend else { return false }
            // Newlines and tabs go through as real keys so editors behave.
            if units[i] == 10 || units[i] == 13 { _ = key("return"); i += 1; continue }
            if units[i] == 9 { _ = key("tab"); i += 1; continue }
            var j = i
            while j < units.count, j - i < 16, units[j] != 10, units[j] != 13, units[j] != 9 { j += 1 }
            // A surrogate pair is one character even at the event size boundary.
            if j < units.count, (0xd800...0xdbff).contains(units[j-1]) { j -= 1 }
            var chunk = Array(units[i..<j])
            let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
            down?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
            up?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            post(down); post(up)
            i = j
            if i < units.count { try? await Task.sleep(for: .milliseconds(4)) }
        }
        return true
    }

    @discardableResult
    func key(_ combo: String, in responder: NSView? = nil) -> Bool {
        guard let combo = KeyCombo(combo), let code = KeyCodes.code(for: combo.key) else { return false }
        if let responder {
            // An app-owned web view receives AppKit events directly. Never post these globally.
            let codes: [String: UInt32] = ["up": 0xf700, "down": 0xf701, "left": 0xf702, "right": 0xf703]
            guard let value = codes[combo.key], let scalar = UnicodeScalar(value), let window = responder.window else { return false }
            let text = String(scalar)
            for type: NSEvent.EventType in [.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [.function, .numericPad],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { return false }
                if type == .keyDown { responder.keyDown(with: event) } else { responder.keyUp(with: event) }
            }
            return true
        }
        guard canSend else { return false }
        let d = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)
        let u = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        post(d, flags: combo.flags); post(u, flags: combo.flags)
        return true
    }

    // MARK: - Apps

    /// The app bundle for a name ("Safari") or bundle id ("com.apple.Safari").
    static func appURL(_ name: String) -> URL? {
        let ws = NSWorkspace.shared
        if name.contains("."), let u = ws.urlForApplication(withBundleIdentifier: name) { return u }
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                    NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"]
        for d in dirs { for c in [name, name.capitalized] {
            let p = "\(d)/\(c).app"
            if FileManager.default.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
        } }
        if let bundle = ws.runningApplications.first(where: { $0.localizedName?.lowercased() == name.lowercased() })?.bundleURL { return bundle }
        return nil
    }

    private func openApp(_ name: String) async -> (Bool, String) {
        let ws = NSWorkspace.shared
        let url = Self.appURL(name)
        if url == nil, let running = ws.runningApplications.first(where: { $0.localizedName?.lowercased() == name.lowercased() }) {
            running.activate()
            return (true, "activated \(name)")
        }
        guard let url else { return (false, "app not found: \(name)") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            _ = try await ws.openApplication(at: url, configuration: config)
            return (true, "opened \(name)")
        } catch {
            return (false, "failed to open \(name): \(error.localizedDescription)")
        }
    }

    // MARK: - Setting values through the UI

    /// Sets a control the way a person would: a slider or progress bar is clicked at the spot for
    /// the value (after hovering, so players show their controls); a checkbox or switch is clicked
    /// if it isn't already right; a text field is filled. Reports the value read back.
    private func setValue(_ id: String, _ value: String) async -> (Bool, String) {
        guard let el = ax.element(for: id) else { return (false, "unknown element \(id)") }
        let role = el.attribute(kAXRoleAttribute) as? String ?? ""
        var lo = Self.number(el.attribute(kAXMinValueAttribute)), hi = Self.number(el.attribute(kAXMaxValueAttribute))
        if lo == nil || hi == nil, let text = el.attribute(kAXValueDescriptionAttribute) as? String, let (_, total) = Self.parseOf(text) {
            lo = 0; hi = total
        }
        if let lo, let hi, hi > lo {
            guard let target = Self.parseValue(value, min: lo, max: hi) else { return (false, "can't read \"\(value)\" as a value between \(lo) and \(hi)") }
            guard target.isFinite, target >= lo, target <= hi else { return (false, "value outside control range") }
            if role == "AXSlider", Self.isSettable(el, kAXValueAttribute) {
                let status = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, NSNumber(value: target))
                if status == .success || status == .cannotComplete {
                    for ms in [0, 16, 32, 48] {
                        if ms != 0 { try? await Task.sleep(for: .milliseconds(ms)) }
                        guard !Task.isCancelled else { return (false, "interrupted") }
                        if let actual = Self.number(el.attribute(kAXValueAttribute)), abs(actual - target) <= (hi - lo) * 0.005 {
                            return (true, "confirmed \(value)")
                        }
                    }
                    return (false, "could not confirm slider value; check current state")
                }
            }
            let fraction = max(0, min(1, (target - lo) / (hi - lo)))
            guard var frame = el.frame, frame.width > 2 else { return (false, "\(id) has no position on screen") }
            // Hover first: video players reveal their controls (and the real bar) on mouse-over.
            await moveCursor(to: CGPoint(x: frame.midX, y: frame.midY))
            try? await Task.sleep(for: .milliseconds(300))
            guard canSend, let currentFrame = el.frame else { return (false, "slider interrupted") }
            frame = currentFrame
            let point = CGPoint(x: frame.minX + fraction * frame.width, y: frame.midY)
            await moveCursor(to: point)
            guard canSend else { return (false, "slider interrupted") }
            click(at: point, button: .left, count: 1)
            var now: Double?
            for delay in [20, 30, 50, 70, 80] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled else { return (false, "interrupted") }
                now = Self.number(el.attribute(kAXValueAttribute))
                if let now, abs(now - target) <= (hi - lo) * 0.02 { break }
            }
            guard let now, abs(now - target) <= (hi - lo) * 0.02 else { return (false, "slider result unverified; inspect current state") }
            return (true, "confirmed \(now)")
        }
        if role == "AXCheckBox" || role == "AXSwitch" || role == "AXRadioButton" {
            guard let want = UIElementInfo.checkedState(value), let state = Self.number(el.attribute(kAXValueAttribute)),
                  state == 0 || state == 1 else { return (false, "unknown switch value or state") }
            let isOn = state == 1
            if want != isOn {
                let result = await press(id)
                guard result.0 else { return result }
                for delay in [0, 16, 32, 48] {
                    if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                    guard canSend else { return (false, "interrupted") }
                    if Self.number(el.attribute(kAXValueAttribute)) == (want ? 1 : 0) { return (true, "confirmed \(value)") }
                }
                return (false, "switch change unverified; inspect current state")
            }
            return (true, "already \(want ? "on" : "off")")
        }
        if Self.isSettable(el, kAXValueAttribute) {
            let status = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, value as CFString)
            guard status == .success || status == .cannotComplete,
                  el.attribute(kAXValueAttribute) as? String == value else { return (false, "field value unverified; inspect current state") }
            return (true, "confirmed field value")
        }
        // A field that refuses AXValue: focus it, select all, type.
        AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        try? await Task.sleep(for: .milliseconds(60))
        guard canSend, el.attribute(kAXFocusedAttribute) as? Bool == true, key("cmd+a"), await type(value),
              el.attribute(kAXValueAttribute) as? String == value else { return (false, "field update interrupted or unverified") }
        return (true, "confirmed field value")
    }

    /// "1:20 of 25:31" → (80, 1531): how players phrase a position in a time range.
    nonisolated static func parseOf(_ text: String) -> (Double, Double)? {
        let parts = text.components(separatedBy: " of ")
        guard parts.count == 2, let a = parseValue(parts[0], min: 0, max: .greatestFiniteMagnitude),
              let b = parseValue(parts[1], min: 0, max: .greatestFiniteMagnitude), b > 0 else { return nil }
        return (a, b)
    }

    /// "1:20" / "1:02:03" (times), "30%", "80s", "12" → a number in min...max.
    nonisolated static func parseValue(_ raw: String, min lo: Double, max hi: Double) -> Double? {
        let v = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if v.hasSuffix("%"), let p = Double(v.dropLast()) { return lo + (hi - lo) * p / 100 }
        if v.contains(":") {
            let parts = v.split(separator: ":").map { Double($0) }
            guard !parts.contains(where: { $0 == nil }) else { return nil }
            return parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
        }
        // "1 Minutes 20 Seconds", "1 hour 2 minutes"
        var spelled = 0.0, matched = false
        for (unit, factor) in [("hour", 3600.0), ("minute", 60.0), ("second", 1.0)] {
            if let r = v.range(of: #"(\d+(\.\d+)?)\s*"# + unit, options: .regularExpression) {
                let digits = v[r].prefix { $0.isNumber || $0 == "." }
                if let n = Double(digits) { spelled += n * factor; matched = true }
            }
        }
        if matched { return spelled }
        if v.hasSuffix("s"), let n = Double(v.dropLast()) { return n }
        if v.hasSuffix("min"), let n = Double(v.dropLast(3).trimmingCharacters(in: .whitespaces)) { return n * 60 }
        return Double(v)
    }

    private static func number(_ ref: CFTypeRef?) -> Double? {
        if let n = ref as? NSNumber { return n.doubleValue }
        if let s = ref as? String { return Double(s) }
        return nil
    }

    private static func isSettable(_ el: AXUIElement, _ name: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(el, name as CFString, &settable) == .success && settable.boolValue
    }

    // MARK: - Browser navigation

    static let browserIDs: Set<String> = ["com.google.Chrome", "com.brave.Browser", "com.apple.Safari", "com.microsoft.edgemac",
                                          "company.thebrowser.Browser", "org.mozilla.firefox", "com.vivaldi.Vivaldi", "com.operasoftware.Opera"]

    /// The browser to navigate in place: the frontmost app if it is a browser (and matches `named`,
    /// when given). Otherwise the URL opens normally, so a page the user isn't looking at is never
    /// replaced.
    static func browserInFront(named: String?) -> NSRunningApplication? {
        guard let front = NSWorkspace.shared.frontmostApplication, let id = front.bundleIdentifier, browserIDs.contains(id) else { return nil }
        if let named, !named.isEmpty {
            let n = named.lowercased(), name = front.localizedName?.lowercased() ?? ""
            guard name == n || id.lowercased() == n || name.contains(n) || n.contains(name) else { return nil }
        }
        return front
    }

    /// Replaces the page in the current tab of the browser window that shows the same site (the
    /// one the user means, even with several windows), through that window's own address field.
    private func navigateInPlace(_ url: URL, browser: NSRunningApplication) async -> (Bool, String) {
        let appEl = AXUIElementCreateApplication(browser.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.3)
        var ref: CFTypeRef?
        AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &ref)
        let windows = (ref as? [AXUIElement]) ?? []
        var focusedRef: CFTypeRef?
        AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &focusedRef)
        let focused = focusedRef.map { $0 as! AXUIElement }
        // Best: the window already showing this page (same host and path, e.g. the same video);
        // then one on the same host; else the focused window.
        let videoID = { (u: URL) in URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value }
        func score(_ w: AXUIElement) -> Int {
            guard let s = Self.pageURL(in: w), let cur = URL(string: s), cur.host() == url.host() else { return 0 }
            guard cur.path == url.path else { return 1 }
            return videoID(cur) == videoID(url) ? 3 : 2
        }
        // No window: a new one with the page (typing into nothing would only beep).
        if windows.isEmpty, let appURL = browser.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            guard (try? await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)) != nil else { return (false, "Browser failed to open the page") }
            return (true, "opened \(url.absoluteString) in a new \(browser.localizedName ?? "browser") window")
        }
        // Reading each window's page is AX work: bounded, so a busy browser can't stall it.
        let deadline = Date().addingTimeInterval(0.4)
        let scored = windows.map { ($0, Date() < deadline ? score($0) : 0) }
        let window = scored.filter { $0.1 > 0 }.max { $0.1 < $1.1 }?.0 ?? focused ?? windows.first
        guard let window else { return (false, "no browser window") }
        if focused.map({ !CFEqual($0, window) }) ?? true {
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            browser.activate()
            try? await Task.sleep(for: .milliseconds(150))
        }
        // That window's own address field, else ⌘L, and only once a text field really has the
        // keyboard: Chrome's New Tab page accepts AX focus on the address bar but keeps the keys on
        // the page, so the address went nowhere and Delete/Return beeped.
        func focusedTextField() -> AXUIElement? {
            var f: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &f) == .success, let f else { return nil }
            let el = f as! AXUIElement
            return ["AXTextField", "AXComboBox", "AXSearchField", "AXTextArea"].contains(el.attribute(kAXRoleAttribute) as? String ?? "") ? el : nil
        }
        guard canSend else { return (false, "navigation interrupted") }
        let address = Self.addressField(in: window)
        if let field = address {
            AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            try? await Task.sleep(for: .milliseconds(60))
        }
        if address == nil || focusedTextField() != address {
            guard key("cmd+l") else { return (false, "navigation interrupted") }
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard let field = focusedTextField(), address == nil || field == address, key("cmd+a") else { return (false, "couldn't put the cursor in the address bar") }
        try? await Task.sleep(for: .milliseconds(30))
        guard focusedTextField() == field, await type(url.absoluteString) else { return (false, "navigation interrupted") }
        try? await Task.sleep(for: .milliseconds(80))
        guard canSend, focusedTextField() == field else { return (false, "address bar lost focus") }
        // Chromium completes inline (the completion is selected after the caret): drop it so
        // exactly this address loads. With nothing selected a delete would only beep.
        if let selected = field.attribute(kAXSelectedTextAttribute) as? String, !selected.isEmpty {
            _ = key("forwarddelete")
        }
        guard key("return") else { return (false, "navigation interrupted") }
        return (true, "opened \(url.absoluteString) in the current tab")
    }

    private static func pageURL(in window: AXUIElement) -> String? {
        var frontier: [(AXUIElement, Int)] = [(window, 0)]
        var i = 0
        while i < frontier.count, i < 400 {
            let (el, d) = frontier[i]; i += 1
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
            if (role as? String) == "AXWebArea" {
                var u: CFTypeRef?
                AXUIElementCopyAttributeValue(el, "AXURL" as CFString, &u)
                return (u as? URL)?.absoluteString ?? (u as? String)
            }
            var kids: CFTypeRef?
            if d < 12, AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids) == .success, let k = kids as? [AXUIElement] {
                frontier += k.map { ($0, d + 1) }
            }
        }
        return nil
    }

    /// The browser's address/search field in `window` (never inside the web page).
    private static func addressField(in window: AXUIElement) -> AXUIElement? {
        var frontier: [(AXUIElement, Int)] = [(window, 0)]
        var i = 0
        while i < frontier.count, i < 400 {
            let (el, d) = frontier[i]; i += 1
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
            let r = role as? String
            if r == "AXWebArea" { continue }
            if r == "AXTextField" || r == "AXComboBox" {
                var desc: CFTypeRef?, ident: CFTypeRef?, title: CFTypeRef?
                AXUIElementCopyAttributeValue(el, kAXDescriptionAttribute as CFString, &desc)
                AXUIElementCopyAttributeValue(el, kAXIdentifierAttribute as CFString, &ident)
                AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &title)
                let text = [desc, ident, title].compactMap { $0 as? String }.joined(separator: " ").lowercased()
                if text.contains("address") || text.contains("search") || text.contains("url") { return el }
            }
            var kids: CFTypeRef?
            if d < 10, AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids) == .success, let k = kids as? [AXUIElement] {
                frontier += k.map { ($0, d + 1) }
            }
        }
        return nil
    }
}

enum KeyCodes {
    static func code(for name: String) -> CGKeyCode? {
        if let c = named[name] { return CGKeyCode(c) }
        if name.count == 1, let c = chars[Character(name)] { return CGKeyCode(c) }
        return nil
    }

    private static let named: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "delete": kVK_Delete,
        "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete, "escape": kVK_Escape, "esc": kVK_Escape,
        "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
        "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
        "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
        "minus": kVK_ANSI_Minus, "equal": kVK_ANSI_Equal, "plus": kVK_ANSI_Equal, "comma": kVK_ANSI_Comma,
        "period": kVK_ANSI_Period, "slash": kVK_ANSI_Slash, "semicolon": kVK_ANSI_Semicolon,
        "quote": kVK_ANSI_Quote, "backslash": kVK_ANSI_Backslash, "grave": kVK_ANSI_Grave,
        "leftbracket": kVK_ANSI_LeftBracket, "rightbracket": kVK_ANSI_RightBracket,
    ]

    private static let chars: [Character: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
        "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
        "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
        "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
        "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
        ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave,
        "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
    ]
}
