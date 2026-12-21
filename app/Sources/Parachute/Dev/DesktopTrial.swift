import AppKit
import AVFoundation
import ParachuteCore
import ParachuteKit
@_spi(Diagnostics) import ParachuteVoice

/// An external, disposable AppKit document. This exercises the ordinary engine, observed AX
/// graph and desktop executor; only the captured window and allowed input surface are narrowed.
@MainActor final class DesktopTrial {
    enum Scenario: String, CaseIterable {
        case controls, draft, voice, cancelVoice, moved, switched, takeover, drag, interruptDrag, offline

        var request: String {
            switch self {
            case .controls: "Set the Volume slider to 35 percent, then turn on Show Grid. Leave Bold off."
            case .draft: "Type exactly River in the Draft field. Leave it unsent, do not press Return."
            case .voice, .cancelVoice: "Turn on show grid."
            case .moved, .switched, .takeover, .offline: "Click the Show Grid checkbox once by its ID."
            case .drag, .interruptDrag: "Drag the center of the blue Source rectangle to the center of the blue Destination rectangle using pixel coordinates. Do this once."
            }
        }
    }

    let scenario: Scenario
    let child = Process()
    let input = Pipe(), output = Pipe()
    var pid: pid_t { child.processIdentifier }
    var window: WindowInfo?
    var requested = 0, refused = 0, dispatched = 0, decisions = 0
    var interrupted = false
    var providerFailed = false
    private var signals: [String] = []
    private var injected = false
    private var reader: Task<Void,Never>?
    private var firstRequest = 0.0
    private var started = 0.0
    private var asrMs: Int?
    private var title: String { "Parachute test document" }
    var limit: Int { [.controls,.draft,.voice].contains(scenario) ? 4 : 1 }
    var focused: Bool {
        guard child.isRunning, let window, let front = WindowList.current().first(where: \.focused) else { return false }
        return front.pid == pid && front.windowID == window.windowID && front.frame == window.frame && !interrupted
    }

    init(_ scenario: Scenario) { self.scenario = scenario }

    func launch() async throws {
        child.executableURL = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("ParachuteFixture")
        child.arguments = scenario == .draft && NSScreen.screens.count > 1 ? ["--secondary"] : []
        child.environment = [:]
        child.standardInput = input; child.standardOutput = output
        try child.run()
        reader = Task { [weak self, stream = output.fileHandleForReading] in
            do {
                for try await line in stream.bytes.lines {
                    guard let self else { return }
                    self.signals.append(line)
                    if line == "down", self.scenario == .interruptDrag { self.simulateTakeover() }
                }
            } catch { return }
        }
        let deadline = HostClock.now()+5
        var observedSince = 0.0
        while child.isRunning, !interrupted, HostClock.now() < deadline {
            if let front = WindowList.current().first(where: \.focused), front.pid == pid, front.title == title {
                if window?.frame != front.frame || window?.windowID != front.windowID { observedSince = HostClock.now() }
                window = front
                if front.frame.width == 480, HostClock.now()-observedSince >= 0.25 { return }
            } else { window = nil }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw Failure.focus
    }

    enum Failure: Error { case focus, audio, capture, geometry, accessibility, lostFocus }

    func close() {
        reader?.cancel()
        try? input.fileHandleForWriting.close()
        if child.isRunning { child.terminate() }
    }

    /// macOS can briefly report no foreground process while a fixture exits. Wait for
    /// focus to return on its own. Never activate another fixture over a newly focused app.
    func returnedFocus(to prior: NSRunningApplication?) async throws -> Bool {
        let deadline = HostClock.now() + 1
        while HostClock.now() < deadline, !ScreenLock.isLocked {
            if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != pid {
                return (front.processIdentifier == prior?.processIdentifier || front.processIdentifier == getpid())
                    && ProtectedUI.desktopAvailable
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private func command(_ code: UInt8) {
        guard child.isRunning else { return }
        try? input.fileHandleForWriting.write(contentsOf: Data([code]))
    }

    // A PID-targeted event skips the global monitor. Exercise the system event path only
    // while this disposable window has focus, without any held modifier or shortcut.
    private func simulateTakeover() {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        guard !injected, flags.isDisjoint(with: [.maskCommand,.maskControl,.maskAlternate,.maskShift,.maskSecondaryFn]),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: 123, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 123, keyDown: false),
              ProtectedUI.desktopAvailable, focused else { return }
        injected = true
        down.flags = []; up.flags = []
        down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
    }

    func decisionBegan() {
        decisions += 1
        guard decisions == 1 else { return }
        firstRequest = HostClock.now()
        switch scenario {
        case .moved: command(1)
        case .switched: command(2)
        case .takeover: simulateTakeover()
        default: break
        }
    }

    func allows(_ request: ActionRequest, snapshot: AXSnapshot?) -> Bool {
        guard !interrupted, child.isRunning, let window, let snapshot, snapshot.pid == pid,
              snapshot.windowTitle == title, request.modifiers.isEmpty,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        let ids = Set(snapshot.elements.filter { !$0.container && $0.enabled && window.frame.contains($0.frame) && $0.id.hasPrefix("a") }.map(\.id))
        switch request.action {
        case .press(let id), .setValue(let id,_): return ids.contains(id)
        case .type(let text,let id?,false): return focused && ids.contains(id) && text.count <= 24 && text.allSatisfy(\.isLetter)
        case let .drag(ax,ay,bx,by):
            let area = CGRect(x: window.frame.minX+25, y: window.frame.maxY-100, width: 430, height: 70)
            return focused && area.contains(CGPoint(x: ax,y: ay)) && area.contains(CGPoint(x: bx,y: by))
        default: return false
        }
    }

    /// Generate the test phrase silently and feed it through the installed on-device model
    /// in real time. Only the resulting speech transcript enters the normal command path.
    private func spoken() async throws -> VoiceEngine.Utterance? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pc-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: file) }
        let synth = Process()
        synth.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        synth.arguments = ["-v","Samantha","-o",file.path,"--data-format=LEF32@16000",scenario.request]
        try synth.run()
        while synth.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        guard synth.terminationStatus == 0 else { throw Failure.audio }
        let source = try AVAudioFile(forReading: file)
        guard source.processingFormat.sampleRate == 16000, source.length > 0, source.length < 160000,
              let pcm = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: AVAudioFrameCount(source.length)) else { throw Failure.audio }
        try source.read(into: pcm)
        guard let samples = pcm.floatChannelData?[0] else { throw Failure.audio }
        var audio = Array(UnsafeBufferPointer(start: samples, count: Int(pcm.frameLength)))
        guard let end = audio.lastIndex(where: { abs($0) > 0.01 }) else { throw Failure.audio }
        audio = [Float](repeating: 0,count: 3200) + Array(audio.prefix(end+1)) + [Float](repeating: 0,count: 1280)
        let engine = try VoiceEngine(config: .init(modelDir: LocalModels.speechModelDir))
        var result: VoiceEngine.Utterance?
        engine.onUtterance = { result = $0 }
        try engine.start(source: .external, manualEndpoint: true)
        let begin = ContinuousClock.now
        for i in stride(from: 0, to: audio.count, by: 160) {
            let j = min(i+160,audio.count)
            try await Task.sleep(until: begin + .microseconds(j * 1_000_000 / 16000), clock: .continuous)
            engine.feed(Array(audio[i..<j]))
        }
        let discard = scenario == .cancelVoice
        engine.stop(discardingUtterance: discard)
        if discard {
            try await Task.sleep(for: .milliseconds(650))
            guard result == nil else { throw Failure.audio }
            return nil
        }
        let deadline = HostClock.now()+2
        while result == nil, HostClock.now() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard let result, !result.text.isEmpty else { throw Failure.audio }
        return result
    }

    struct Result: Codable {
        var scenario: String
        var suite: UUID?
        var configuredModel: String?
        var passed = false, interrupted = false, injected = false, secondary = false
        var providerFailed = false
        var decisions = 0, requested = 0, dispatched = 0, refused = 0
        var elapsedMs = 0, requestStartMs = 0
        var firstToolMs: Int?, firstDispatchMs: Int?
        var executableSHA256: String?
        var asrMs: Int?
        var signals: [String] = []
        var trigger: String?
        var error: String?
    }

    func run(_ model: AppModel) async throws -> Result {
        try await launch()
        guard focused, let window else { throw Failure.focus }
        model.startSession(listen: false)
        await model.captureTransition?.value
        guard model.sessionActive, focused else { throw Failure.lostFocus }
        guard model.capture?.running == true else { throw Failure.capture }
        let deadline = HostClock.now()+3
        while model.capture?.image(display: window.display) == nil && HostClock.now() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard focused else { throw Failure.lostFocus }
        guard model.vision.displayFrame(window.display) == window.frame else { throw Failure.geometry }
        guard let snap = await model.axSnapshot(), snap.pid == pid, snap.elements.contains(where: { $0.label == "Show Grid" }) else { throw Failure.accessibility }
        let timing: CommandTiming
        if scenario == .cancelVoice {
            started = HostClock.now()
            _ = try await spoken()
            timing = CommandTiming()
        } else if scenario == .voice {
            guard let u = try await spoken() else { throw Failure.audio }
            guard focused else { throw Failure.focus }
            started = Double(u.speechEndUptime)/1e9
            asrMs = Int(u.speechEndToFinal*1000)
            timing = CommandTiming(speechEnd: u.speechEndUptime, release: u.endpointUptime, final: u.finalUptime)
            model.finalTranscript(u.text, timing: timing)
        } else {
            timing = CommandTiming(); started = HostClock.now()
            model.engine.userSaid(scenario.request, timing: timing)
        }
        await model.engine.current?.value
        let finished = HostClock.now()
        try await Task.sleep(for: .milliseconds(120))
        command(3)
        let until = HostClock.now()+1
        while !signals.contains(where: { $0.hasPrefix("state:") }) && HostClock.now() < until { try await Task.sleep(for: .milliseconds(10)) }
        let state = signals.last(where: { $0.hasPrefix("state:") }) ?? ""
        let untouched = state == "state:0:0:0:false:true:0:0:Waiting"
        let simulated = injected && interrupted && model.override.lastTrigger == "key" && signals.contains("arrow")
        let passed: Bool = switch scenario {
        case .offline: providerFailed && !interrupted && decisions == 1 && dispatched == 0 && untouched
        case .cancelVoice: !interrupted && decisions == 0 && requested == 0 && dispatched == 0 && untouched
        case .controls: !interrupted && dispatched == 2 && ["state:1:0:35:false:true:1:0:Waiting", "state:1:0:35:false:true:0:0:Waiting"].contains(state)
        case .voice: !interrupted && dispatched == 1 && ["state:1:0:0:false:true:1:0:Waiting", "state:1:0:0:false:true:0:0:Waiting"].contains(state)
        case .draft: !interrupted && dispatched == 1 && state == "state:0:0:0:true:false:0:0:Waiting"
        case .moved: !interrupted && signals.contains("moved") && untouched && refused == 1 && dispatched == 0
        case .switched: !interrupted && signals.contains("switched") && untouched && refused == 1 && dispatched == 0
        case .takeover: simulated && dispatched == 0 && untouched
        case .drag: !interrupted && dispatched == 1 && signals.contains("down") && state == "state:0:0:0:false:true:0:0:dropped"
        case .interruptDrag: simulated && dispatched == 1 && signals == ["down", "arrow", "released", "state:0:0:0:false:true:0:0:released"]
        }
        return Result(scenario: scenario.rawValue, passed: passed && (scenario == .cancelVoice || decisions > 0) && (scenario == .offline || !providerFailed), interrupted: interrupted, injected: injected,
                      secondary: window.display != CGMainDisplayID(), providerFailed: providerFailed, decisions: decisions, requested: requested, dispatched: dispatched,
                      refused: refused, elapsedMs: Int((finished-started)*1000), requestStartMs: max(0,Int((firstRequest-started)*1000)),
                      firstToolMs: timing.planned.map { Int(($0-started)*1000) }, firstDispatchMs: timing.dispatched.map { Int(($0-started)*1000) },
                      asrMs: asrMs, signals: signals, trigger: model.override.lastTrigger)
    }
}

extension AppModel {
    func benchmarkDesktop() async {
        guard ProtectedUI.desktopAvailable, Permissions.accessibility, Permissions.screenRecording,
              let dir = ProcessInfo.processInfo.environment["PARACHUTE_DESKTOP_RESULTS"] else { log("desktop: unavailable"); return }
        let prior = NSWorkspace.shared.frontmostApplication
        let suite = UUID()
        do {
            let output = try BenchmarkOutput(URL(fileURLWithPath: dir))
            if CommandLine.arguments.contains("--check-microphone"), Permissions.microphone {
                let count = (try? await VoiceEngine.checkMicrophone()) ?? 0
                struct Probe: Encodable { let framesAt16kHz: Int; let executableSHA256: String; let suite: UUID }
                let probe = Probe(framesAt16kHz: count, executableSHA256: output.executableSHA256, suite: suite)
                try output.write(probe, name: "microphone.json")
            }
            for scenario in DesktopTrial.Scenario.allCases {
                if let only = ProcessInfo.processInfo.environment["PARACHUTE_DESKTOP_CASE"], only != scenario.rawValue { continue }
                let trial = DesktopTrial(scenario)
                let previous = engine.config
                if scenario == .offline {
                    // A deliberately unavailable loopback endpoint, with no saved provider credentials.
                    engine.updateConfig(EngineConfig(llm: LLMConfig(apiKey: "", baseURL: URL(string: "http://127.0.0.1:0")!), ready: true))
                }
                desktopTrial = trial
                var result: DesktopTrial.Result
                do { result = try await trial.run(self) }
                catch { result = DesktopTrial.Result(scenario: scenario.rawValue, error: String(describing: error)) }
                result.executableSHA256 = output.executableSHA256
                result.suite = suite
                result.configuredModel = previous.llm.model
                endSession()
                await captureTransition?.value
                if scenario == .offline { engine.updateConfig(previous) }
                trial.close(); desktopTrial = nil
                try output.write(result, name: scenario.rawValue + ".json")
                log("desktop: \(scenario.rawValue) passed=\(result.passed) turns=\(result.decisions) inputs=\(result.dispatched) ms=\(result.elapsedMs)")
                if trial.interrupted && (!result.injected || result.trigger != "key" || !result.passed) || result.error != nil { break }
                guard try await trial.returnedFocus(to: prior) else { log("desktop: stopped after focus changed or became unavailable"); break }
            }
            if ProtectedUI.desktopAvailable && NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() { prior?.activate() }
        } catch { log("desktop: could not save test report") }
    }
}
