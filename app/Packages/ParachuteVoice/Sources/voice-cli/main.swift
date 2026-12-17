@preconcurrency import CohereMetal
import Foundation
import ParachuteVoice

let usage = """
voice-cli: Parachute's voice pipeline (Silero VAD + Cohere Transcribe Nano on Metal).

  voice-cli bench [--runs N] [--idle S] [--model DIR] <wav...>
      Per file: cold (first run in the process) and warm latency (p50/min/p95 of N runs, default 20) and the text.
      With --idle S (default 5, 0 to skip): latency after S s of GPU idle, without and with keepWarm() every 200 ms.
  voice-cli simulate [--gap S] [--no-warm] [--end-silence S] [--tail S] [--commit-on-pause] [--speed X] [--model DIR] <wav...>
      Streams each file in real time (10 ms blocks) through the same VAD/partial/final pipeline as the microphone,
      with S s of silence between files (default 3) and reports end-of-speech -> final latency.
      --commit-on-pause calls commit() from onPause, as semantic endpointing in the core would.
  voice-cli live [--no-vp] [--no-warm] [--end-silence S] [--tail S] [--commit-on-pause] [--model DIR] [--play <wav...>]
      Microphone loop printing partials and finals with latencies. Ctrl-C to quit.
      --play plays the files through the speakers (afplay) while listening and reports true speech end -> final
      (includes speaker + microphone latency, ~10-30 ms).
"""

let args = Array(CommandLine.arguments.dropFirst())

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func positional() -> [String] {
    var out: [String] = []
    var i = 1
    let valued: Set = ["--runs", "--idle", "--model", "--gap", "--end-silence", "--speed", "--tail"]
    while i < args.count {
        if valued.contains(args[i]) { i += 2; continue }
        if !args[i].hasPrefix("--") { out.append(args[i]) }
        i += 1
    }
    return out
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(2)
}

let modelDir = option("--model").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? VoiceEngine.defaultModelDirectory
func ms(_ s: Double) -> String { String(format: "%.1f ms", s * 1000) }
func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
func seconds(since t: UInt64) -> Double { Double(now() &- t) / 1e9 }
setvbuf(stdout, nil, _IOLBF, 0)

func makeConfig() -> VoiceEngine.Config {
    var config = VoiceEngine.Config(modelDir: modelDir)
    if args.contains("--no-warm") { config.keepWarm = false }
    if args.contains("--no-vp") { config.voiceProcessing = false }
    if let s = option("--end-silence").flatMap(Double.init) { config.endSilence = s }
    if let s = option("--tail").flatMap(Double.init) { config.tailPadding = s }
    return config
}

// MARK: - bench

func bench() throws {
    let files = positional()
    guard !files.isEmpty else { fail(usage) }
    let runs = Int(option("--runs") ?? "20") ?? 20
    let idle = Double(option("--idle") ?? "5") ?? 5
    let t0 = now()
    let engine = try Engine(folder: modelDir)
    print("model loaded in \(ms(seconds(since: t0))) from \(modelDir.path)")
    func time(_ audio: [Float]) throws -> (Double, String) {
        let t = now()
        let text = try engine.transcribe(audio, mode: .clean, language: "en").text
        return (seconds(since: t), text)
    }
    print("| file | audio | cold | warm p50 | warm min | warm p95 | text |")
    print("|---|---|---|---|---|---|---|")
    var clips: [(String, [Float])] = []
    for path in files {
        let audio = try AudioLoader.load16kMono(path: path)
        clips.append((path, audio))
        let (cold, text) = try time(audio)
        var times: [Double] = []
        for _ in 0..<runs { times.append(try time(audio).0) }
        times.sort()
        let p = { (q: Double) in times[min(times.count - 1, Int(Double(times.count - 1) * q + 0.5))] }
        print("| \((path as NSString).lastPathComponent) | \(String(format: "%.1f s", Double(audio.count) / 16000)) | \(ms(cold)) | \(ms(p(0.5))) | \(ms(times[0])) | \(ms(p(0.95))) | \(text) |")
    }
    print(String(format: "GPU memory (Metal allocated): %.0f MB", Double(engine.device.currentAllocatedSize) / 1_048_576))
    guard idle > 0 else { return }
    let warmT = now()
    for _ in 0..<10 { try engine.keepWarm() }
    print(String(format: "keepWarm() pass: %.1f ms", seconds(since: warmT) / 10 * 1000))
    for (path, audio) in clips {
        var cold: [Double] = [], warm: [Double] = []
        for _ in 0..<4 {
            Thread.sleep(forTimeInterval: idle)
            cold.append(try time(audio).0)
            let until = Date().addingTimeInterval(idle)
            while Date() < until { try engine.keepWarm(); Thread.sleep(forTimeInterval: 0.2) }
            warm.append(try time(audio).0)
        }
        let fmt = { (xs: [Double]) in xs.map { String(format: "%.0f", $0 * 1000) }.joined(separator: ", ") }
        print("\((path as NSString).lastPathComponent): after \(idle) s idle: [\(fmt(cold))] ms; with keepWarm every 200 ms: [\(fmt(warm))] ms")
    }
}

// MARK: - simulate / live

@MainActor
func attach(_ engine: VoiceEngine, origin: @escaping @MainActor () -> UInt64, onUtterance: @escaping @MainActor (VoiceEngine.Utterance) -> Void) {
    func stamp() -> String { String(format: "[%7.3f]", Double(now() &- origin()) / 1e9) }
    engine.onSpeechStart = { print("\(stamp()) speech start") }
    engine.onPartial = { print("\(stamp()) partial: \($0)") }
    engine.onPause = { [weak engine] text in
        print("\(stamp()) pause (commit-ready): \(text)")
        if args.contains("--commit-on-pause") { engine?.commit() }
    }
    engine.onUtterance = { u in
        print("\(stamp()) FINAL (\(u.reason.rawValue), \(String(format: "%.2f", u.audioDuration)) s audio, asr \(ms(u.asrSeconds))\(u.reusedPrefinal ? ", speculative" : "")): \(u.text)")
        print("          endpoint -> final \(ms(u.endpointToFinal)); VAD speech end -> final \(ms(u.speechEndToFinal))")
        onUtterance(u)
    }
}

@MainActor
func simulate() throws {
    let files = positional()
    guard !files.isEmpty else { fail(usage) }
    let gap = Double(option("--gap") ?? "3") ?? 3
    let speed = Double(option("--speed") ?? "1") ?? 1
    let config = makeConfig()
    let engine = try VoiceEngine(config: config)
    print("gpu memory \(engine.gpuMemoryBytes / 1_048_576) MB, keepWarm \(config.keepWarm), endSilence \(config.endSilence) s")

    // One stream: gap of silence, file, gap, file, ..., gap. Each file's true speech end (last sample above -40 dBFS).
    var stream: [Float] = []
    var trueEnds: [(name: String, sample: Int)] = []
    let silence = [Float](repeating: 0, count: Int(gap * 16000))
    stream += silence
    for path in files {
        let audio = try AudioLoader.load16kMono(path: path)
        let last = audio.lastIndex { abs($0) > 0.01 } ?? audio.count - 1
        trueEnds.append(((path as NSString).lastPathComponent, stream.count + last + 1))
        stream += audio
        stream += silence
    }
    let streamRef = stream
    let startUptime = now() + 50_000_000
    var results: [(String, Double, VoiceEngine.Utterance)] = []
    attach(engine, origin: { startUptime }) { u in
        // Match the final to the file whose true speech end precedes it.
        let audioNow = Double(u.endpointUptime &- startUptime) / 1e9 * speed
        if let idx = trueEnds.lastIndex(where: { Double($0.sample) / 16000 <= audioNow }) {
            let endUptime = startUptime + UInt64(Double(trueEnds[idx].sample) / 16000 / speed * 1e9)
            let e2f = Double(u.finalUptime &- endUptime) / 1e9
            print("          true speech end (\(trueEnds[idx].name)) -> final \(ms(e2f))")
            results.append((trueEnds[idx].name, e2f, u))
        }
    }
    try engine.start(source: .external)
    let block = 160
    let total = streamRef.count
    Thread.detachNewThread {
        var i = 0
        while i < total {
            let deadline = startUptime + UInt64(Double(i + block) / 16000 / speed * 1e9)
            let t = now()
            if deadline > t { usleep(useconds_t((deadline - t) / 1000)) }
            engine.feed(Array(streamRef[i..<min(i + block, total)]))
            i += block
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            MainActor.assumeIsolated {
                print("\n| file | audio | true end → final | endpoint → final | ASR | speculative | text |")
                print("|---|---|---|---|---|---|---|")
                for (name, e2f, u) in results {
                    print("| \(name) | \(String(format: "%.1f s", u.audioDuration)) | \(ms(e2f)) | \(ms(u.endpointToFinal)) | \(ms(u.asrSeconds)) | \(u.reusedPrefinal) | \(u.text) |")
                }
                engine.stop()
                exit(0)
            }
        }
    }
}

@MainActor
func live() async throws {
    guard await VoiceEngine.requestMicrophoneAccess() else {
        fail("Microphone access denied. Grant it to your terminal in System Settings → Privacy & Security → Microphone.")
    }
    let engine = try VoiceEngine(config: makeConfig())
    let start = now()
    // --play: plays each file through the speakers (afplay) while listening, to measure true speech end -> final.
    let files = positional()
    var expectedEnd: (name: String, uptime: UInt64)?
    var results: [(String, Double, VoiceEngine.Utterance)] = []
    attach(engine, origin: { start }) { u in
        guard let e = expectedEnd, u.finalUptime > e.uptime else { return }
        let e2f = Double(u.finalUptime - e.uptime) / 1e9
        print("          true speech end (\(e.name), from afplay start + file offset) -> final \(ms(e2f))")
        results.append((e.name, e2f, u))
    }
    if args.contains("--play"), !files.isEmpty {
        Task { @MainActor in
            for path in files {
                try? await Task.sleep(for: .seconds(2.5))
                let audio = try AudioLoader.load16kMono(path: path)
                let last = audio.lastIndex { abs($0) > 0.01 } ?? audio.count - 1
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
                p.arguments = [path]
                let t = now()
                try p.run()
                expectedEnd = ((path as NSString).lastPathComponent, t + UInt64(Double(last + 1) / 16000 * 1e9))
                print(String(format: "[%7.3f] playing %@", Double(t - start) / 1e9, path))
                while p.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
            }
            try? await Task.sleep(for: .seconds(2.5))
            print("\n| file | audio | true end → final | endpoint → final | ASR | speculative | text |")
            print("|---|---|---|---|---|---|---|")
            for (name, e2f, u) in results {
                print("| \(name) | \(String(format: "%.1f s", u.audioDuration)) | \(ms(e2f)) | \(ms(u.endpointToFinal)) | \(ms(u.asrSeconds)) | \(u.reusedPrefinal) | \(u.text) |")
            }
            engine.stop()
            exit(0)
        }
    }
    var lastLevelPrint = now()
    engine.onLevel = { level in
        if !args.contains("--play"), seconds(since: lastLevelPrint) > 0.5 {
            lastLevelPrint = now()
            FileHandle.standardError.write(("level " + String(repeating: "▮", count: Int(level * 30)) + "\n").data(using: .utf8)!)
        }
    }
    try engine.start(source: .microphone)
    print("listening (voice processing \(engine.voiceProcessingActive ? "on" : "off")); Ctrl-C to quit")
    retainedEngine = engine
}

var retainedEngine: VoiceEngine?

do {
    switch args.first {
    case "bench":
        try bench()
    case "simulate":
        try MainActor.assumeIsolated { try simulate() }
        dispatchMain()
    case "live":
        Task { @MainActor in
            do { try await live() } catch { fail("error: \(error.localizedDescription)") }
        }
        dispatchMain()
    default:
        print(usage)
    }
} catch {
    fail("error: \(error.localizedDescription)")
}
