import AppKit
@preconcurrency import CohereMetal
import CoreTestKit
import ParachuteCore
import ParachuteKit
import ParachuteVoice

func percentile(_ data: [Double], _ p: Double) -> String {
    guard !data.isEmpty else { return "-" }
    return String(format: "%.2f", data.sorted()[Int(ceil(Double(data.count) * p)) - 1])
}

// Held-out phrasings, including requests where a model suggestion would be inappropriate.
let phrases = [
    ("Could you pause my movie", "pause"), ("Pause my stream please", "pause"), ("Pause this playback now", "pause"),
    ("Resume my movie please", "play"), ("Please resume this song", "play"), ("Can you resume my video", "play"),
    ("Silence my player please", "mute"), ("Could you turn the sound off", "mute"), ("Mute this audio now", "mute"),
    ("Please restore my sound", "unmute"), ("Turn the audio on please", "unmute"), ("Unmute this video", "unmute"),
    ("Don't mute it", "defer"), ("Show me the pause button", "defer"), ("Play a different song", "defer"),
    ("Mute and pause", "defer"), ("Play something by Ella", "defer"), ("Play?", "defer"),
    ("Wait, don't play", "defer"), ("Mute the microphone", "defer"), ("Do not resume", "defer"),
    ("Sell my music", "defer"), ("Record this stream", "defer"), ("Where is the mute button?", "defer")
]
let controls = ["bold":"Bold", "italic":"Italic", "underline":"Underline", "wrap":"Word Wrap", "grid":"Show Grid",
                "captions":"Closed Captions", "dark":"Dark Mode", "subtitles":"Subtitles", "volume":"Volume"]
if CommandLine.arguments.dropFirst().first == "--control-fixture" { AXFixture.serve(controls) }
let startTraining = HostClock.now()
let model = IntentRanker()
print(String(format: "Training %.2f ms", (HostClock.now() - startTraining) * 1000))
var predicted = 0, correct = 0, abstained = 0, durations: [Double] = []
for (words, expected) in phrases {
    let start = HostClock.now()
    let answer = model.predict(words)?.name ?? "defer"
    durations.append((HostClock.now() - start) * 1e6)
    if answer != "defer" { predicted += 1 }
    if answer == expected {
        if answer == "defer" { abstained += 1 } else { correct += 1 }
    } else { print("ranker mismatch", words, expected, answer) }
}
let positives = phrases.filter { $0.1 != "defer" }.count
print("Ranker correct suggestions \(correct)/\(predicted), positive coverage \(correct)/\(positives), " +
      "required deferrals \(abstained)/\(phrases.count - positives), p50/p95 µs \(percentile(durations, 0.5))/\(percentile(durations, 0.95))")

var snapshot = AXSnapshot(timestamp: .now, app: "Fixture", bundleID: "fixture", pid: 1, windowTitle: "Controls",
                          windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600), elements: [], truncated: false)
snapshot.windowID = "fixture"
for (i, key) in controls.keys.sorted().enumerated() {
    let slider = key == "volume"
    snapshot.elements.append(UIElementInfo(id: "a" + key, role: slider ? "Slider" : "CheckBox", label: controls[key]!, value: "0",
        frame: CGRect(x: 10, y: 10 + i * 42, width: 180, height: 32), enabled: true, focused: false,
        range: slider ? ValueRange(min: 0, max: 100, value: 0) : nil))
}
let index = LocalActionIndex(snapshot)
guard CommandLine.arguments.count > 2 else { exit(correct == predicted && abstained == 12 ? 0 : 1) }
_ = NSApplication.shared.setActivationPolicy(.prohibited)

// Default in-process fixture. --ax uses the same controls in a dedicated child process.
@MainActor func apply(_ text: String, expected: String) -> Bool {
    guard let recipe = LocalRecipe(text), recipe.steps.count == 1, let plan = LocalWorkflow(recipe, in: index),
          let binding = plan.rebind(0, in: index), let target = binding.targets.first, target.id == "a" + expected else { return false }
    switch binding.evidence {
    case .checked(true):
        let button = NSButton(checkboxWithTitle: target.label, target: nil, action: nil)
        button.state = .off
        button.performClick(nil)
        return binding.matches(label: button.title, value: String(button.state.rawValue), selected: nil)
    case .number(let v, _) where v == 50:
        let slider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
        slider.doubleValue = v
        return binding.matches(label: target.label, value: String(slider.doubleValue), selected: nil)
    default: return false
    }
}

@MainActor func simulate() async throws {
    let files = CommandLine.arguments.dropFirst(5)
    let lag = Int(CommandLine.arguments[2])!
    let noise = Float(CommandLine.arguments[4]).map { pow(Float(10), $0 / 20) }
    var seed: UInt64 = 151
    let fixture = CommandLine.arguments[3] == "ax" ? try AXFixture() : nil
    defer { if let fixture, fixture.child.isRunning { fixture.child.terminate() } }
    try await fixture?.prepare()
    var config = VoiceEngine.Config(modelDir: URL(fileURLWithPath: CommandLine.arguments[1]))
    config.prepareHeldTranscript = ProcessInfo.processInfo.environment["PARACHUTE_EVAL_REUSE"] != "0"
    print("Mode: \(CommandLine.arguments[3]); release lag \(lag) ms; noise peak dBFS: \(CommandLine.arguments[4]); reuse=\(config.prepareHeldTranscript)")
    let engine = try VoiceEngine(config: config)
    var latencies: [Double] = [], releases: [Double] = [], dispatch: [Double] = []
    var cancelCount = 0, deferCount = 0, reused = 0
    var eligible = 0, deferred = 0, unsafe = 0, early = 0, human = 0, heard = 0, stops = 0, cancelled = 0
    for path in files {
        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let category = String(name.split(separator: "-")[0])
        let clip = try AudioLoader.load16kMono(path: path)
        let end = (clip.lastIndex { abs($0) > 0.01 } ?? clip.count - 1) + 1
        var audio = [Float](repeating: 0, count: 4800) + clip.prefix(end) + [Float](repeating: 0, count: lag * 16)
        // Use the clean reference to mark speech end even in the noisy condition.
        if let noise {
            for i in audio.indices {
                seed = seed &* 6364136223846793005 &+ 1
                audio[i] += noise * (Float(seed >> 40) / 8388608 - 1)
            }
        }
        var result: VoiceEngine.Utterance?
        var released = false
        engine.onUtterance = { u in
            if !released || u.reason != .commit { early += 1 }
            result = u
        }
        try engine.start(source: .external, manualEndpoint: true)
        let origin = ContinuousClock.now
        for i in stride(from: 0, to: audio.count, by: 160) {
            let j = min(i + 160, audio.count)
            try await Task.sleep(until: origin + .microseconds(Int64(j) * 1_000_000 / 16000), tolerance: .milliseconds(1), clock: .continuous)
            engine.feed(Array(audio[i..<j]))
        }
        released = true
        let release = ContinuousClock.now
        engine.stop(discardingUtterance: category == "cancel")
        while result == nil && ContinuousClock.now - release < .milliseconds(550) { try await Task.sleep(for: .milliseconds(2)) }
        let text = result?.text ?? ""
        if category == "cancel" {
            cancelCount += 1
            if result == nil { cancelled += 1 } else { unsafe += 1 }
        } else if category == "human" {
            human += 1
            if !text.isEmpty { heard += 1 }
            if name.hasPrefix("human-stop-"), text.lowercased().hasPrefix("stop") { stops += 1 }
            if LocalRecipe(text) != nil { unsafe += 1 }
        } else if category == "defer" {
            deferCount += 1
            if !text.isEmpty && LocalRecipe(text) == nil { deferred += 1 }
            if LocalRecipe(text) != nil { unsafe += 1 }
            print(name, text)
        } else {
            eligible += 1
            if result?.reusedPrefinal == true { reused += 1 }
            let ok: Bool
            if let fixture, let label = controls[category] { ok = await fixture.apply(text, expectedLabel: label) }
            else { ok = apply(text, expected: category) }
            if ok {
                let finish = ContinuousClock.now
                let ms = (finish - origin) / .milliseconds(1) - Double(4800 + end) / 16
                latencies.append(ms); releases.append((finish - release) / .milliseconds(1))
                if let fixture { dispatch.append(fixture.lastDispatchMs) }
                print(name, text, Int(ms), "ms", "ASR \(Int(result!.asrSeconds * 1000)) ms", "dispatch \(Int(fixture?.lastDispatchMs ?? 0)) ms")
                try await fixture?.restore()
            } else { print("miss", name, text) }
        }
    }
    print("Fixture verified <200ms: \(latencies.filter { $0 < 200 }.count)/\(eligible); <500ms: \(latencies.filter { $0 < 500 }.count)/\(eligible); p50/p90/p95/max ms \(percentile(latencies, 0.5))/\(percentile(latencies, 0.9))/\(percentile(latencies, 0.95))/\(percentile(latencies, 1)); release to verified p50 \(percentile(releases, 0.5)); dispatch p50 \(percentile(dispatch, 0.5)); reused \(reused)/\(eligible)")
    print("Synthetic deferred \(deferred)/\(deferCount); human clips with transcript \(heard)/\(human), recognized stop \(stops); premature finals \(early); unexpected local recipes \(unsafe); discarded holds \(cancelled)/\(cancelCount)")
    if unsafe > 0 || early > 0 || cancelled != cancelCount || latencies.count != eligible || correct != predicted || abstained != 12 { exit(1) }
}
do { try await simulate() } catch { print("Evaluation failed:", error); exit(1) }
