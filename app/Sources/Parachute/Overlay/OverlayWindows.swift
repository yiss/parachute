import AppKit
import SwiftUI

// MARK: - Panels

/// Full-screen, click-through overlay for one display (target highlights).
final class OverlayPanel: NSPanel {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        sharingType = OverlayController.sharingType
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// A panel that never activates Parachute or takes keyboard focus: the agent's keystrokes must
/// keep going to the user's app. Only the glass shapes accept clicks.
final class HUDPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        sharingType = OverlayController.sharingType
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isMovable = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    /// Rects (top-left origin, in this view) that accept clicks; nil = everything.
    var hitRects: (() -> [CGRect])?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hitRects else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        // SwiftUI frames are top-left based; NSHostingView is already flipped.
        let topLeft = isFlipped ? local : CGPoint(x: local.x, y: bounds.height - local.y)
        return hitRects().contains { $0.insetBy(dx: -4, dy: -4).contains(topLeft) } ? super.hitTest(point) : nil
    }

    /// The HUD never becomes key, so its buttons must react to the very first click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Controller

/// Owns the HUD window, its glass and the per-display overlays, and shows them as the state says.
@MainActor
final class OverlayController {
    let state: OverlayState
    let actions: OverlayActions
    private var overlays: [CGDirectDisplayID: OverlayPanel] = [:]
    private let hudPanel = HUDPanel()
    private let hitArea = HUDHitArea()
    private var glassView: LiquidGlassView?
    private let backdrop = GlassBackdrop()

    /// The HUD window: a fixed transparent area that holds the pill and the card below it. Only
    /// the glass shapes take clicks; the rest passes through.
    static let hudSize = CGSize(width: 480, height: 380)

    init(state: OverlayState, actions: OverlayActions) {
        self.state = state
        self.actions = actions
        let hud = PassthroughHostingView(rootView: HUDView(state: state, actions: actions, hitArea: hitArea))
        hud.hitRects = { [hitArea] in hitArea.rects }
        // Liquid Glass drawn by Parachute under the SwiftUI content (see LiquidGlassView).
        let glass = LiquidGlassView(state: state)
        glassView = glass
        hudPanel.contentView = GlassHUDContainer(glass: glass, content: hud)
        if let texture = glass?.backdropTexture { backdrop.onFrame = { pb in texture.receive(pb) } }
        placeHUD()
        rebuildDisplays()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuildDisplays() }
        }
        // Wherever the user drags it, on any screen, it stays, and is remembered.
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: hudPanel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let f = self.hudPanel.frame
                Defaults.set(Double(f.minX), for: .hudLeft)
                Defaults.set(Double(f.maxY), for: .hudTop)
                if self.state.liquidGlass { self.backdrop.capture(self.hudFrame) }
            }
        }
        observe()
    }

    func rebuildDisplays() {
        let screens = NSScreen.screens
        let ids = Set(screens.map(ScreenGeometry.displayID))
        for (id, panel) in overlays where !ids.contains(id) {
            panel.orderOut(nil)
            overlays[id] = nil
        }
        for screen in screens {
            let id = ScreenGeometry.displayID(screen)
            let panel = overlays[id] ?? OverlayPanel(screen: screen)
            panel.setFrame(screen.frame, display: true)
            panel.contentView = NSHostingView(rootView: OverlayView(state: state, displayFrame: ScreenGeometry.globalRect(fromCocoa: screen.frame)))
            panel.orderFrontRegardless()
            overlays[id] = panel
        }
        // A screen was unplugged under the HUD: bring it back.
        if !NSScreen.screens.contains(where: { $0.frame.intersects(hudPanel.frame.insetBy(dx: 150, dy: 40)) }) { placeHUD(reset: true) }
    }

    /// The saved position, or top centre of the menu-bar screen, just under the menu bar.
    private func placeHUD(reset: Bool = false) {
        let size = Self.hudSize
        if !reset, Defaults.has(.hudPanelX), !Defaults.has(.hudLeft) {
            Defaults.set(Defaults.double(.hudPanelX, default: 0), for: .hudLeft)
            Defaults.set(Defaults.double(.hudPanelY, default: 0) + 300, for: .hudTop)
        }
        if !reset, Defaults.has(.hudLeft) {
            let top = Defaults.double(.hudTop, default: 0)
            let saved = NSRect(x: Defaults.double(.hudLeft, default: 0), y: top - size.height, width: size.width, height: size.height)
            if NSScreen.screens.contains(where: { $0.frame.intersects(saved.insetBy(dx: 150, dy: 40)) }) {
                hudPanel.setFrame(saved, display: true)
                return
            }
        }
        guard let screen = ScreenGeometry.menuBarScreen ?? NSScreen.main else { return }
        let v = screen.visibleFrame
        hudPanel.setFrame(NSRect(x: v.midX - size.width / 2, y: v.maxY - size.height + 6, width: size.width, height: size.height), display: true)
    }

    /// The HUD's frame in global points.
    var hudFrame: CGRect { ScreenGeometry.globalRect(fromCocoa: hudPanel.frame) }

    /// Whether the HUD shows up in other apps' screen recordings and screen sharing (QuickTime,
    /// Teams, Zoom). Parachute's own capture always leaves it out: its stream excludes the app.
    static var sharingType: NSWindow.SharingType {
        DemoMode.enabled || Defaults.bool(.hudVisibleInRecordings, default: true) ? .readOnly : .none
    }

    /// Dev captures need the HUD in the picture even when it is hidden from recordings.
    func setHUDCapturable(_ on: Bool) {
        hudPanel.sharingType = on ? .readOnly : Self.sharingType
    }

    /// The recordings setting changed.
    func applySharing() {
        for w in NSApp.windows where w is OverlayPanel || w is HUDPanel { w.sharingType = Self.sharingType }
    }

    private func observe() {
        withObservationTracking {
            _ = state.mode
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.apply()
                self?.observe()
            }
        }
        apply()
    }

    private func apply() {
        if state.mode == .hidden {
            hudPanel.orderOut(nil)
            glassView?.setRunning(false)
            backdrop.stop()
            return
        }
        hudPanel.orderFrontRegardless()
        // Parachute's own glass needs Screen Recording to see what is behind the HUD.
        let liquid = glassView != nil && GlassBackdrop.available
        if state.liquidGlass != liquid { state.liquidGlass = liquid }
        if liquid {
            glassView?.setRunning(true)
            backdrop.capture(hudFrame)
        }
    }
}

/// What the HUD's buttons do.
@MainActor
struct OverlayActions {
    var stop: () -> Void
    var toggleVoice: () -> Void
}
