@preconcurrency import AVFoundation
import Foundation

/// Speech → text for Parachute: microphone (or any 16 kHz source) → Silero VAD → Cohere Transcribe Nano on Metal.
///
/// - `onSpeechStart` when the VAD has heard `minSpeech` of speech.
/// - `onPartial` with the re-transcribed growing segment, about every `partialInterval` while speaking.
/// - `onPause` once the trailing silence reaches `tailPadding`: the text is what the final will be if the person
///   doesn't resume, and `commit()` now returns it instantly. Use it for semantic endpointing.
/// - `onFinal` / `onUtterance` at the end of the utterance (`endSilence` of silence, `commit()`, or `maxSegment`).
/// - `onLevel`, a smoothed 0...1 input level per 32 ms chunk (~31 Hz).
///
/// All callbacks are delivered on the main actor. Create one engine at launch and keep it: loading takes ~60 ms and
/// the model uses ~500 MB of GPU memory.
@MainActor
public final class VoiceEngine {
    public struct Config: Sendable {
        /// One of cohere-metal's 14 languages (en, fr, de, es, it, pt, nl, pl, el, ar, ja, ko, vi, zh), or "auto"
        /// (weak on clips under ~4 s, so pin it).
        public var language = "en"
        /// Seconds between partial re-transcriptions while speaking. A partial is skipped if the GPU is still busy.
        public var partialInterval = 0.3
        /// Trailing silence that ends an utterance.
        public var endSilence = 0.6
        /// Speech needed before `onSpeechStart` (filters clicks and short noises).
        public var minSpeech = 0.15
        /// Audio kept after the end of speech, and the silence after which `onPause` fires and the final is
        /// transcribed speculatively.
        public var tailPadding = 0.15
        /// For local push-to-talk only: prepare a transcript during a quiet tail. Release is
        /// still required. Any new audible sample invalidates the prepared transcript.
        public var prepareHeldTranscript = true
        /// Audio kept before the detected onset.
        public var preRoll = 0.3
        /// Longest segment; a longer utterance is split into several finals. Up to 30 s stays a single GPU pass.
        public var maxSegment = 30.0
        /// Silero speech probability threshold (silence is below `threshold - 0.15`).
        public var threshold: Float = 0.5
        /// Keep the GPU clocks up while speech is active (see cohere-metal "Latency after idle").
        public var keepWarm = true
        /// Apple voice processing on the microphone: echo cancellation, noise suppression, AGC.
        public var voiceProcessing = true
        /// Folder with the exported model (`scripts/setup-asr.sh`).
        public var modelDir: URL
        /// Transcribe in the cloud instead of on the GPU. Live partials are off (one request per
        /// utterance), as is keep-warm.
        public var remote: RemoteASR?

        public init(modelDir: URL = VoiceEngine.defaultModelDirectory) {
            self.modelDir = modelDir
        }
    }

    /// A cloud transcription service with the OpenAI `/audio/transcriptions` API.
    public struct RemoteASR: Sendable {
        /// e.g. `https://api.groq.com/openai/v1`.
        public var baseURL: URL
        public var apiKey: String
        public var model: String
        public init(baseURL: URL, apiKey: String, model: String) {
            self.baseURL = baseURL; self.apiKey = apiKey; self.model = model
        }
    }

    public struct Utterance: Sendable {
        public enum Reason: String, Sendable { case silence, commit, maxLength }
        public let text: String
        public let reason: Reason
        /// Seconds of audio transcribed.
        public let audioDuration: Double
        /// GPU wall time of the transcription that produced `text`.
        public let asrSeconds: Double
        /// True when the text came from the speculative pass started at `tailPadding` of silence.
        public let reusedPrefinal: Bool
        /// `DispatchTime` uptime (ns): estimated last speech sample (VAD or held audio tail), when the endpoint was decided, and
        /// when the text was ready (before the hop to the main actor).
        public let speechEndUptime: UInt64
        public let endpointUptime: UInt64
        public let finalUptime: UInt64
        /// Endpoint decision → final text, in seconds.
        public var endpointToFinal: Double { Double(finalUptime &- endpointUptime) / 1e9 }
        /// End of speech → final text, in seconds (includes the `endSilence` wait for silence endpoints).
        public var speechEndToFinal: Double { Double(finalUptime &- speechEndUptime) / 1e9 }
    }

    public enum Source: Sendable { case microphone, external }

    public enum VoiceError: LocalizedError {
        case modelMissing(URL), noInputDevice, microphoneNotAuthorized
        public var errorDescription: String? {
            switch self {
            case .modelMissing(let url): "ASR model not found in \(url.path). Run scripts/setup-asr.sh."
            case .noInputDevice: "No audio input device."
            case .microphoneNotAuthorized: "Microphone access has not been granted."
            }
        }
    }

    nonisolated public static let defaultModelDirectory: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Parachute/models/asr-nano-q8q4", isDirectory: true)

    public var onSpeechStart: (() -> Void)?
    public var onResume: (() -> Void)?
    public var onHoldLimit: (() -> Void)?
    public var onPartial: ((String) -> Void)?
    public var onPause: ((String) -> Void)?
    public var onFinal: ((String) -> Void)?
    public var onUtterance: ((Utterance) -> Void)?
    public var onLevel: ((Float) -> Void)?

    public let config: Config
    public private(set) var isRunning = false
    public private(set) var source: Source?
    /// True when Apple voice processing is active on the microphone.
    public var voiceProcessingActive: Bool { capture?.voiceProcessingActive ?? false }

    private let asr: ASRWorker
    private let pipeline: VoicePipeline
    private let relay: Relay
    private var capture: AudioCapture?

    /// Loads the ASR model (~60 ms) and warms the GPU kernels in the background.
    public init(config: Config = Config()) throws {
        var config = config
        if config.remote != nil {
            config.partialInterval = 86_400
            config.keepWarm = false
        }
        self.config = config
        asr = try config.remote.map(ASRWorker.init(remote:)) ?? ASRWorker(modelDirectory: config.modelDir)
        let relay = Relay()
        self.relay = relay
        pipeline = try VoicePipeline(config: config, asr: asr) { event in
            DispatchQueue.main.async { MainActor.assumeIsolated { relay.engine?.deliver(event) } }
        }
        relay.engine = self
        if !asr.isRemote { asr.queue.async { [asr] in asr.keepWarm() } }  // compiles/caches pipelines before the first utterance
    }

    isolated deinit {
        stop(discardingUtterance: true)
    }

    /// GPU memory currently allocated by the ASR engine, in bytes.
    public var gpuMemoryBytes: Int { asr.gpuAllocatedBytes }

    private var manualEndpoint = false

    /// `.external` processes samples from `feed`. Manual sessions keep pauses within one
    /// utterance until commit or stop, subject to the configured maximum segment duration.
    public func start(source: Source = .microphone, manualEndpoint: Bool = false) throws {
        guard !isRunning else { return }
        if source == .microphone {
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                throw VoiceError.microphoneNotAuthorized
            }
            let capture = AudioCapture()
            try capture.start(voiceProcessing: config.voiceProcessing)
            capture.onConfigurationChange = { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.restartMicrophone() } }
            }
            self.capture = capture
            pipeline.setInputPump { capture.pull() }
        }
        self.manualEndpoint = manualEndpoint
        pipeline.start(manualEndpoint: manualEndpoint)
        self.source = source
        isRunning = true
    }

    /// Stops listening. An utterance in progress is finalized and still delivered to `onFinal`, unless
    /// `discardingUtterance` is true.
    public func stop(discardingUtterance: Bool = false) {
        guard isRunning else { return }
        pipeline.stop(flush: !discardingUtterance)
        pipeline.setInputPump(nil)
        capture?.stop()
        capture = nil
        isRunning = false
        source = nil
    }

    /// Ends the current utterance now and delivers its final (instantly if `onPause` already fired).
    public func commit() { pipeline.commit() }
    /// Recheck after pumping pending audio, in case the speaker resumed while a check ran.
    public func commit(ifPausedOn text: String) { pipeline.commit(ifPausedOn: text) }

    /// Feeds 16 kHz mono samples in [-1, 1) when started with `.external`. Callable from any thread.
    nonisolated public func feed(_ samples: [Float]) { pipeline.feed(samples) }

    public static func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    /// Exercise the real microphone and resampler without attaching speech recognition,
    /// storing audio or requesting permission. Only a frame count leaves the capture layer.
    @_spi(Diagnostics) public static func checkMicrophone() async throws -> Int {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw VoiceError.microphoneNotAuthorized }
        let capture = AudioCapture()
        try capture.start(voiceProcessing: true)
        defer { capture.stop() }
        var count = 0
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(50))
            count += capture.pull().count
            if count >= 3200 { break }
        }
        return count
    }

    private func restartMicrophone() {
        guard isRunning, source == .microphone else { return }
        stop(discardingUtterance: manualEndpoint)
        try? start(source: .microphone, manualEndpoint: manualEndpoint)
    }

    fileprivate func deliver(_ event: PipelineEvent) {
        switch event {
        case .speechStart: onSpeechStart?()
        case .resumed: onResume?()
        case .holdLimit: onHoldLimit?()
        case .partial(let text): onPartial?(text)
        case .pause(let text): onPause?(text)
        case .final(let u):
            onFinal?(u.text)
            onUtterance?(u)
        case .level(let v): onLevel?(v)
        }
    }
}

@MainActor private final class Relay {
    weak var engine: VoiceEngine?
}
