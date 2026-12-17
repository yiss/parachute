import AppKit
import SwiftUI

/// Dev only (PARACHUTE_DEV): renders the pill with each Liquid Glass implementation over a vivid
/// backdrop, with the window inactive and active, and captures it — to compare what macOS
/// actually draws.
@MainActor
enum GlassLab {
    private final class LabPanel: NSPanel {
        var keyable = false
        override var canBecomeKey: Bool { keyable }
        override var canBecomeMain: Bool { keyable }
    }

    static func run(to dir: String) async {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        guard let screen = NSScreen.main else { return }
        let size = NSSize(width: 760, height: 470)
        let origin = NSPoint(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.midY - size.height / 2)
        let rect = NSRect(origin: origin, size: size)

        // Backdrop: colour, light and text for the glass to refract.
        let back = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        back.level = .floating
        back.contentView = NSHostingView(rootView: Backdrop())
        back.sharingType = .readOnly
        back.orderFrontRegardless()

        // The pills, in a transparent panel above.
        let panel = LabPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.sharingType = .readOnly
        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 26
        rows.edgeInsets = NSEdgeInsets(top: 34, left: 40, bottom: 34, right: 40)
        rows.addArrangedSubview(row("SwiftUI .regular", swiftUI(clear: false)))
        rows.addArrangedSubview(row("SwiftUI .clear", swiftUI(clear: true)))
        rows.addArrangedSubview(row("AppKit .clear", appKit(.clear)))
        rows.addArrangedSubview(row("AppKit .clear, subdued forced off", appKit(.clear, unsubdued: true)))
        panel.contentView = rows
        panel.orderFrontRegardless()

        try? await Task.sleep(for: .milliseconds(900))
        await ScreenCapture.captureRegion(ScreenGeometry.globalRect(fromCocoa: rect), to: URL(fileURLWithPath: dir).appendingPathComponent("lab-inactive.png"))

        func probe(_ tag: String) {
            for (i, g) in probes.enumerated() {
                let st = ["_subduedState", "_variant", "_subvariant", "_interactionState", "_scrimState"].map { k in "\(k)=\(g.value(forKey: k) ?? "nil")" }
                AppLog.write("glass lab: [\(tag)] probe \(i) " + st.joined(separator: " "))
            }
        }
        probe("inactive")
        // Not key, app not active, but told to draw as active.
        GlassLab.forceActiveAppearance(panel)
        try? await Task.sleep(for: .milliseconds(900))
        AppLog.write("glass lab: forced · key=\(panel.isKeyWindow) appActive=\(NSApp.isActive)")
        await ScreenCapture.captureRegion(ScreenGeometry.globalRect(fromCocoa: rect), to: URL(fileURLWithPath: dir).appendingPathComponent("lab-forced.png"))

        // Key panel, app NOT active (a non-activating panel can be key on its own).
        panel.keyable = true
        panel.makeKey()
        try? await Task.sleep(for: .milliseconds(900))
        AppLog.write("glass lab: key=\(panel.isKeyWindow) appActive=\(NSApp.isActive)")
        await ScreenCapture.captureRegion(ScreenGeometry.globalRect(fromCocoa: rect), to: URL(fileURLWithPath: dir).appendingPathComponent("lab-key-only.png"))

        probe("key")
        // App active, panel NOT key.
        panel.resignKey()
        panel.keyable = false
        NSApp.activate()
        try? await Task.sleep(for: .milliseconds(900))
        AppLog.write("glass lab: key=\(panel.isKeyWindow) appActive=\(NSApp.isActive)")
        await ScreenCapture.captureRegion(ScreenGeometry.globalRect(fromCocoa: rect), to: URL(fileURLWithPath: dir).appendingPathComponent("lab-app-active.png"))

        panel.orderOut(nil)
        back.orderOut(nil)
        NSApp.hide(nil)
        AppLog.write("glass lab: captured to \(dir)")
    }

    /// A bright, soft backdrop (cream curves, like the macOS Tahoe wallpaper) right under the HUD,
    /// for captures that show how the glass reads over light content.
    static func showBackdrop(behind rect: CGRect) -> NSWindow {
        let w = NSWindow(contentRect: ScreenGeometry.cocoaRect(fromGlobal: rect), styleMask: [.borderless], backing: .buffered, defer: false)
        w.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue)
        w.sharingType = .readOnly
        w.contentView = NSHostingView(rootView: ZStack {
            LinearGradient(colors: [Color(red: 0.93, green: 0.89, blue: 0.83), Color(red: 0.62, green: 0.53, blue: 0.45), Color(red: 0.55, green: 0.55, blue: 0.62)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Ellipse().stroke(Color(red: 0.98, green: 0.96, blue: 0.92), lineWidth: 34).frame(width: 520, height: 300).offset(x: -150, y: 40).blur(radius: 1.5)
            Ellipse().stroke(Color(red: 0.97, green: 0.94, blue: 0.88), lineWidth: 20).frame(width: 640, height: 380).offset(x: 160, y: -60).blur(radius: 1)
        })
        w.orderFrontRegardless()
        return w
    }

    /// Private AppKit switches: draw the window (and its glass) as if it were key, without
    /// making it key — so the glass renders with full refraction while keyboard focus stays in
    /// the user's app.
    static func forceActiveAppearance(_ window: NSWindow) {
        for key in ["forceActiveControls", "hasActiveAppearance"] where window.responds(to: NSSelectorFromString("_set" + key.prefix(1).uppercased() + key.dropFirst() + ":")) {
            window.setValue(true, forKey: key)
        }
        // Make the glass views re-read the key state.
        if window.responds(to: NSSelectorFromString("_sendForcedWindowChangedKeyState")) {
            window.perform(NSSelectorFromString("_sendForcedWindowChangedKeyState"))
        }
    }

    private static func row(_ title: String, _ pill: NSView) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        let stack = NSStackView(views: [pill, label])
        stack.orientation = .horizontal
        stack.spacing = 18
        return stack
    }

    private static func swiftUI(clear: Bool, light: Bool = false) -> NSView {
        let view = NSHostingView(rootView: PillContent()
            .glassEffect(clear ? .clear.interactive() : .regular.interactive(), in: .capsule)
            .padding(8))
        if light { view.appearance = NSAppearance(named: .aqua) }
        view.frame.size = view.fittingSize
        return view
    }

    nonisolated(unsafe) static var probes: [NSGlassEffectView] = []

    private static func appKit(_ style: NSGlassEffectView.Style, unsubdued: Bool = false) -> NSView {
        let glass = unsubdued ? UnsubduedGlass() : NSGlassEffectView()
        probes.append(glass)
        glass.style = style
        glass.cornerRadius = 23
        let content = NSHostingView(rootView: PillContent())
        glass.contentView = content
        glass.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            glass.widthAnchor.constraint(equalToConstant: content.fittingSize.width),
            glass.heightAnchor.constraint(equalToConstant: content.fittingSize.height),
        ])
        return glass
    }

    /// mic · waveform · stop, as in the HUD.
    private struct PillContent: View {
        var body: some View {
            HStack(spacing: 2) {
                Image(systemName: "mic.fill").font(.system(size: 15, weight: .medium)).frame(width: 38, height: 38)
                HStack(spacing: 3) {
                    ForEach([0.2, 0.4, 0.7, 0.5, 0.9, 1, 0.7, 0.85, 0.5, 0.6, 0.35, 0.3, 0.2], id: \.self) { v in
                        Capsule().fill(.primary).frame(width: 2.5, height: 3 + 18 * v)
                    }
                }
                .frame(width: 116, height: 38)
                Image(systemName: "stop.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 30, height: 30).background(Circle().fill(Color.red.gradient)).frame(width: 38, height: 38)
            }
            .padding(4)
        }
    }

    private struct Backdrop: View {
        var body: some View {
            ZStack {
                LinearGradient(colors: [Color(red: 0.98, green: 0.55, blue: 0.25), Color(red: 0.85, green: 0.25, blue: 0.55), Color(red: 0.25, green: 0.35, blue: 0.95)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Circle().fill(Color(red: 1, green: 0.9, blue: 0.3)).frame(width: 220).offset(x: -150, y: -80).blur(radius: 2)
                Circle().fill(Color(red: 0.2, green: 0.85, blue: 0.75)).frame(width: 180).offset(x: 120, y: 90)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(0..<9) { _ in
                        Text("Liquid Glass refracts what is behind it — lines, colour and light.")
                            .font(.system(size: 17, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
                    }
                }
                .padding(.leading, 60)
            }
        }
    }
}

/// An AppKit glass view that refuses the "subdued" (inactive window) state.
final class UnsubduedGlass: NSGlassEffectView {
    override func setValue(_ value: Any?, forKey key: String) {
        if key == "_subduedState" { super.setValue(0, forKey: key); return }
        super.setValue(value, forKey: key)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        unsubdue()
    }

    override func layout() {
        super.layout()
        unsubdue()
    }

    func unsubdue() {
        if (value(forKey: "_subduedState") as? Int ?? 0) != 0 { super.setValue(0, forKey: "_subduedState") }
    }
}
