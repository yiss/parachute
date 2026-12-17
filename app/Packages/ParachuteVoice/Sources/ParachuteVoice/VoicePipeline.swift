import Foundation

enum PipelineEvent: Sendable {
    case speechStart
    case partial(String)
    case pause(String)
    case final(VoiceEngine.Utterance)
    case level(Float)
}

@inline(__always) func uptimeNanoseconds() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

/// The processing core shared by the microphone and external (file / replay) sources. Everything runs on `queue`;
/// GPU work goes to the ASR worker's queue and its results come back here.
///
/// Per 32 ms chunk: Silero VAD → level → onset / endpoint state machine. While speaking, the growing segment is
/// re-transcribed every `partialInterval` (skipped if the GPU is still busy). Once the trailing silence reaches
/// `tailPadding`, the would-be final (segment trimmed to speech end + `tailPadding`) is transcribed speculatively; when
/// the endpoint comes (`endSilence`, or `commit()`), that text is the final and is emitted at once.
final class VoicePipeline: @unchecked Sendable {
    let queue = DispatchQueue(label: "parachute.voice.pipeline", qos: .userInteractive)
    private let asr: ASRWorker
    private let vad: SileroVAD
    private let config: VoiceEngine.Config
    private let emit: @Sendable (PipelineEvent) -> Void

    private enum State { case idle, onset(start: Int, speech: Int, silence: Int), speech }
    private enum JobKind { case partial, prefinal, final, warm }

    private struct PendingFinal {
        let segment: Int, key: Int, reason: VoiceEngine.Utterance.Reason
        let speechEnd: UInt64, endpoint: UInt64, audioSamples: Int
    }

    // Sample counts derived from the config.
    private let rate = 16_000
    private let chunk = SileroVAD.chunkSize
    private let partialSamples, endSilenceSamples, minSpeechSamples, tailSamples, prerollSamples, maxSegmentSamples: Int
    private let onsetAbortSamples: Int
    private let threshold, negThreshold: Float

    // State (confined to `queue`).
    private var state = State.idle
    private var pending: [Float] = []
    private var total = 0                 // samples run through the VAD so far
    private var drainEnd = 0, drainTime: UInt64 = 0
    private var history: [Float] = []     // recent audio while idle, for pre-roll
    private var segmentID = 0
    private var segment: [Float] = []
    private var segmentStart = 0
    private var silenceStart: Int?
    private var speechEndTime: UInt64 = 0
    private var lastPartialAt = 0
    private var lastPartialText = ""
    private var prefinal: (key: Int, text: String?, seconds: Double)?
    private var awaiting: PendingFinal?
    private var inFlight = 0
    private var lastASRDone: UInt64 = 0
    private var level: Float = 0
    private var running = false
    private var inputPump: (() -> [Float])?
    private var pumpTimer: DispatchSourceTimer?

    init(config: VoiceEngine.Config, asr: ASRWorker, emit: @escaping @Sendable (PipelineEvent) -> Void) throws {
        self.config = config
        self.asr = asr
        self.emit = emit
        vad = try SileroVAD()
        func samples(_ s: Double) -> Int { max(0, Int((s * 16_000).rounded())) }
        partialSamples = max(chunk, samples(config.partialInterval))
        endSilenceSamples = max(chunk, samples(config.endSilence))
        minSpeechSamples = samples(config.minSpeech)
        tailSamples = min(samples(config.tailPadding), endSilenceSamples)
        prerollSamples = samples(config.preRoll)
        maxSegmentSamples = samples(min(max(config.maxSegment, 1), 35))
        onsetAbortSamples = samples(0.25)
        threshold = config.threshold
        negThreshold = max(config.threshold - 0.15, 0.01)
    }

    // MARK: control (call from any thread)

    func start() { queue.async { self.resetLocked(); self.running = true } }

    /// With `flush`, an utterance in progress is finalized first; a final already being transcribed is always delivered.
    func stop(flush: Bool) {
        queue.async {
            if flush {
                self.pump()
                if case .speech = self.state { self.finalize(.commit) }
            } else {
                self.awaiting = nil
            }
            self.running = false
            let keep = self.awaiting
            self.resetLocked()
            self.awaiting = keep
        }
    }

    /// Sets the microphone source; the pipeline then pulls from it every 10 ms. Pass nil to stop pulling.
    func setInputPump(_ pump: (@Sendable () -> [Float])?) {
        queue.async {
            self.inputPump = pump
            self.pumpTimer?.cancel()
            self.pumpTimer = nil
            guard pump != nil else { return }
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.pump() }
            timer.resume()
            self.pumpTimer = timer
        }
    }

    func feed(_ samples: [Float]) { queue.async { self.ingest(samples) } }

    /// Pulls from `inputPump` (the microphone) and processes it. Called by the capture timer.
    func pump() {
        guard let pump = inputPump else { return }
        let samples = pump()
        if !samples.isEmpty { ingest(samples) }
    }

    func commit() {
        queue.async {
            self.pump()
            if case .speech = self.state { self.finalize(.commit) }
        }
    }

    // MARK: processing (on `queue`)

    private func resetLocked() {
        state = .idle
        pending.removeAll(keepingCapacity: true)
        history.removeAll(keepingCapacity: true)
        segment.removeAll(keepingCapacity: true)
        segmentID += 1           // invalidates any job still in flight
        silenceStart = nil
        prefinal = nil
        awaiting = nil
        vad.reset()
    }

    private func ingest(_ samples: [Float]) {
        guard running else { return }
        pending.append(contentsOf: samples)
        drainTime = uptimeNanoseconds()
        drainEnd = total + pending.count
        var offset = 0
        while pending.count - offset >= chunk {
            pending.withUnsafeBufferPointer { buf in
                processChunk(UnsafeBufferPointer(rebasing: buf[offset..<(offset + chunk)]))
            }
            offset += chunk
        }
        if offset > 0 { pending.removeFirst(offset) }
    }

    /// Estimated uptime at which absolute sample `s` arrived.
    private func arrival(of s: Int) -> UInt64 {
        let behind = UInt64(max(0, drainEnd - s)) * 1_000_000_000 / UInt64(rate)
        return drainTime > behind ? drainTime - behind : drainTime
    }

    private func processChunk(_ buf: UnsafeBufferPointer<Float>) {
        let prob = vad.process(buf)
        let chunkStart = total
        total += chunk
        updateLevel(buf)

        switch state {
        case .idle:
            appendHistory(buf)
            if prob >= threshold {
                state = .onset(start: chunkStart, speech: chunk, silence: 0)
                warmIfIdle(force: true)
                if minSpeechSamples <= chunk { beginSegment(onset: chunkStart) }
            }
        case .onset(let start, var speech, var silence):
            appendHistory(buf)
            if prob >= threshold { speech += chunk; silence = 0 }
            else if prob < negThreshold { silence += chunk }
            else { speech += chunk }
            if speech >= minSpeechSamples {
                beginSegment(onset: start)
            } else if silence >= onsetAbortSamples {
                state = .idle
            } else {
                state = .onset(start: start, speech: speech, silence: silence)
            }
        case .speech:
            segment.append(contentsOf: buf)
            if prob >= threshold {
                if silenceStart != nil { silenceStart = nil; prefinal = nil }
            } else if prob < negThreshold, silenceStart == nil {
                silenceStart = chunkStart
                speechEndTime = arrival(of: chunkStart)
            }
            let silence = silenceStart.map { total - $0 } ?? 0
            if silence >= endSilenceSamples {
                finalize(.silence)
                return
            }
            if total - segmentStart >= maxSegmentSamples {
                let stillSpeaking = silenceStart == nil
                finalize(.maxLength)
                if stillSpeaking { beginSegment(onset: total, preroll: false) }
                return
            }
            if let s = silenceStart, silence >= tailSamples {
                let key = s + tailSamples
                if prefinal?.key != key {
                    prefinal = (key, nil, 0)
                    schedule(.prefinal, audio: audio(upTo: key), key: key)
                }
            } else if total - lastPartialAt >= partialSamples, inFlight == 0 {
                lastPartialAt = total
                schedule(.partial, audio: segment, key: total)
            } else {
                warmIfIdle(force: false)
            }
        }
    }

    private func appendHistory(_ buf: UnsafeBufferPointer<Float>) {
        history.append(contentsOf: buf)
        let cap = prerollSamples + 2 * rate
        if history.count > cap + rate { history.removeFirst(history.count - cap) }
    }

    private func beginSegment(onset: Int, preroll: Bool = true) {
        segmentID += 1
        let from = preroll ? max(onset - prerollSamples, total - history.count) : total
        let keep = total - from
        segment = keep > 0 ? Array(history.suffix(keep)) : []
        segmentStart = total - segment.count
        history.removeAll(keepingCapacity: true)
        silenceStart = nil
        prefinal = nil
        lastPartialAt = onset
        lastPartialText = ""
        state = .speech
        emit(.speechStart)
    }

    private func audio(upTo end: Int) -> [Float] {
        Array(segment[0..<max(0, min(segment.count, end - segmentStart))])
    }

    private func finalize(_ reason: VoiceEngine.Utterance.Reason) {
        let now = uptimeNanoseconds()
        let end: Int
        if let s = silenceStart, total - s >= tailSamples { end = s + tailSamples } else { end = total }
        let pf = PendingFinal(segment: segmentID, key: end, reason: reason,
                              speechEnd: silenceStart != nil ? speechEndTime : now, endpoint: now,
                              audioSamples: end - segmentStart)
        if let p = prefinal, p.key == end {
            if let text = p.text { emitFinal(pf, text: text, seconds: p.seconds, reused: true) }
            else { awaiting = pf }  // the speculative pass is still running; it completes this final
        } else {
            awaiting = pf
            schedule(.final, audio: audio(upTo: end), key: end)
        }
        state = .idle
        segment.removeAll(keepingCapacity: true)
        silenceStart = nil
        prefinal = nil
    }

    private func emitFinal(_ pf: PendingFinal, text: String, seconds: Double, reused: Bool) {
        let u = VoiceEngine.Utterance(
            text: text, reason: pf.reason, audioDuration: Double(pf.audioSamples) / Double(rate),
            asrSeconds: seconds, reusedPrefinal: reused,
            speechEndUptime: pf.speechEnd, endpointUptime: pf.endpoint, finalUptime: uptimeNanoseconds())
        emit(.final(u))
    }

    private func warmIfIdle(force: Bool) {
        guard config.keepWarm, inFlight == 0 else { return }
        let idleFor = Double(uptimeNanoseconds() &- lastASRDone) / 1e9
        if force || idleFor >= 0.2 { schedule(.warm, audio: [], key: 0) }
    }

    private func schedule(_ kind: JobKind, audio: [Float], key: Int) {
        inFlight += 1
        let seg = segmentID
        let language = config.language
        asr.queue.async { [asr] in
            if kind == .warm {
                asr.keepWarm()
                self.queue.async { self.complete(kind, segment: seg, key: key, text: "", seconds: 0) }
                return
            }
            let (text, seconds) = asr.transcribe(audio, language: language)
            self.queue.async { self.complete(kind, segment: seg, key: key, text: text, seconds: seconds) }
        }
    }

    private func complete(_ kind: JobKind, segment seg: Int, key: Int, text: String, seconds: Double) {
        inFlight -= 1
        lastASRDone = uptimeNanoseconds()
        switch kind {
        case .warm:
            return
        case .final, .prefinal:
            if let a = awaiting, a.segment == seg, a.key == key {
                awaiting = nil
                emitFinal(a, text: text, seconds: seconds, reused: kind == .prefinal)
                return
            }
            if kind == .prefinal, seg == segmentID, case .speech = state, prefinal?.key == key {
                prefinal = (key, text, seconds)
                if text != lastPartialText { lastPartialText = text; emit(.partial(text)) }
                emit(.pause(text))
            }
        case .partial:
            guard seg == segmentID, case .speech = state, !text.isEmpty, text != lastPartialText else { return }
            lastPartialText = text
            emit(.partial(text))
        }
    }

    private func updateLevel(_ buf: UnsafeBufferPointer<Float>) {
        var sum: Float = 0
        for x in buf { sum += x * x }
        let rms = (sum / Float(buf.count)).squareRoot()
        let db = 20 * log10f(rms + 1e-9)
        let target = min(max((db + 55) / 45, 0), 1)
        level += (target > level ? 0.6 : 0.2) * (target - level)
        emit(.level(level))
    }
}
