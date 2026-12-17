import Foundation
import Testing
@testable import ParachuteVoice

@Test func sileroMatchesPyTorch() throws {
    let url = try #require(Bundle.module.url(forResource: "silero_reference", withExtension: "bin"))
    let data = try Data(contentsOf: url)
    let n = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
    var floats = [Float](repeating: 0, count: n * 512 + n)
    _ = floats.withUnsafeMutableBytes { data.copyBytes(to: $0, from: 4..<data.count) }
    let vad = try SileroVAD()
    var maxDiff: Float = 0
    for i in 0..<n {
        let p = floats.withUnsafeBufferPointer { vad.process(UnsafeBufferPointer(rebasing: $0[(i * 512)..<((i + 1) * 512)])) }
        maxDiff = max(maxDiff, abs(p - floats[n * 512 + i]))
    }
    #expect(maxDiff < 1e-3, "max |swift - torch| = \(maxDiff)")
    print("silero: \(n) chunks, max |swift - torch| = \(maxDiff)")
}

@Test func sileroSpeed() throws {
    let vad = try SileroVAD()
    let chunk = (0..<512).map { Float(sin(Double($0) * 0.05)) * 0.1 }
    let t0 = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<1000 { _ = chunk.withUnsafeBufferPointer { vad.process($0) } }
    let perChunk = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1000 / 1000
    print(String(format: "silero: %.1f µs per 32 ms chunk", perChunk))
}
