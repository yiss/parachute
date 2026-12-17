import Foundation
import ParachuteD1

/// The screen and speech checks: the on-device d1-2B (an mlx-vlm service on 127.0.0.1:9931,
/// started from the app bundle, its install in Application Support or a source checkout), a cloud
/// vision model, or off. Also answers the fast questions about speech, mainly "is the user's
/// command complete?".
@MainActor
final class Decider {
    private(set) var client: any DecisionClient
    private(set) var ready = false
    private(set) var backend: Backend = .off
    private let localURL: URL
    private var process: Process?

    init(url: String) {
        localURL = URL(string: url) ?? URL(string: Defaults.d1URL)!
        client = D1Client(baseURL: localURL)
    }

    /// Uses the backend chosen in Settings (at launch, and when it changes).
    func configure() async {
        shutdown()
        ready = false
        backend = ChecksSettings.backend
        switch backend {
        case .off:
            return
        case .cloud:
            guard ModelSettings.isConfigured(.checks) else { return }
            client = RemoteDecisionClient(config: ModelSettings.llmConfig(slot: .checks))
            ready = true
        case .local:
            let d1 = D1Client(baseURL: localURL)
            client = d1
            if await d1.health() { ready = true; return }
            guard let launch = LocalModels.d1Launch else { return }
            let p = Process()
            p.executableURL = launch.executable
            p.arguments = launch.arguments
            p.environment = ProcessInfo.processInfo.environment.merging(launch.environment) { $1 }
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return }
            process = p
            // The first load of the model after install or reboot can take a while.
            for _ in 0..<160 {
                try? await Task.sleep(for: .milliseconds(250))
                guard p.isRunning else { return }
                if await d1.health() { ready = true; return }
            }
        }
    }

    func shutdown() {
        process?.terminate()
        process = nil
    }

    struct Verdict { var intent: String; var complete: Double }

    /// What the user is doing (command, correction, stop, question, chitchat) and P(finished).
    func classify(_ text: String) async -> Verdict? {
        guard ready, let a = try? await client.ask(state: text, images: [], questions: D1Questions.intent) else { return nil }
        return Verdict(intent: a["intent"]?.choice ?? "command", complete: a.probability("command_complete") ?? 1)
    }

    /// True when the (partial) utterance already reads as a complete instruction.
    func isCompleteCommand(_ text: String) async -> Bool {
        guard ready, backend == .local else { return false }
        guard let answers = try? await client.ask(state: text, images: [], questions: D1Questions.intent) else { return false }
        let complete = answers.probability("command_complete") ?? 0
        let intent = answers["intent"]?.choice ?? "command"
        return complete >= 0.7 && intent != "chitchat"
    }
}
