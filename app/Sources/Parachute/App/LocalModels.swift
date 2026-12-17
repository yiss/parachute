import Foundation
import Observation
import ParachuteVoice

/// Where speech recognition and the screen and speech checks run.
enum Backend: String, CaseIterable, Identifiable, Sendable {
    case local, cloud, off
    var id: String { rawValue }
}

/// A cloud speech-to-text service with the OpenAI `/audio/transcriptions` API.
struct SpeechProvider: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let baseURL: String
    let models: [String]
    let keyURL: URL?
    var isCustom: Bool { id == "custom" }

    static let all: [SpeechProvider] = [
        SpeechProvider(id: "groq", name: "Groq", baseURL: "https://api.groq.com/openai/v1",
                       models: ["whisper-large-v3-turbo", "whisper-large-v3"], keyURL: URL(string: "https://console.groq.com/keys")),
        SpeechProvider(id: "openai", name: "OpenAI", baseURL: "https://api.openai.com/v1",
                       models: ["gpt-4o-mini-transcribe", "gpt-4o-transcribe", "whisper-1"], keyURL: URL(string: "https://platform.openai.com/api-keys")),
        SpeechProvider(id: "custom", name: "Custom endpoint", baseURL: "http://localhost:8000/v1", models: [], keyURL: nil),
    ]

    static func named(_ id: String) -> SpeechProvider { all.first { $0.id == id } ?? all[0] }
}

/// Speech recognition: on this Mac (default) or in the cloud.
@MainActor
enum SpeechSettings {
    private static var defaults: UserDefaults { .standard }

    static var backend: Backend {
        get { Backend(rawValue: defaults.string(forKey: "speech.backend") ?? "") ?? .local }
        set { defaults.set(newValue.rawValue, forKey: "speech.backend") }
    }

    static var provider: SpeechProvider {
        get { SpeechProvider.named(defaults.string(forKey: "speech.provider") ?? "groq") }
        set { defaults.set(newValue.id, forKey: "speech.provider") }
    }

    static func model(for p: SpeechProvider) -> String {
        defaults.string(forKey: "speech.model.\(p.id)") ?? p.models.first ?? ""
    }

    static func setModel(_ m: String, for p: SpeechProvider) {
        defaults.set(m.trimmingCharacters(in: .whitespaces), forKey: "speech.model.\(p.id)")
    }

    static func baseURL(for p: SpeechProvider) -> String {
        p.isCustom ? defaults.string(forKey: "speech.baseURL.custom") ?? p.baseURL : p.baseURL
    }

    static func setBaseURL(_ url: String, for p: SpeechProvider) {
        if p.isCustom { defaults.set(url.trimmingCharacters(in: .whitespaces), forKey: "speech.baseURL.custom") }
    }

    /// The cloud service to use, or nil for on-device recognition.
    static var remote: VoiceEngine.RemoteASR? {
        guard backend == .cloud else { return nil }
        let p = provider
        guard let url = URL(string: baseURL(for: p)), !model(for: p).isEmpty else { return nil }
        return VoiceEngine.RemoteASR(baseURL: url, apiKey: ModelSettings.apiKey(providerID: p.id), model: model(for: p))
    }
}

/// The screen and speech checks (dialog open? did the step work? is the sentence finished?): the
/// on-device d1-2B (default), a cloud vision model, or off.
@MainActor
enum ChecksSettings {
    static var backend: Backend {
        get { Backend(rawValue: UserDefaults.standard.string(forKey: "checks.backend") ?? "") ?? .local }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "checks.backend") }
    }
}

/// The on-device models: the speech model (Cohere Transcribe 2 Nano, converted for the GPU) and the
/// decision model (Liquid AI d1-2B on mlx-vlm). Release builds ship both inside the app
/// (Contents/Resources/models); builds without them install them into Application Support with the
/// same scripts a source checkout uses, bundled in the app.
@MainActor @Observable
final class LocalModels {
    static let shared = LocalModels()

    enum Kind: String, CaseIterable, Sendable { case speech, checks }

    enum State: Equatable {
        case notInstalled
        case installing(stage: String, fraction: Double?)
        case installed
        case failed(String)
    }

    private(set) var states: [Kind: State] = [:]
    @ObservationIgnored private var processes: [Kind: Process] = [:]
    @ObservationIgnored private var pollers: [Kind: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastLine: [Kind: String] = [:]
    /// Called when a model finishes installing (the app starts using it).
    @ObservationIgnored var onInstalled: ((Kind) -> Void)?

    private init() { refresh() }

    // MARK: Paths

    nonisolated static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Parachute", isDirectory: true)
    }
    nonisolated static var d1Dir: URL { support.appendingPathComponent("d1", isDirectory: true) }
    nonisolated static var binDir: URL { support.appendingPathComponent("bin", isDirectory: true) }
    nonisolated static var depsDir: URL { support.appendingPathComponent("deps", isDirectory: true) }

    /// The models shipped inside the app (Contents/Resources/models), when this build includes them.
    nonisolated static var bundledDir: URL? { Bundle.main.resourceURL?.appendingPathComponent("models", isDirectory: true) }

    nonisolated static var bundledSpeechDir: URL? {
        guard let dir = bundledDir?.appendingPathComponent("asr-nano-q8q4", isDirectory: true),
              FileManager.default.fileExists(atPath: dir.appendingPathComponent("weights.bin").path) else { return nil }
        return dir
    }

    /// The speech model to load: the bundled one, else the download in Application Support.
    nonisolated static var speechModelDir: URL { bundledSpeechDir ?? VoiceEngine.defaultModelDirectory }

    nonisolated static var speechInstalled: Bool {
        FileManager.default.fileExists(atPath: speechModelDir.appendingPathComponent("weights.bin").path)
    }

    /// How to start the bundled d1 server: the app's own relocatable Python with mlx-vlm.
    nonisolated static var bundledD1Launch: (executable: URL, arguments: [String], environment: [String: String])? {
        guard let dir = bundledDir?.appendingPathComponent("d1", isDirectory: true) else { return nil }
        let fm = FileManager.default
        let python = dir.appendingPathComponent("python/bin/python3")
        let server = dir.appendingPathComponent("server.py")
        let model = dir.appendingPathComponent("models/d1-2B-MLX-4bit", isDirectory: true)
        guard fm.isExecutableFile(atPath: python.path), fm.fileExists(atPath: server.path),
              fm.fileExists(atPath: model.appendingPathComponent("config.json").path) else { return nil }
        // The bundle is read-only: no bytecode writes, no Hugging Face lookups, no user packages.
        return (python, [server.path, "--model", model.path, "--port", "9931"],
                ["PYTHONDONTWRITEBYTECODE": "1", "PYTHONNOUSERSITE": "1", "HF_HUB_OFFLINE": "1", "HF_HUB_DISABLE_TELEMETRY": "1"])
    }

    /// How to start the d1 server: bundled, else the downloaded or source-checkout `run.sh`.
    nonisolated static var d1Launch: (executable: URL, arguments: [String], environment: [String: String])? {
        if let bundled = bundledD1Launch { return bundled }
        guard let script = d1Runner else { return nil }
        return (URL(fileURLWithPath: "/bin/bash"), [script.path], [:])
    }

    nonisolated static func isBundled(_ kind: Kind) -> Bool {
        kind == .speech ? bundledSpeechDir != nil : bundledD1Launch != nil
    }

    /// The installed d1 runner: Application Support, else a source checkout's `sidecars/d1`.
    nonisolated static var d1Runner: URL? {
        let fm = FileManager.default
        for dir in [d1Dir, repoRoot?.appendingPathComponent("sidecars/d1")].compactMap({ $0 }) {
            if fm.isExecutableFile(atPath: dir.appendingPathComponent("run.sh").path),
               fm.fileExists(atPath: dir.appendingPathComponent(".venv/bin/python").path),
               fm.fileExists(atPath: dir.appendingPathComponent("models/d1-2B-MLX-4bit/config.json").path) {
                return dir.appendingPathComponent("run.sh")
            }
        }
        return nil
    }

    nonisolated static var checksInstalled: Bool { d1Launch != nil }

    /// Repo root in development builds.
    nonisolated private static var repoRoot: URL? {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return FileManager.default.fileExists(atPath: root.appendingPathComponent("scripts").path) ? root : nil
    }

    private static func script(_ name: String) -> URL? {
        let candidates = [Bundle.main.resourceURL?.appendingPathComponent("setup/scripts/\(name)"),
                          repoRoot?.appendingPathComponent("scripts/\(name)")]
        return candidates.compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Download sizes, for the buttons.
    static func downloadSize(_ kind: Kind) -> String {
        kind == .speech ? "0.9 GB download, 0.5 GB on disk" : "2.1 GB"
    }

    func state(_ kind: Kind) -> State { states[kind] ?? .notInstalled }

    func refresh() {
        for kind in Kind.allCases where processes[kind] == nil {
            states[kind] = (kind == .speech ? Self.speechInstalled : Self.checksInstalled) ? .installed : .notInstalled
        }
    }

    // MARK: Install

    func install(_ kind: Kind) {
        guard processes[kind] == nil else { return }
        states[kind] = .installing(stage: "Preparing…", fraction: nil)
        Task {
            guard let uv = await Self.ensureUV() else {
                states[kind] = .failed("Couldn’t install uv, the Python tool the download needs.")
                return
            }
            if kind == .speech, !FileManager.default.fileExists(atPath: "/Library/Developer/CommandLineTools/usr/bin/git"),
               !FileManager.default.fileExists(atPath: "/Applications/Xcode.app") {
                states[kind] = .failed("Needs the Xcode Command Line Tools (xcode-select --install).")
                return
            }
            guard let script = Self.script(kind == .speech ? "setup-asr.sh" : "setup-d1.sh") else {
                states[kind] = .failed("The setup script is missing from this build.")
                return
            }
            run(kind, script: script, uvDir: uv)
        }
    }

    private func run(_ kind: Kind, script: URL, uvDir: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [script.path]
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["PATH"] = [uvDir.path, Self.binDir.path, "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"].joined(separator: ":")
        env["PARACHUTE_D1_DIR"] = Self.d1Dir.path
        env["PARACHUTE_DEPS_DIR"] = Self.depsDir.path
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        lastLine[kind] = ""
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let text = String(decoding: h.availableData, as: UTF8.self)
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard let last = lines.last else { return }
            Task { @MainActor in
                self?.lastLine[kind] = last
                AppLog.write("models: \(kind.rawValue): \(last.prefix(200))")
                if let stage = Self.stage(for: last) { self?.setStage(kind, stage) }
            }
        }
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            Task { @MainActor in
                guard let self else { return }
                pipe.fileHandleForReading.readabilityHandler = nil
                self.processes[kind] = nil
                self.pollers[kind]?.cancel()
                self.pollers[kind] = nil
                let ok = status == 0 && (kind == .speech ? Self.speechInstalled : Self.checksInstalled)
                if ok {
                    self.states[kind] = .installed
                    self.onInstalled?(kind)
                } else if case .notInstalled = self.state(kind) {
                    // Cancelled.
                } else {
                    let last = self.lastLine[kind] ?? ""
                    self.states[kind] = .failed(last.isEmpty ? "Setup failed (\(status))." : String(last.prefix(160)))
                }
            }
        }
        do {
            try p.run()
        } catch {
            states[kind] = .failed(error.localizedDescription)
            return
        }
        processes[kind] = p
        pollers[kind] = Task { [weak self] in await self?.poll(kind) }
    }

    func cancel(_ kind: Kind) {
        guard let p = processes[kind] else { return }
        states[kind] = .notInstalled
        p.terminate()
    }

    /// Deletes the downloaded copy in Application Support; models bundled in the app are never touched.
    func remove(_ kind: Kind) {
        cancel(kind)
        let fm = FileManager.default
        switch kind {
        case .speech: try? fm.removeItem(at: VoiceEngine.defaultModelDirectory)
        case .checks: try? fm.removeItem(at: Self.d1Dir)
        }
        refresh()
    }

    // MARK: Progress

    private func setStage(_ kind: Kind, _ stage: String) {
        if case let .installing(_, fraction) = state(kind) { states[kind] = .installing(stage: stage, fraction: fraction) }
    }

    private static func stage(for line: String) -> String? {
        let l = line.lowercased()
        if l.contains("fetching the converter") { return "Getting the converter…" }
        if l.contains("installing the converter") { return "Installing the converter…" }
        if l.contains("downloading and converting") { return "Downloading and converting the model…" }
        if l.contains("installing the runtime") { return "Installing the runtime…" }
        if l.contains("d1: downloading") { return "Downloading the model…" }
        return nil
    }

    /// Progress from how far the folders being written have grown, by stage.
    private func poll(_ kind: Kind) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            let fraction: Double = await Task.detached {
                func size(_ url: URL) -> Double { Double(Self.directorySize(url)) }
                switch kind {
                case .checks:
                    let runtime = min(1, size(Self.d1Dir.appendingPathComponent(".venv")) / 780e6)
                    let model = min(1, size(Self.d1Dir.appendingPathComponent("models")) / 1.37e9)
                    return 0.3 * runtime + 0.7 * model
                case .speech:
                    let converter = min(1, size(Self.depsDir.appendingPathComponent("cohere-metal/.venv")) / 900e6)
                    let download = min(1, size(Self.depsDir.appendingPathComponent("hf-cache")) / 914e6)
                    let export = min(1, size(URL(fileURLWithPath: VoiceEngine.defaultModelDirectory.path + ".partial")) / 485e6)
                    return 0.3 * converter + 0.5 * download + 0.2 * export
                }
            }.value
            if case let .installing(stage, _) = state(kind) { states[kind] = .installing(stage: stage, fraction: fraction) }
        }
    }

    nonisolated static func directorySize(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey], options: []) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e {
            total += Int64((try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    /// The folder holding `uv`: already installed, or a private copy in Application Support.
    private static func ensureUV() async -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for dir in [binDir.path, "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.cargo/bin"] {
            if FileManager.default.isExecutableFile(atPath: dir + "/uv") { return URL(fileURLWithPath: dir) }
        }
        try? FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR='\(binDir.path)' INSTALLER_NO_MODIFY_PATH=1 sh"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { p.waitUntilExit(); c.resume() }
        }
        return FileManager.default.isExecutableFile(atPath: binDir.path + "/uv") ? binDir : nil
    }
}
