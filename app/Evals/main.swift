import CoreTestKit
import Foundation
import ParachuteCore
import ParachuteKit

let args = CommandLine.arguments
let live = args.contains("--live") || args.contains("--app-deepseek")
if args.contains("--coverage") {
    // The generic decision sets have no media targets.
    var unique = Set<String>(), predictions = 0
    for item in decisionCases + followupCases where unique.insert(item.name).inserted {
        if let guess = IntentRanker.shared.predict(item.request) {
            predictions += 1
            print(item.name, "unexpected suggestion", guess.name)
        }
    }
    print("Media ranker: \(predictions) suggestions, \(unique.count - predictions) deferrals on \(unique.count) distinct non-media scenarios")
    candidateStudy(decisionCases + followupCases)
    exit(predictions == 0 ? 0 : 1)
}
var config = LLMConfig(apiKey: "", temperature: 0)
if args.contains("--app-deepseek") {
    // Use the app's provider only with its official, fixed endpoint.
    config.apiKey = Keychain.get("deepseek") ?? ""
} else if live, let env = LLMConfig.fromEnvironment() {
    config = env
    config.temperature = 0
    config.model = ProcessInfo.processInfo.environment["PARACHUTE_EVAL_MODEL"] ?? config.model
}
if live && config.apiKey.isEmpty { print("No DeepSeek configuration available for this run"); exit(2) }
let llm = LLM(config: config)
var scores: [String: [String: Int]] = [:]
var durations: [String: [Int]] = [:]
var prompts: [String: [Int]] = [:]
let arms = args.contains("--ablate") ? ["baseline", "ranking", "guidance", "candidate"] : ["baseline", "candidate"]
let repeats = min(10, max(1, Int(ProcessInfo.processInfo.environment["PARACHUTE_EVAL_REPEATS"] ?? "1") ?? 1))
for rep in 0..<repeats {
    for (i, item) in (args.contains("--followup") ? followupCases : decisionCases).enumerated() {
        for offset in arms.indices {
            let arm = arms[(offset + i + rep) % arms.count]
            let (conv, visible) = item.input(rank: arm == "candidate" || arm == "ranking",
                                             guide: arm == "candidate" || arm == "guidance")
            if !live {
                if case .actions(let wanted) = item.goal {
                    let ids = wanted.flatMap { a -> [String] in
                        switch a {
                        case .press(let id): [id]
                        case .select(let ids): ids
                        case .type(_, let into, _): into.map { [$0] } ?? []
                        default: []
                        }
                    }
                    let result = Set(ids).isSubset(of: visible) ? "visible" : "missing"
                    scores[arm, default: [:]][result, default: 0] += 1
                    print(arm, item.name, result)
                }
                continue
            }
            do {
                let turn = try await llm.decide(conv)
                let result = item.grade(turn)
                scores[arm, default: [:]][result, default: 0] += 1
                let first = turn.timings.firstToolCall.map { Int($0 / .milliseconds(1)) } ?? -1
                let total = Int(turn.timings.total / .milliseconds(1))
                durations[arm, default: []].append(total)
                if let usage = turn.usage { prompts[arm, default: []].append(usage.promptTokens) }
                print(arm, item.name, result, "model=\(turn.reportedModel ?? config.model) first=\(first) total=\(total) tokens=\(turn.usage?.promptTokens ?? 0)", turn.toolCalls.map { $0.name + $0.rawArgs }.joined(separator: ";"))
            } catch {
                if case LLMError.api(let status, _) = error { print("Provider HTTP status", status) }
                else { print("Evaluation failed:", type(of: error)) }
                exit(1)
            }
        }
    }
}
print(live ? "Decisions" : "Target visibility only (offline)", scores)
for arm in durations.keys.sorted() {
    let times = durations[arm]!.sorted()
    let tokens = (prompts[arm] ?? []).sorted()
    print(arm, "n=\(times.count) total_p50_ms=\(times[(times.count - 1) / 2]) total_p95_ms=\(times[(times.count * 95 - 1) / 100]) prompt_p50=\(tokens.isEmpty ? 0 : tokens[(tokens.count - 1) / 2])")
}
if !live, scores["candidate"]?["missing", default: 0] != 0 { exit(1) }
