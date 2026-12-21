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
    @ObservationIgnored var scopedRun: (any ScopedRun)?
    @ObservationIgnored var desktopTrial: DesktopTrial?
    @ObservationIgnored var capture: ScreenCapture?
    @ObservationIgnored var captureTransition: Task<Void, Never>?
    @ObservationIgnored var voice: Voice?
    /// The on-device checks (d1), or their cloud stand-in.
    @ObservationIgnored var decider: Decider?
    /// Reads every recorded change with the checks, in the background.
    @ObservationIgnored var perceiver: Perceiver?

    // MARK: State shared by the extensions

    /// Accessibility map refreshed in the background after UI events, valid while `generation` is
    /// still the watcher's.
    @ObservationIgnored var prefetched: (snapshot: AXSnapshot, generation: UInt64, time: Double)?
    @ObservationIgnored var speechRevision = 0
    @ObservationIgnored var holdActive = false
    @ObservationIgnored var prefetchTask: Task<Void, Never>?
    /// The last app in front other than Parachute: keyboard input must go there.
    @ObservationIgnored var lastExternalApp: NSRunningApplication?
    /// Page state just before an action that may navigate, so the wait can tell a navigation that
    /// hasn't started yet from a finished one.
    @ObservationIgnored var navBaseline: AXSnapshotter.PageState?
    @ObservationIgnored var lastActionTime = 0.0
    @ObservationIgnored var actionDisplay: DisplayID?
    @ObservationIgnored var localTarget: CGRect?
    @ObservationIgnored var actionFinished = 0.0
    @ObservationIgnored var readyAt: (time: Double, generation: UInt64)?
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
        executor.inputAllowed = { [weak self] pid in
            guard let self, self.engine.sessionActive, !ScreenLock.isLocked,
                  let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid,
                  !ProtectedUI.isProtected(pid: pid), self.desktopTrial?.focused != false else { return false }
            return true
        }
        executor.textVisible = { [weak self] text in await self?.textOnScreen(text) ?? false }
        executor.screenChanged = { [weak self] since in
            guard let self else { return true }
            return self.vision.changed(display: self.focusedDisplay(), since: since)
        }

        lastExternalApp = NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == getpid() ? nil : $0 }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, app.processIdentifier != getpid() else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                if ProtectedUI.isProtected(pid: app.processIdentifier) {
                    if self.sessionActive { self.endSession() }
                    return
                }
                self.lastExternalApp = app
            }
        }
        hotkeys.onToggleSession = { [weak self] in self?.toggleSession() }
        hotkeys.beginHold = { [weak self] in self?.beginHold() ?? false }
        hotkeys.endHold = { [weak self] cancel in self?.endHold(cancelled: cancel) }
        hotkeys.onEscEsc = { [weak self] in self?.stopAgent(); self?.endSession() }
        hotkeys.start()
        override.onOverride = { [weak self] in
            guard let self, self.phase == .acting || self.phase == .thinking else { return }
            self.scopedRun?.cancelled = true
            self.desktopTrial?.interrupted = true
            self.engine.stop("You took over.")
            self.overlay.notice = "Paused: you took over"
        }
        override.start()

        AppLog.write("launch: ax \(Permissions.accessibility) · screen \(Permissions.screenRecording) · mic \(Permissions.microphone) · model \(ModelSettings.provider.name)/\(ModelSettings.model(for: ModelSettings.provider)) \(ModelSettings.isConfigured ? "ready" : "not set up")")
        if !ModelSettings.isConfigured {
            // A provider known only from the catalog (its endpoint and key variable) resolves once
            // the catalog has loaded.
            Task { [weak self] in
                ModelCatalog.shared.load()
                while ModelCatalog.shared.loading { try? await Task.sleep(for: .milliseconds(200)) }
                if ModelSettings.isConfigured { self?.applyModelSettings() }
            }
        }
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
        if ProcessInfo.processInfo.environment["PARACHUTE_DEV"] != nil,
           let benchmark = Benchmark.allCases.first(where: { CommandLine.arguments.contains($0.rawValue) }) {
            Task { await benchmark.run(in: self) }
        } else { installDevHooks() }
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
        guard scopedRun == nil, ProtectedUI.desktopAvailable else { return }
        if !sessionActive {
            sessionActive = true
            ax.resetIDs()
            prefetched = nil
            actionDisplay = nil; localTarget = nil; readyAt = nil; lastActionTime = 0; actionFinished = 0; navBaseline = nil
            visual.reset()
            screenText.reset()
            ScreenTextScanner.warmUp()
            if let perceiver { Task { await perceiver.reset() } }
            watcher.onChange = { [weak self] in self?.schedulePrefetch() }
            watcher.start()
            overlay.resetSession()
            engine.startSession()
            vision.setActive(true)
            let prior = captureTransition, revision = engine.sessionRevision
            captureTransition = Task { [weak self] in
                await prior?.value
                guard !Task.isCancelled, let self, self.sessionActive, self.engine.sessionRevision == revision else { return }
                await self.startCapture()
            }
        }
        withAnimation { overlay.mode = .listening }
        guard desktopTrial == nil, listen, !Defaults.bool(.holdToCommand, default: false) else { overlay.micActive = false; return }
        overlay.micActive = true
        startListening()
    }

    func endSession() {
        guard sessionActive else { return }
        sessionActive = false
        stopListening()
        engine.endSession()
        watcher.stop()
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetched = nil
        screenText.reset()
        visual.reset()
        Task { await perceiver?.reset() }
        vision.setActive(false)
        let prior = captureTransition
        prior?.cancel()
        captureTransition = Task { [weak self] in
            await prior?.value
            await self?.capture?.stop()
            AppLog.write("capture: off")
        }
        override.armed = false
        withAnimation(.easeOut(duration: 0.2)) {
            overlay.mode = .hidden
            overlay.micActive = false
            overlay.resetSession()
        }
    }

    func stopAgent() {
        desktopTrial?.interrupted = true
        scopedRun?.cancelled = true
        hotkeys.cancelHold()
        voice?.discardReleasedCommand()
        speechRevision &+= 1
        decider?.newUtterance()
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
