@preconcurrency import AVFoundation
import Foundation
import os

/// Microphone capture through an `AVAudioSinkNode` (called on the real-time I/O thread every hardware buffer, so no
/// extra tap latency), into a lock-free ring buffer. The pipeline queue drains it and resamples to 16 kHz mono.
final class AudioCapture: @unchecked Sendable {
    private static let log = Logger(subsystem: "Parachute", category: "voice.capture")
    private var engine = AVAudioEngine()
    private let ring = SPSCRingBuffer()
    private var sink: AVAudioSinkNode?
    private var converter: AVAudioConverter?
    private var deviceFormat: AVAudioFormat?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var drained: [Float] = []
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 16_384)
    private var configObserver: NSObjectProtocol?
    private(set) var voiceProcessingActive = false
    var onConfigurationChange: (@Sendable () -> Void)?

    /// Call on the main thread.
    func start(voiceProcessing: Bool) throws {
        let input = engine.inputNode
        if voiceProcessing {
            do {
                try input.setVoiceProcessingEnabled(true)
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    .init(enableAdvancedDucking: false, duckingLevel: .min)
                voiceProcessingActive = true
            } catch {
                Self.log.error("voice processing unavailable: \(error.localizedDescription, privacy: .public)")
                voiceProcessingActive = false
            }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw VoiceEngine.VoiceError.noInputDevice }
        deviceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1,
                                     interleaved: false)
        converter = AVAudioConverter(from: deviceFormat!, to: target)
        converter?.sampleRateConverterQuality = AVAudioQuality.medium.rawValue

        let ring = self.ring
        let channels = Int(format.channelCount)
        let interleaved = format.isInterleaved
        let scratch = self.scratch
        // Channel 0 only: with voice processing some devices report extra channels that carry no processed audio.
        let sink = AVAudioSinkNode { _, frameCount, abl -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl))
            guard let data = buffers.first?.mData else { return noErr }
            let frames = Int(frameCount)
            let src = data.assumingMemoryBound(to: Float.self)
            if interleaved && channels > 1 {
                let n = min(frames, 16_384)
                for i in 0..<n { scratch[i] = src[i * channels] }
                ring.write(scratch, count: n)
            } else {
                ring.write(src, count: frames)
            }
            return noErr
        }
        self.sink = sink
        engine.attach(sink)
        engine.connect(input, to: sink, format: format)
        ring.reset()
        engine.prepare()
        try engine.start()

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            Self.log.info("audio configuration changed")
            self?.onConfigurationChange?()
        }
    }

    deinit { scratch.deallocate() }

    /// Call on the main thread.
    func stop() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine.stop()
        if let sink { engine.disconnectNodeInput(sink); engine.detach(sink) }
        sink = nil
        if voiceProcessingActive { try? engine.inputNode.setVoiceProcessingEnabled(false) }
        voiceProcessingActive = false
        engine = AVAudioEngine()
    }

    /// Drains the ring buffer and returns its contents at 16 kHz mono. Call from the pipeline queue only.
    func pull() -> [Float] {
        drained.removeAll(keepingCapacity: true)
        ring.drain(into: &drained)
        guard !drained.isEmpty, let converter, let deviceFormat else { return [] }
        let n = drained.count
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: deviceFormat, frameCapacity: AVAudioFrameCount(n)) else { return [] }
        inBuf.frameLength = AVAudioFrameCount(n)
        drained.withUnsafeBufferPointer { inBuf.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
        let outCap = AVAudioFrameCount(Double(n) * 16_000 / deviceFormat.sampleRate) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outCap) else { return [] }
        nonisolated(unsafe) var consumed = false
        var error: NSError?
        converter.convert(to: outBuf, error: &error) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true
            status.pointee = .haveData
            return inBuf
        }
        guard error == nil, outBuf.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: Int(outBuf.frameLength)))
    }
}
