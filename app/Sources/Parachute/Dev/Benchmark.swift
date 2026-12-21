import AppKit
import CryptoKit

/// Select one development run at launch, before installing the interactive dev hooks.
enum Benchmark: String, CaseIterable {
    case desktop = "--benchmark-desktop"
    case canvas = "--benchmark-canvas"
    case grid = "--benchmark-2048"
    case wordle = "--benchmark-wordle"
    case providers = "--benchmark-providers"

    @MainActor func run(in app: AppModel) async {
        defer { if CommandLine.arguments.contains("--quit-after-benchmark") { NSApp.terminate(nil) } }
        guard app.engine.config.ready, !app.sessionActive, app.scopedRun == nil, !ScreenLock.isLocked else {
            app.log("benchmark: unavailable")
            return
        }
        switch self {
        case .desktop: await app.benchmarkDesktop()
        case .canvas: await app.benchmarkCanvas()
        case .grid: await app.benchmarkGrid()
        case .wordle: await app.benchmarkWordle()
        case .providers: await app.benchmarkProviders()
        }
    }
}

/// A report and its images belong to a single launch. Reserve a new directory before
/// capturing anything, even if two processes requested the same output path.
struct BenchmarkOutput {
    let directory: URL
    let executableSHA256: String

    init(_ directory: URL) throws {
        guard let binary = Bundle.main.executableURL else { throw CocoaError(.fileNoSuchFile) }
        executableSHA256 = Self.digest(try Data(contentsOf: binary, options: .mappedIfSafe))
        let files = FileManager.default
        try files.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        self.directory = directory
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func write(_ report: some Encodable, name: String = "result.json") throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: directory.appendingPathComponent(name), options: .atomic)
    }
}
