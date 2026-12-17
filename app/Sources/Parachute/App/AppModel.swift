import AppKit
import Observation
import ParachuteCore
import ParachuteD1
import ParachuteKit
import SwiftUI

/// Hosts Parachute: owns the sensors, the executor, the HUD and the engine, and implements what the
/// engine needs from the system (`EngineHost`). The concerns are split across files:
///
/// - `AppModel.swift`: launch, the session lifecycle and settings.
/// - `AppModel+Speech.swift`: the microphone and the filter between speech and the agent.
/// - `AppModel+Screen.swift`: what the engine sees: capture, the UI graph, keyframes.
/// - `AppModel+Actions.swift`: acting on the UI, and waiting for it to settle.
/// - `AppModel+Overlay.swift`: the HUD's state as the agent works.
/// - `Dev/AppModel+DevHooks.swift`: development hooks (only with `PARACHUTE_DEV`).
@MainActor
@Observable
final class AppModel: EngineHost {
    let overlay = OverlayState()
    /// What the agent is doing (set by the engine).
    var phase: SessionPhase = .idle
    private(set) var sessionActive = false

    // MARK: Parts

    @ObservationIgnored var controller: OverlayController?
    @ObservationIgnored let hotkeys = HotkeyMonitor()
    @ObservationIgnored let override = HumanOverrideMonitor()
    @ObservationIgnored let ax = AXSnapshotter()
    @ObservationIgnored let watcher = UIWatcher()
    @ObservationIgnored let vision = VisionHub()
    /// Elements seen on screen rather than in the accessibility tree (`v` ids).
    @ObservationIgnored let visual = VisualNodes()
    @ObservationIgnored lazy var screenText = ScreenTextScanner(visual: visual, vision: vision) { [weak self] in self?.capture }
    @ObservationIgnored lazy var executor = Executor(ax: ax)
    @ObservationIgnored let replies = SpokenReplies()
    @ObservationIgnored var engine: Engine!
    @ObservationIgnored var capture: ScreenCapture?
    @ObservationIgnored var voice: Voice?
    /// The on-device checks (d1), or their cloud stand-in.
    @ObservationIgnored var decider: Decider?
    /// Reads every recorded change with the checks, in the background.
    @ObservationIgnored var perceiver: Perceiver?

    // MARK: State shared by the extensions

    /// Accessibility map refreshed in the background after UI events, valid while `generation` is
    /// still the watcher's.
    @ObservationIgnored var prefetched: (snapshot: AXSnapshot, generation: UInt64, time: Double)?
    @ObservationIgnored var prefetchTask: Task<Void, Never>?
    /// The last app in front other than Parachute: keyboard input must go there.
    @ObservationIgnored var lastExternalApp: NSRunningApplication?
    /// Page state just before an action that may navigate, so the wait can tell a navigation that
    /// hasn't started yet from a finished one.
    @ObservationIgnored var navBaseline: AXSnapshotter.PageState?
    @ObservationIgnored var lastActionTime = 0.0
    /// Start of an utterance kept while it reads as unfinished ("Can you…"), joined with the next.
    @ObservationIgnored var heldSpeech = ""
    @ObservationIgnored var heldExpiry: Task<Void, Never>?

    static var engineConfig: EngineConfig {
        EngineConfig(llm: ModelSettings.llmConfig(), ready: ModelSettings.isConfigured)
    }

    // MARK: Launch

    func launch() {
        MainThreadWatchdog.start()
        // No accessibility call may block longer than this (the default is about 6 s): a busy app
        // (a browser playing an ad) otherwise stalls a click for seconds.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
        controller = OverlayController(state: overlay, actions: OverlayActions(
            stop: { [weak self] in self?.stopAgent(); self?.endSession() },
            toggleVoice: { [weak self] in self?.toggleVoice() }))

        engine = Engine(config: Self.engineConfig)
        engine.host = self
        engine.setDisplays(WindowList.displays())
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.engine.setDisplays(WindowList.displays()) }
        }

        executor.cursorSpeed = Defaults.double(.cursorSpeed, default: 2600)
        executor.keepPointer = Defaults.bool(.keepPointer, default: true)
        executor.visualFrame = { [weak self] id in self?.visual.frame(id) }
        executor.onCursorMove = { [weak self] _ in self?.override.noteAgentInput() }

        lastExternalApp = NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == getpid() ? nil : $0 }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, app.processIdentifier != getpid() else { return }
            MainActor.assumeIsolated { self?.lastExternalApp = app }
        }
        hotkeys.onToggleSession = { [weak self] in self?.toggleSession() }
        hotkeys.onEscEsc = { [weak self] in self?.stopAgent(); self?.endSession() }
        hotkeys.start()
        override.onOverride = { [weak self] in
            guard let self, self.phase == .acting else { return }
            self.engine.stop("You took over.")
            self.overlay.notice = "Paused: you took over"
        }
        override.start()

        AppLog.write("launch: ax \(Permissions.accessibility) · screen \(Permissions.screenRecording) · mic \(Permissions.microphone) · model \(ModelSettings.provider.name)/\(ModelSettings.model(for: ModelSettings.provider)) \(ModelSettings.isConfigured ? "ready" : "not set up")")
        Task { await prepareVoice() }
        watchPermissions()
        let decider = Decider(url: Defaults.string(.d1URL) ?? Defaults.d1URL)
        self.decider = decider
        perceiver = Perceiver(client: decider.client)
        Task { await configureChecks() }
        LocalModels.shared.onInstalled = { [weak self] kind in
            guard let self else { return }
            AppLog.write("models: \(kind.rawValue) installed")
            Task { await (kind == .checks ? self.configureChecks() : self.applySpeechSettings()) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.decider?.shutdown() }
        }
        installDevHooks()
    }

    /// Picks up permissions granted after launch (no relaunch needed for Accessibility or the
    /// microphone).
    private func watchPermissions() {
        Task { [weak self] in
            var hadAX = Permissions.accessibility
            while let self, !Permissions.allGranted {
                try? await Task.sleep(for: .seconds(1.5))
                if Permissions.accessibility, !hadAX {
                    hadAX = true
                    self.hotkeys.start()
                    self.override.restart()
                }
                if Permissions.microphone, self.voice == nil { await self.prepareVoice() }
            }
        }
    }

    /// Shows a problem in the HUD and the log instead of failing silently.
    func report(_ message: String) {
        overlay.notice = message
        AppLog.write(message)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if self?.overlay.notice == message { withAnimation { self?.overlay.notice = nil } }
        }
    }

    // MARK: Session

    func toggleSession() {
        sessionActive ? endSession() : startSession()
    }

    func startSession(listen: Bool = true) {
        if !sessionActive {
            sessionActive = true
            ax.resetIDs()
            prefetched = nil
            visual.reset()
            screenText.reset()
            ScreenTextScanner.warmUp()
            if let perceiver { Task { await perceiver.reset() } }
            watcher.onChange = { [weak self] in self?.schedulePrefetch() }
            watcher.start()
            overlay.resetSession()
            engine.startSession()
            vision.setActive(true)
            Task { await startCapture() }
        }
        withAnimation { overlay.mode = .listening }
        guard listen else { return }
        overlay.micActive = true
        startListening()
    }

    func endSession() {
        guard sessionActive else { return }
        sessionActive = false
        voice?.stop()
        engine.endSession()
        watcher.stop()
        prefetchTask?.cancel()
        prefetched = nil
        screenText.cancel()
        vision.setActive(false)
        Task { await capture?.stop(); AppLog.write("capture: off") }
        override.armed = false
        withAnimation(.easeOut(duration: 0.2)) {
            overlay.mode = .hidden
            overlay.micActive = false
            overlay.resetSession()
        }
    }

    func stopAgent() {
        engine.stop("Stopped.")
        override.armed = false
    }

    // MARK: Settings

    /// Provider, model or key changed (onboarding, Settings).
    func applyModelSettings() {
        engine.updateConfig(Self.engineConfig)
        AppLog.write("model: \(ModelSettings.provider.name)/\(ModelSettings.model(for: ModelSettings.provider))")
    }

    /// Starts the screen and speech checks with the backend chosen in Settings.
    func configureChecks() async {
        guard let decider, let perceiver else { return }
        await decider.configure()
        await perceiver.setClient(decider.client)
        await perceiver.setAvailable(decider.ready)
        AppLog.write("checks: \(decider.backend.rawValue) \(decider.ready ? "ready" : "unavailable")")
    }

    func applyKeepPointer(_ on: Bool) { executor.keepPointer = on }

    func applyCursorSpeed(_ speed: Double) { executor.cursorSpeed = speed }

    func applyGlass(_ material: LiquidGlassView.Material) { overlay.glassMaterial = material }

    /// The "show in screen recordings" setting changed.
    func applySharing() { controller?.applySharing() }

    func applyGlow(enabled: Bool, palette: String) {
        overlay.glow = enabled ? .halo : .none
        overlay.glowPalette = palette
    }

    func log(_ line: String) {
        AppLog.write("engine: " + line)
    }
}
