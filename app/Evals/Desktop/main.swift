// Standalone, disposable AppKit target. No network, disk access or automation of other apps.
// The Parachute app launches this child with private pipes and closes stdin on teardown.
import AppKit

@MainActor final class DropArea: NSView {
    var update: ((String) -> Void)?
    override func draw(_ dirty: NSRect) {
        for (x, name) in [(0, "Source"), (300, "Destination")] {
            let box = NSRect(x: x, y: 0, width: 120, height: 60)
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
            (name as NSString).draw(at: NSPoint(x: x+10,y: 21), withAttributes: [.font:NSFont.systemFont(ofSize: 14), .foregroundColor:NSColor.white])
        }
    }
    override func mouseDown(with event: NSEvent) {
        guard convert(event.locationInWindow, from: nil).x < 120 else { return }
        update?("down")
    }
    override func mouseUp(with event: NSEvent) {
        update?(convert(event.locationInWindow, from: nil).x >= 300 ? "dropped" : "released")
    }
}

@MainActor final class Target: NSObject {
    let window: NSWindow
    let alternate = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 140), styleMask: [.titled], backing: .buffered, defer: false)
    let grid = NSButton(checkboxWithTitle: "Show Grid", target: nil, action: nil)
    let bold = NSButton(checkboxWithTitle: "Bold", target: nil, action: nil)
    let draft = NSTextField(string: "")
    let volume = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    let status = NSTextField(labelWithString: "Waiting")
    let pad = DropArea(frame: NSRect(x: 30, y: 35, width: 420, height: 60))
    var edits = 0
    var submitted = 0

    override init() {
        let frame = (CommandLine.arguments.contains("--secondary") ? NSScreen.screens.dropFirst().first : NSScreen.screens.first)?.visibleFrame ?? .zero
        window = NSWindow(contentRect: NSRect(x: frame.midX-240, y: frame.midY-170, width: 480, height: 340), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        window.title = "Parachute test document"
        alternate.title = "Other test window"
        alternate.center()
        grid.frame = NSRect(x: 30,y: 282,width: 170,height: 30)
        bold.frame = NSRect(x: 240,y: 282,width: 140,height: 30)
        for button in [grid,bold] { button.target = self; button.action = #selector(change) }
        draft.frame = NSRect(x: 30,y: 170,width: 420,height: 30)
        draft.setAccessibilityLabel("Draft")
        draft.placeholderString = "Draft"
        // Count real Return keydowns. NSTextField's target action also fires on focus loss.
        _ = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 123 { MainActor.assumeIsolated { self?.signal("arrow") }; return nil }
            if [36,76].contains(event.keyCode) { MainActor.assumeIsolated { self?.submitted += 1 } }
            return event
        }
        volume.frame = NSRect(x: 120,y: 230,width: 285,height: 24)
        volume.setAccessibilityLabel("Volume")
        let label = NSTextField(labelWithString: "Volume")
        label.frame = NSRect(x: 30,y: 230,width: 85,height: 24)
        status.frame = NSRect(x: 30,y: 117,width: 420,height: 25)
        pad.update = { [weak self] state in
            self?.status.stringValue = state
            self?.signal(state)
        }
        for v in [grid, bold, draft, volume, label, status, pad] as [NSView] { window.contentView?.addSubview(v) }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.setFrameOrigin(NSPoint(x: frame.midX-240, y: frame.midY-186))
        FileHandle.standardInput.readabilityHandler = { [weak self] file in
            let data = file.availableData
            if data.isEmpty { exit(0) }
            Task { @MainActor in
                for command in data { self?.receive(command) }
            }
        }
    }

    @objc func change() { edits += 1 }
    func signal(_ value: String) { FileHandle.standardOutput.write(Data((value+"\n").utf8)) }
    func receive(_ command: UInt8) {
        switch command {
        case 1:
            grid.frame.origin.y -= 57
            signal("moved")
        case 2:
            alternate.makeKeyAndOrderFront(nil)
            signal("switched")
        case 3:
            signal("state:\(grid.state.rawValue):\(bold.state.rawValue):\(Int(volume.doubleValue)):\(draft.stringValue == "River"):\(draft.stringValue.isEmpty):\(edits):\(submitted):\(status.stringValue)")
        default: break
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let target = Target()
withExtendedLifetime(target) { app.run() }
