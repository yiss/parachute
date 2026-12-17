// Latency table for the DeepSeek llm: cold vs primed; text vs inline images vs uploaded images.
//
//     DEEPSEEK_API_KEY=… swift run -c release llm-latency [REPS]
import CoreTestKit
import Foundation
import ParachuteCore

enum Context { case text, image, video }

struct Samples {
    var firstToken: [Double] = []
    var firstTool: [Double] = []
    var total: [Double] = []
    var prime: [Double] = []
    var prompt: [Double] = []
    var hit: [Double] = []
}

func ms(_ d: Duration) -> Double { Double(d / .microseconds(1)) / 1000 }

func stat(_ v: [Double]) -> String {
    guard !v.isEmpty else { return "—" }
    let s = v.sorted()
    return String(format: "%.0f (%.0f–%.0f)", s[s.count / 2], s[0], s[s.count - 1])
}

func build(_ ctx: Context, _ frames: [ScreenImage]) -> Conversation {
    var conv = Conversation()
    conv.appendNote("[session \(TestKit.nonce())]")
    switch ctx {
    case .text: break
    case .image:
        conv.appendScreen(header: "[f0 +0.00s full display 1 \(frames[0].width)x\(frames[0].height)]", image: frames[0])
    case .video:
        for (i, f) in frames.enumerated() {
            let kind = i == 0 ? "full" : "atlas A=(0,0)"
            conv.appendScreen(header: String(format: "[f%d +%.2fs %@ display 1 %dx%d]", i, Double(i) * 0.7, kind, f.width, f.height), image: f)
        }
    }
    conv.appendAX(TestKit.fakeSafariAX())
    return conv
}

func one(_ llm: LLM, _ ctx: Context, primed: Bool, _ frames: [ScreenImage], _ out: inout Samples) async throws {
    var conv = build(ctx, frames)
    if primed {
        let start = ContinuousClock.now
        _ = try await llm.prime(conv)
        out.prime.append(ms(ContinuousClock.now - start))
    }
    conv.appendUser("go back to the previous page")
    let turn = try await llm.decide(conv)
    if let d = turn.timings.firstToken { out.firstToken.append(ms(d)) }
    if let d = turn.timings.firstToolCall { out.firstTool.append(ms(d)) }
    out.total.append(ms(turn.timings.total))
    let u = turn.usage ?? Usage()
    out.prompt.append(Double(u.promptTokens))
    out.hit.append(u.cacheHitRatio * 100)
}

guard let config = LLMConfig.fromEnvironment() else {
    print("set DEEPSEEK_API_KEY")
    exit(1)
}
let reps = CommandLine.arguments.dropFirst().first.flatMap(Int.init) ?? 5
let llm = LLM(config: config)

let start = ContinuousClock.now
let w = try await llm.warm()
print(String(format: "connect + first request: %.0f ms (%@)", ms(ContinuousClock.now - start), w.networkProtocol ?? "?"))
var rtt: [Double] = []
for _ in 0..<5 { rtt.append(ms(try await llm.warm().latency)) }
print("warm round trip (GET /models): \(stat(rtt)) ms\n")

let frames = TestKit.sampleFrames(6)
let bytes = frames.reduce(0) { $0 + $1.jpeg.count }
print("6 frames: \(bytes / 1024) KB JPEG (\(bytes * 4 / 3 / 1024) KB as base64)")

// The same frames uploaded once through the Files API (done when a keyframe arrives, off the
// critical path); requests then reference them by file_id.
var uploaded: [ScreenImage] = []
var uploadMs: [Double] = []
for f in frames {
    let t = ContinuousClock.now
    let id = try await llm.uploadImage(f)
    uploadMs.append(ms(ContinuousClock.now - t))
    uploaded.append(f.withFileID(id))
}
print("upload per frame (Files API): \(stat(uploadMs)) ms\n")

let cases: [(String, Context, [ScreenImage])] = [
    ("Text (AX map)", .text, frames),
    ("1 image (1280 px) + AX", .image, frames),
    ("6 frames (1×1280 + 5×640) + AX", .video, frames),
    ("6 frames, file_id + AX", .video, uploaded),
]
func runAll() async throws -> [[Samples]] {
    var results = Array(repeating: [Samples(), Samples()], count: cases.count)
    for r in 0..<reps {
        for (i, c) in cases.enumerated() {
            for primed in [false, true] {
                try await one(llm, c.1, primed: primed, c.2, &results[i][primed ? 1 : 0])
            }
        }
        FileHandle.standardError.write(Data("rep \(r + 1)/\(reps) done\n".utf8))
    }
    return results
}
let results = try await runAll()

print("Median (min–max) over \(reps) runs, ms. Decision = streaming request with tools.\n")
print("| Context | Mode | Prompt tok | Cache hit % | Prime | First token | First tool call | Total |")
print("|---|---|---|---|---|---|---|---|")
for (i, c) in cases.enumerated() {
    for (p, mode) in ["cold", "primed"].enumerated() {
        let s = results[i][p]
        print("| \(c.0) | \(mode) | \(stat(s.prompt)) | \(stat(s.hit)) | \(stat(s.prime)) | \(stat(s.firstToken)) | \(stat(s.firstTool)) | \(stat(s.total)) |")
    }
}
for f in uploaded {
    if let id = f.fileID { try? await llm.deleteFile(id) }
}
