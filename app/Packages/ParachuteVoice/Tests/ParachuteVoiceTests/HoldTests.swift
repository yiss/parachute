import Foundation
import Synchronization
import Testing
@testable import ParachuteVoice

@Test func backgroundAdaptationIsConservativeAndBounded() {
    var tail = HeldAudioTail()
    tail.observeBackground(Array(repeating: 0.002, count: 2047))
    #expect(tail.quietPeak == 0.001)
    tail.observeBackground([0.2])
    tail.observeBackground([0.002])
    #expect(tail.quietPeak == 0.001)
    tail.observeBackground(Array(repeating: 0.003, count: 2048))
    #expect(tail.quietPeak == 0.004)
    tail.observe([0.01], endingAt: 4096)
    tail.observe(Array(repeating: 0.002, count: 512), endingAt: 4608)
    #expect(tail.canPrepare(start: 1000, end: 4608))
    tail.observe([0.0041], endingAt: 4609)
    #expect(!tail.coversSound(through: 4608))
}

@Test func heldTailUsesAllSamplesAndInvalidatesAtFirstCorrection() {
    var tail = HeldAudioTail()
    tail.observe([0.4, 0.2, 0.0], endingAt: 1003)
    #expect(!tail.canPrepare(start: 1000, end: 1513))
    tail.observe(Array(repeating: 0, count: 511), endingAt: 1514)
    #expect(tail.canPrepare(start: 1000, end: 1514))
    let key = 1514
    tail.observe([0, 0.0001], endingAt: 1516)
    #expect(tail.coversSound(through: key))
    tail.observe([0.002], endingAt: 1517)
    #expect(!tail.coversSound(through: key))
    #expect(!tail.canPrepare(start: 1000, end: 1517))
    #expect(!tail.canPrepare(start: 1517, end: 3000))
    tail.observe([.nan], endingAt: 1518)
    #expect(!tail.coversSound(through: 1517))
    #expect(!HeldAudioTail().canPrepare(start: 0, end: 8000))
}

@Test func overlongHoldNeverFinalizesATruncatedCommand() throws {
    // Force onset on the first block, with a remote placeholder that must never be called.
    var config = VoiceEngine.Config()
    config.threshold = 0
    config.minSpeech = 0
    config.maxSegment = 1
    config.keepWarm = false
    let worker = ASRWorker(remote: .init(baseURL: URL(fileURLWithPath: "/nonexistent"), apiKey: "", model: "unused"))
    let events = Mutex<[String]>([])
    let pipeline = try VoicePipeline(config: config, asr: worker) { event in
        switch event {
        case .speechStart: events.withLock { $0.append("start") }
        case .holdLimit: events.withLock { $0.append("limit") }
        case .final: events.withLock { $0.append("unexpected final") }
        default: break
        }
    }
    pipeline.start(manualEndpoint: true)
    pipeline.feed(Array(repeating: 0, count: 40000))
    pipeline.stop(flush: true)
    pipeline.queue.sync {}
    worker.queue.sync {}
    pipeline.queue.sync {}
    #expect(events.withLock { $0 } == ["start", "limit"])
    pipeline.start(manualEndpoint: true)
    pipeline.feed(Array(repeating: 0, count: 8192))
    pipeline.stop(flush: false)
    pipeline.queue.sync {}
    #expect(events.withLock { $0 } == ["start", "limit", "start"])
}
