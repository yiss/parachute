// d1-bench: end-to-end client latency against the d1 sidecar (JSON + base64 + HTTP + inference).
//   swift run -c release d1-bench [--url http://127.0.0.1:9931] [--runs 20] [--expect "Did ... appear?"]
//                                 [--box "the Save button"] <image.jpg>...
import Foundation
import ParachuteD1

func usage() -> Never {
    FileHandle.standardError.write(Data("""
    usage: d1-bench [--url URL] [--runs N] [--expect TEXT] [--box WHAT] <image.jpg>...

    """.utf8))
    exit(2)
}

var url = "http://127.0.0.1:9931", runs = 20, expect: String?, box: String?, paths: [String] = []
var args = CommandLine.arguments.dropFirst()
@MainActor func value() -> String {
    guard let v = args.popFirst() else { usage() }
    return v
}
while let arg = args.popFirst() {
    switch arg {
    case "--url": url = value()
    case "--runs":
        guard let n = Int(value()), n > 0 else { usage() }
        runs = n
    case "--expect": expect = value()
    case "--box": box = value()
    case "-h", "--help": usage()
    default: paths.append(arg)
    }
}
if paths.isEmpty { usage() }

let images = try paths.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
let client = D1Client(baseURL: url)
guard await client.health() else {
    print("d1 sidecar not ready at \(url) (start it with sidecars/d1/run.sh)")
    exit(1)
}

func report(_ name: String, _ ms: [Double], _ note: String) {
    let s = ms.sorted()
    func q(_ p: Double) -> Double { s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))] }
    let mean = s.reduce(0, +) / Double(s.count)
    print(String(format: "%-22@ n=%3d  p50 %7.1f ms  p95 %7.1f ms  mean %7.1f ms  %@",
                 name as NSString, s.count, q(0.5), q(0.95), mean, note as NSString))
}

func time(_ body: () async throws -> D1Response) async throws -> (Double, D1Response) {
    let t0 = ContinuousClock.now
    let r = try await body()
    let d = ContinuousClock.now - t0
    return (Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15, r)
}

// Warm-up: one untimed call per shape.
_ = try await client.query(state: nil, images: [images[0]], questions: D1Questions.keyframe(expect: expect))
_ = try await client.query(state: "hello", questions: D1Questions.intent)

var ms: [Double] = [], server: [Double] = [], last = ""
for i in 0..<runs {
    let image = images[i % images.count]
    let (dt, r) = try await time { try await client.query(state: nil, images: [image], questions: D1Questions.keyframe(expect: expect)) }
    ms.append(dt)
    if let s = r.serverMilliseconds { server.append(s) }
    let a = r.answers
    last = String(format: "modal %.2f loading %.2f error %.2f kind %@%@ (%d tok)",
                  a.probability("modal_open") ?? -1, a.probability("loading") ?? -1,
                  a.probability("error_visible") ?? -1, a["screen_kind"]?.choice ?? "?",
                  a.probability("expectation_met").map { String(format: " expect %.2f", $0) } ?? "",
                  r.inputTokens ?? 0)
}
report("keyframe", ms, last)
if !server.isEmpty {
    let overhead = zip(ms, server).map { $0 - $1 }
    report("  client overhead", overhead, "(client time − server time)")
}

ms = []
for _ in 0..<runs {
    let (dt, r) = try await time { try await client.query(state: "open safari and search for flights to lisbon", questions: D1Questions.intent) }
    ms.append(dt)
    last = "intent \(r.answers["intent"]?.choice ?? "?") complete \(String(format: "%.2f", r.answers.probability("command_complete") ?? -1))"
}
report("intent (text)", ms, last)

if let box {
    ms = []
    for i in 0..<runs {
        let (dt, r) = try await time { try await client.query(state: nil, images: [images[i % images.count]], questions: D1Questions.locate(box)) }
        ms.append(dt)
        if let b = r.answers["target"]?.box {
            last = String(format: "box l %.3f t %.3f r %.3f b %.3f conf %.2f", b.rect.minX, b.rect.minY, b.rect.maxX, b.rect.maxY, b.confidence)
        } else {
            last = "not found"
        }
    }
    report("box", ms, last)
}
