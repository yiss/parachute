import AppKit
import ParachuteCore

/// Compare decisions on identical observations inside Parachute. No desktop capture or
/// input. Live editor runs measure execution and recovery separately.
@MainActor private enum ProviderTrial {
    struct Sample: Encodable {
        let provider: String
        let model: String
        let scenario: String
        let inputSHA256: String
        let round: Int
        let image: Bool
        let firstInPair: Bool
        var reportedModel: String?
        var tools: [String] = []
        var grade = "error"
        var httpStatus: Int?
        var headersMs: Int?
        var firstTokenMs: Int?
        var firstToolMs: Int?
        var totalMs: Int?
        var usage: Usage?
    }

    struct Report: Encodable {
        let trial = UUID()
        let started = Date.now.ISO8601Format()
        let executableSHA256: String
        let pairs: Int
        var samples: [Sample] = []
    }

    struct Arm {
        let provider: Provider
        let model: String
        let client: LLM

        @MainActor init(_ provider: Provider, model: String) throws {
            // Pin both endpoints and models. Never fall back to a router or switch the user's settings.
            var config = ModelSettings.llmConfig(for: provider, model: model, baseURL: provider.baseURL)
            guard !config.apiKey.isEmpty else { throw Failure.missingKey(provider.name) }
            config.thinking = .off
            config.temperature = 0
            self.provider = provider
            self.model = model
            client = LLM(config: config)
        }
    }

    enum Failure: Error { case missingKey(String), render }

    /// Render an invoice value only in the image so the graph cannot answer by itself.
    static func invoice(_ index: Int) throws -> (Scenario, Conversation) {
        let totals = [824, 157, 634, 279]
        let total = totals[index]
        let task = Scenario(name: "image-\(index + 1)", request: "Tell me the final total in dollars on this invoice.",
                            elements: [], goal: .say(String(total)))
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 960, pixelsHigh: 640,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw Failure.render }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 960, height: 640).fill()
        let fields = ["Invoice #\(1420 + index)", "Subtotal: $\(total - 37)", "Tax: $37", "Final total: $\(total)"]
        for (i, label) in fields.enumerated() {
            (label as NSString).draw(at: NSPoint(x: 88, y: 506 - 116 * i), withAttributes: [
                .font: NSFont.systemFont(ofSize: 34, weight: i == 3 ? .bold : .regular), .foregroundColor: NSColor.black
            ])
        }
        guard let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else { throw Failure.render }
        var input = Conversation(systemPrompt: Prompt.system + Prompt.intentGuidance)
        input.appendScreen(header: "[f1 display 1 (main) full frame 960x640px]", image: ScreenImage(jpeg: jpeg))
        input.appendUser(task.request)
        return (task, input)
    }

    static func run(output: BenchmarkOutput) async throws {
        let fireworks = CommandLine.arguments.contains("--fireworks-ultrafast") ? Provider.fireworksUltra : Provider.fireworksFlash
        let arms = try [Arm(.fireworks, model: fireworks), Arm(.deepseek, model: LLMConfig.defaultModel)]
        var seen = Set<String>()
        var inputs = (decisionCases + followupCases).filter { seen.insert($0.name).inserted }.map {
            ($0, $0.input(rank: true, guide: true).0)
        }
        for index in 0..<4 { inputs.insert(try invoice(index), at: 3 + 7 * index) }
        let repeats = min(3, max(1, Int(ProcessInfo.processInfo.environment["PARACHUTE_EVAL_REPEATS"] ?? "1") ?? 1))
        var report = Report(executableSHA256: output.executableSHA256, pairs: inputs.count * repeats)
        // Establish connections without sending the benchmark prompt or a paid prime.
        async let first = try? arms[0].client.warm()
        async let second = try? arms[1].client.warm()
        _ = await (first, second)
        for index in 0..<report.pairs {
            let round = index / inputs.count
            let (task, conversation) = inputs[index % inputs.count]
            let digest = BenchmarkOutput.digest(Data(conversation.toolsJSON.utf8) + conversation.serialize())
            for offset in arms.indices {
                guard !Task.isCancelled, !ScreenLock.isLocked else { return }
                let arm = arms[(index + round + offset) % arms.count]
                var sample = Sample(provider: arm.provider.id, model: arm.model,
                                    scenario: task.name, inputSHA256: digest, round: round + 1,
                                    image: conversation.imageCount > 0, firstInPair: offset == 0)
                do {
                    let turn = try await arm.client.decide(conversation)
                    sample.reportedModel = turn.reportedModel
                    sample.tools = turn.toolCalls.map(\.name)
                    let shortID = arm.model.split(separator: "/").last.map(String.init)
                    let matches = turn.reportedModel == arm.model || turn.reportedModel == shortID
                    sample.grade = matches ? task.grade(turn) : "unexpected-model"
                    sample.headersMs = turn.timings.headers.map { Int(RunTrace.ms($0)) }
                    sample.firstTokenMs = turn.timings.firstToken.map { Int(RunTrace.ms($0)) }
                    sample.firstToolMs = turn.timings.firstToolCall.map { Int(RunTrace.ms($0)) }
                    sample.totalMs = Int(RunTrace.ms(turn.timings.total))
                    sample.usage = turn.usage
                } catch LLMError.api(let status, _) {
                    sample.httpStatus = status
                } catch is CancellationError { return }
                catch { sample.grade = "transport-error" }
                report.samples.append(sample)
                try output.write(report)
                if sample.grade == "unexpected-model" { return }
                if let status = sample.httpStatus, (400...499).contains(status) { return }
            }
        }
    }
}

extension AppModel {
    func benchmarkProviders() async {
        guard let path = ProcessInfo.processInfo.environment["PARACHUTE_PROVIDER_RESULTS"] else {
            log("providers: set PARACHUTE_PROVIDER_RESULTS"); return
        }
        do {
            let output = try BenchmarkOutput(URL(fileURLWithPath: path))
            try await ProviderTrial.run(output: output)
        } catch ProviderTrial.Failure.missingKey(let name) { log("providers: missing key for \(name)") }
        catch { log("providers: unable to prepare or write results") }
    }
}
