import AppKit
import SwiftUI

/// `--demo`: plays a scripted session and makes the overlay capturable for screenshots.
enum DemoMode {
    static let enabled = CommandLine.arguments.contains("--demo")
}

/// Sample input for HUD captures and demos.
enum DevSamples {
    static let request = "Open YouTube and play the Olivia Dean Tiny Desk concert"
    /// Waveform levels of someone talking.
    static let speech: [Float] = [0.15, 0.3, 0.55, 0.4, 0.75, 0.9, 0.6, 0.8, 0.5, 0.65, 0.35, 0.45, 0.25, 0.3, 0.12]
}

/// Development hooks, active only when Parachute is launched with `PARACHUTE_DEV` set. Each is a
/// distributed notification (see docs/development.md):
///
/// - `app.parachute.debug.run`: a request, run as if spoken (`__end__` ends the session).
/// - `app.parachute.debug.capture`: a folder; captures the HUD in each state.
/// - `app.parachute.debug.video`: `file.mp4|halo|backdrop|palette=ember`; records the HUD playing a
///   scripted session.
/// - `app.parachute.debug.motion`: `dir|halo|backdrop`; the HUD listening, as numbered frames.
/// - `app.parachute.debug.glasslab`: a folder; the pill in each glass variant.
/// - `app.parachute.debug.windows`: a folder; each onboarding step and Settings tab.
extension AppModel {
    func installDevHooks() {
        if DemoMode.enabled { Task { await runDemo() } }
        guard ProcessInfo.processInfo.environment["PARACHUTE_DEV"] != nil else { return }
        func on(_ name: String, _ handler: @escaping @MainActor (String) -> Void) {
            DistributedNotificationCenter.default().addObserver(forName: .init("app.parachute.debug." + name), object: nil, queue: .main) { note in
                let object = note.object as? String ?? ""
                MainActor.assumeIsolated { handler(object) }
            }
        }
        on("run") { [weak self] text in
            guard let self else { return }
            if text == "__end__" { self.endSession(); return }
            if !self.sessionActive { self.startSession(listen: false) }
            Task {
                try? await Task.sleep(for: .milliseconds(400))
                self.engine.userSaid(text)
            }
        }
        on("capture") { [weak self] dir in Task { await self?.captureHUDStates(to: dir.isEmpty ? NSTemporaryDirectory() : dir) } }
        on("video") { [weak self] object in
            let parts = object.split(separator: "|").map(String.init)
            guard let path = parts.first else { return }
            let glow = OverlayState.Glow(rawValue: parts.count > 1 ? parts[1] : "") ?? .none
            let palette = parts.first { $0.hasPrefix("palette=") }.map { String($0.dropFirst(8)) }
            Task { await self?.recordVideo(to: path, glow: glow, backdrop: parts.contains("backdrop"), palette: palette) }
        }
        on("motion") { [weak self] object in
            let parts = object.split(separator: "|").map(String.init)
            guard let dir = parts.first else { return }
            let glow = OverlayState.Glow(rawValue: parts.count > 1 ? parts[1] : "") ?? .none
            Task { await self?.captureMotion(to: dir, glow: glow, backdrop: parts.contains("backdrop")) }
        }
        on("glasslab") { dir in Task { await GlassLab.run(to: dir.isEmpty ? NSTemporaryDirectory() : dir) } }
        on("windows") { [weak self] dir in Task { await self?.captureWindows(to: dir.isEmpty ? NSTemporaryDirectory() : dir) } }
    }

    /// Each onboarding step, both model dropdowns open, and each Settings tab, as PNGs.
    private func captureWindows(to dir: String) async {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: dir)
        for step in 0..<4 {
            OnboardingPresenter.show(model: self, step: step)
            try? await Task.sleep(for: .milliseconds(1200))
            if let w = OnboardingPresenter.window {
                w.level = .floating
                NSApp.activate(ignoringOtherApps: true)
                w.makeKeyAndOrderFront(nil)
                try? await Task.sleep(for: .milliseconds(400))
                await ScreenCapture.captureRegion(ScreenGeometry.globalRect(fromCocoa: w.frame), to: url.appendingPathComponent("onboarding-\(step).png"))
            }
        }
        OnboardingPresenter.window?.close()
        // Both dropdowns open, on OpenRouter (logos of many labs).
        for which in ["provider", "model"] {
            let setup = ModelSetup()
            if which == "model", let p = ModelCatalog.shared.provider("openrouter") { setup.select(p) }
            let view = VStack(alignment: .leading) {
                if which == "provider" { ProviderPicker(setup: setup, startOpen: true) } else { ModelPicker(setup: setup, startOpen: true) }
                Spacer()
            }
            .padding(16)
            .frame(width: 440, height: 440)
            let w = NSWindow(contentViewController: NSHostingController(rootView: view))
            w.level = .floating
            w.center()
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .milliseconds(2500))
            await ScreenCapture.captureRegion(ScreenGeometry.globalRect(fromCocoa: w.frame), to: url.appendingPathComponent("dropdown-\(which).png"))
            w.close()
        }
        // The Settings scene can't be opened programmatically from an inactive app: host the same
        // view in a temporary window.
        for tab in ["general", "model", "voice", "advanced"] {
            UserDefaults.standard.set(tab, forKey: "settingsTab")
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: self)))
            w.title = tab.capitalized
            w.level = .floating
            w.center()
            w.orderFrontRegardless()
            try? await Task.sleep(for: .milliseconds(1500))
            await ScreenCapture.captureRegion(ScreenGeometry.globalRect(fromCocoa: w.frame), to: url.appendingPathComponent("settings-\(tab).png"))
            w.close()
        }
        UserDefaults.standard.set("general", forKey: "settingsTab")
        for w in NSApp.windows where w.level == .floating && w.title != "" || w.identifier?.rawValue.contains("Settings") == true { w.level = .normal; w.close() }
        AppLog.write("windows: captured to \(dir)")
    }

    /// A real-time video of the HUD playing a scripted session.
    private func recordVideo(to path: String, glow: OverlayState.Glow, backdrop: Bool, palette: String?) async {
        guard let controller else { return }
        let saved = overlay.glow, savedPalette = overlay.glowPalette
        overlay.glow = glow
        if let palette { overlay.glowPalette = palette }
        let back = backdrop ? GlassLab.showBackdrop(behind: controller.hudFrame) : nil
        controller.setHUDCapturable(true)
        await HUDRecorder.record(to: URL(fileURLWithPath: path), rect: controller.hudFrame, overlay: overlay, controller: controller)
        controller.setHUDCapturable(false)
        back?.orderOut(nil)
        overlay.glow = saved
        overlay.glowPalette = savedPalette
        restoreHUD()
    }

    /// The HUD listening (a transcript, a moving waveform), as ~10 fps frames from the screen.
    private func captureMotion(to dir: String, glow: OverlayState.Glow, backdrop: Bool) async {
        guard let controller else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let saved = overlay.glow
        let speech = DevSamples.speech
        overlay.glow = glow
        overlay.mode = .listening
        overlay.micActive = true
        overlay.transcript = DevSamples.request
        let back = backdrop ? GlassLab.showBackdrop(behind: controller.hudFrame) : nil
        controller.setHUDCapturable(true)
        try? await Task.sleep(for: .milliseconds(800))
        let rect = controller.hudFrame
        for i in 0..<40 {
            let talking = (i / 8) % 2 == 0
            overlay.speaking = talking
            overlay.levels = speech.indices.map { k in talking ? speech[(k + i) % speech.count] : 0.03 }
            await ScreenCapture.captureRegion(rect, to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "f%03d.png", i)))
            try? await Task.sleep(for: .milliseconds(40))
        }
        controller.setHUDCapturable(false)
        back?.orderOut(nil)
        overlay.glow = saved
        restoreHUD()
        AppLog.write("hud: recorded \(glow.rawValue) to \(dir)")
    }

    /// The HUD in each state, as it really looks on screen, as PNGs in `dir`. A folder name ending
    /// in `+backdrop` captures it over a bright backdrop.
    private func captureHUDStates(to dir: String) async {
        guard let controller else { return }
        let speech = DevSamples.speech
        let states: [(String, (OverlayState) -> Void)] = [
            ("1-listening", { $0.mode = .listening; $0.micActive = true; $0.levels = speech.map { $0 * 0.5 } }),
            ("2-transcript", { $0.levels = speech; $0.transcript = DevSamples.request }),
            ("3-action", { $0.transcript = ""; $0.mode = .working; $0.stepLabel = "Setting “Seek slider” to 1:20" }),
            ("4-answer", { $0.stepLabel = ""; $0.mode = .listening; $0.answer = "The MacBook Air starts at $1,299 for the 13-inch model." }),
            ("4b-long-answer", { $0.answer = "Today in your calendar: an all-day deployment window. 3:00 to 4:00 PM, the weekly operational review and the company all-hands, plus a cancelled review board invite. 4:00 to 5:00 PM, the technical review board. 4:30 to 4:55 PM, a design review. Everything is on Teams, and nothing conflicts with your 6 PM dinner, which is still marked as tentative." }),
            ("5-muted", { $0.answer = ""; $0.micActive = false; $0.levels = Array(repeating: 0, count: speech.count) }),
            ("6-notice", { $0.micActive = true; $0.notice = "Turn on Screen Recording for Parachute so it can see your screen" }),
        ]
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let backdrop = dir.hasSuffix("+backdrop") ? GlassLab.showBackdrop(behind: controller.hudFrame) : nil
        controller.setHUDCapturable(true)
        for (name, apply) in states {
            apply(overlay)
            try? await Task.sleep(for: .milliseconds(1100))
            await ScreenCapture.captureRegion(controller.hudFrame, to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        }
        controller.setHUDCapturable(false)
        backdrop?.orderOut(nil)
        restoreHUD()
        AppLog.write("hud: captured \(states.count) states to \(dir)")
    }

    private func restoreHUD() {
        overlay.resetSession()
        withAnimation { overlay.mode = sessionActive ? .listening : .hidden }
    }

    /// `--demo`: a scripted session, without a model.
    private func runDemo() async {
        if let dir = ProcessInfo.processInfo.environment["PARACHUTE_SNAPSHOTS"] {
            Task { @MainActor [weak self] in
                for i in 0..<14 {
                    try? await Task.sleep(for: .milliseconds(700))
                    self?.controller?.snapshotHUD(to: URL(fileURLWithPath: dir).appendingPathComponent("hud_\(i).png"))
                }
            }
        }
        try? await Task.sleep(for: .seconds(1.2))
        startSession()
        for word in "Open Safari and find the new MacBook Pro".split(separator: " ") {
            overlay.transcript += (overlay.transcript.isEmpty ? "" : " ") + word
            for _ in 0..<4 { overlay.pushLevel(Float.random(in: 0.3...0.9)); try? await Task.sleep(for: .milliseconds(45)) }
        }
        try? await Task.sleep(for: .milliseconds(300))
        overlay.transcript = ""
        engine.userSaid("__demo__")
    }
}

extension OverlayController {
    /// Renders the HUD to a PNG over a plain gradient (`--demo` snapshots).
    func snapshotHUD(to url: URL) {
        let view = ZStack(alignment: .top) {
            LinearGradient(colors: [Color(red: 0.84, green: 0.79, blue: 0.72), Color(red: 0.55, green: 0.51, blue: 0.46)], startPoint: .topLeading, endPoint: .bottomTrailing)
            HUDView(state: state, actions: actions, hitArea: HUDHitArea())
        }
        .frame(width: Self.hudSize.width, height: Self.hudSize.height)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
    }
}
