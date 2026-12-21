import Foundation
import ParachuteVoice

/// Speech input: voice activity detection and speech recognition, on device (Cohere Transcribe 2
/// Nano on Metal) or with a cloud service.
@MainActor
final class Voice {
    private let engine: VoiceEngine
    var onPartial: ((String) -> Void)? { didSet { engine.onPartial = { [weak self] t in self?.pauseToken += 1; self?.onPartial?(t) } } }
    var onFinal: ((VoiceEngine.Utterance, UInt64?) -> Void)?
    var onStart: (() -> Void)?
    var onTooLong: (() -> Void)?
    private var manual = false
    private var released: UInt64?
    private var started: UInt64?
    var onLevel: ((Float) -> Void)? { didSet { engine.onLevel = onLevel } }
    var isRunning: Bool { engine.isRunning }
    /// Is this already a complete command? (The on-device checks model answers in about 0.1 s.)
    var isComplete: ((String) async -> Bool)?
    /// Bumped by new speech, so a completeness answer that arrives late is ignored.
    private var pauseToken = 0

    private static let supported: Set<String> = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]

    init(remote: VoiceEngine.RemoteASR? = nil) throws {
        var config = VoiceEngine.Config(modelDir: LocalModels.speechModelDir)
        config.remote = remote
        let lang = Locale.current.language.languageCode?.identifier ?? "en"
        config.language = Self.supported.contains(lang) ? lang : "en"
        engine = try VoiceEngine(config: config)
        // A hold always waits for key-up, regardless of punctuation or pauses.
        engine.onSpeechStart = { [weak self] in self?.pauseToken += 1; self?.onStart?() }
        engine.onResume = engine.onSpeechStart
        engine.onHoldLimit = { [weak self] in
            guard let self, self.manual else { return }
            self.stop()
            self.onTooLong?()
        }
        engine.onUtterance = { [weak self] u in
            guard let self, let started = self.started, u.endpointUptime >= started else { return }
            self.pauseToken += 1
            if self.manual {
                guard self.released != nil, u.reason == .commit else { return }
                self.started = nil
            }
            self.onFinal?(u, self.released)
        }
        engine.onPause = { [weak self] text in
            guard let self, !self.manual, self.engine.isRunning else { return }
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.last.map({ ".?!。？！".contains($0) }) == true && t.split(separator: " ").count >= 2 {
                self.engine.commit(ifPausedOn: text)
                return
            }
            // Commit only if the user is still quiet when the answer comes back.
            self.pauseToken += 1
            let token = self.pauseToken
            Task { @MainActor [weak self] in
                guard let self, let check = self.isComplete, await check(t), token == self.pauseToken else { return }
                self.engine.commit(ifPausedOn: text)
            }
        }
    }

    func start(held: Bool = false) throws {
        guard !engine.isRunning else { return }
        pauseToken += 1; manual = held; released = nil
        started = DispatchTime.now().uptimeNanoseconds
        try engine.start(manualEndpoint: held)
    }

    func finishHold() {
        guard manual, engine.isRunning else { return }
        released = DispatchTime.now().uptimeNanoseconds
        engine.stop(discardingUtterance: false)
    }

    func discardReleasedCommand() {
        if manual && released != nil { stop() }
    }

    func stop() {
        pauseToken += 1; started = nil; released = nil
        engine.stop(discardingUtterance: true)
    }
}

enum VoiceFactory {
    static var modelInstalled: Bool { LocalModels.speechInstalled }

    /// On-device recognition, or the cloud service chosen in Settings.
    @MainActor static func make() throws -> Voice {
        if SpeechSettings.backend == .cloud {
            guard let remote = SpeechSettings.remote else { throw VoiceSetupError.cloudNotSet }
            return try Voice(remote: remote)
        }
        guard modelInstalled else { throw VoiceSetupError.modelMissing }
        return try Voice()
    }
}

enum VoiceSetupError: LocalizedError {
    case modelMissing, cloudNotSet
    var errorDescription: String? {
        switch self {
        case .modelMissing: "The speech model isn’t downloaded yet — get it in Parachute’s Settings › Voice"
        case .cloudNotSet: "Choose a speech service and add its key in Parachute’s Settings › Voice"
        }
    }
}
