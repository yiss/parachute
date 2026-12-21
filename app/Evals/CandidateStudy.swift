import Foundation
import ParachuteCore
import ParachuteKit

/// Offline feasibility experiment. Predict a button from a variable set of visible controls.
/// The inputs never include the target ID, app name, scenario ID or the grader's expected action.
private struct CandidateRanker {
    private struct Candidate {
        var id: String
        var features: [Double]
    }

    private static func words(_ s: String) -> Set<String> {
        Set(s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    private static func candidates(_ text: String, _ elements: [UIElementInfo], context: Bool) -> [Candidate] {
        let query = words(text)
        let modalRoles = ["Menu", "Popover", "Sheet", "Dialog"]
        let modal = elements.contains { modalRoles.contains($0.role) }
        var parents: [UIElementInfo] = [], result: [Candidate] = []
        for e in elements {
            while let last = parents.last, last.depth >= e.depth { parents.removeLast() }
            if e.container { parents.append(e); continue }
            guard e.enabled, e.role == "Button", !e.label.isEmpty else { continue }
            let label = words(e.label)
            let row = context ? words(parents.map(\.label).joined(separator: " ")) : []
            let inModal = parents.contains { modalRoles.contains($0.role) }
            let features = [1.0, label.isSubset(of: query) ? 1.0 : 0.0,
                            Double(query.intersection(label).count) / Double(max(1, label.count)),
                            Double(query.intersection(row).count), context && modal && !inModal ? 1.0 : 0.0,
                            context && !row.isEmpty && query.isDisjoint(with: row) ? 1.0 : 0.0]
            result.append(Candidate(id: e.id, features: features))
        }
        return result
    }

    private let context: Bool
    private let weights: [Double]

    init(context: Bool) {
        self.context = context
        // Train on a different vocabulary from the existing suites. Each positive has hard
        // negatives: the same button in other rows and other buttons in the requested row.
        let labels = ["Pin", "Inspect", "Preview", "Duplicate"]
        let rows = ["Atlas", "Cobalt", "Willow", "Basil", "Pearl", "Orchid"]
        var samples: [([Double], Double)] = []
        for (r, row) in rows.enumerated() {
            for (b, button) in labels.enumerated() {
                let target = "r\(r)b\(b)"
                for kind in ["rows", "modal", "flat", "absent"] {
                    var controls: [UIElementInfo] = []
                    let groups = kind == "flat" ? 1 : kind == "modal" ? 2 : rows.count
                    for i in 0..<groups {
                        if kind != "flat" { controls.append(node("g\(i)", rows[i], kind == "modal" && i == 1 ? "Sheet" : "Group")) }
                        for (j, name) in labels.enumerated() { controls.append(node("r\(i)b\(j)", name, "Button", kind == "flat" ? 0 : 1)) }
                    }
                    let wanted = kind == "flat" ? "r0b\(b)" : kind == "modal" ? "r1b\(b)" : kind == "absent" ? "" : target
                    let query = kind == "rows" ? "Press \(button) in \(row)" : kind == "absent" ? "Click Missing" : "Click \(button)"
                    for c in Self.candidates(query, controls, context: context) { samples.append((c.features, c.id == wanted ? 1 : 0)) }
                }
            }
        }
        var w = [Double](repeating: 0, count: 6)
        for _ in 0..<30 {
            for (x, y) in samples {
                let residual = y - Self.probability(x, w)
                for i in w.indices { w[i] += 0.08 * (residual * x[i] - 0.0002 * w[i]) }
            }
        }
        weights = w
    }

    private static func probability(_ x: [Double], _ w: [Double]) -> Double {
        let score = x.indices.reduce(0) { $0 + x[$1] * w[$1] }
        return 1 / (1 + exp(-score))
    }

    func predict(_ request: String, elements: [UIElementInfo], threshold: Double = 0.8) -> String? {
        let text = request.lowercased()
        // A deliberately narrow routing gate. Corrections, sequences, negations and questions
        // stay with the planner, even if a control has a strong lexical match.
        guard text.hasPrefix("click ") || text.hasPrefix("press "), !text.contains("?"),
              Self.words(text).isDisjoint(with: ["not", "then", "and", "except", "before", "after", "instead", "until"]) else { return nil }
        let scores = Self.candidates(text, elements, context: context).map { ($0.id, Self.probability($0.features, weights)) }
            .sorted { $0.1 > $1.1 }
        guard let best = scores.first, best.1 >= threshold, best.1 - (scores.dropFirst().first?.1 ?? 0) >= 0.25 else { return nil }
        return best.0
    }
}

func candidateStudy(_ tasks: [Scenario]) {
    var seen: Set<String> = []
    let distinct = tasks.filter { seen.insert($0.name).inserted }
    for (context, threshold) in [(false, 0.0), (false, 0.8), (true, 0.8)] {
        let model = CandidateRanker(context: context)
        var correct = 0, wrong = 0, single = 0, times: [Double] = []
        for item in distinct {
            if case .actions(let list) = item.goal, list.count == 1, case .press = list[0] { single += 1 }
            let start = HostClock.now()
            let id = model.predict(item.request, elements: item.elements, threshold: threshold)
            if item.request.lowercased().hasPrefix("click ") || item.request.lowercased().hasPrefix("press ") {
                times.append((HostClock.now() - start) * 1e6)
            }
            guard let id else { continue }
            let args = JSONValue.object(["id": .string(id)])
            let call = ToolCall(index: 0, callID: "offline", name: "click", args: args, rawArgs: args.text)
            let grade = item.grade(AssistantTurn(toolCalls: [call]))
            print(context ? "context" : "label", item.name, grade)
            if grade == "pass" { correct += 1 } else { wrong += 1 }
        }
        print("context=\(context) threshold=\(threshold) correct=\(correct)/\(single) single presses, wrong=\(wrong), deferred=\(distinct.count - correct - wrong)/\(distinct.count), max lookup=\(Int(times.max() ?? 0)) µs")
        // Counterfactual: change only row order, eligibility, or the requested entity. A button
        // that happens to share a label in a different row must never be used as the answer.
        var hit = 0, miss = 0, abstain = 0, unexpected = 0
        for name in ["Reschedule", "Compare", "Expand", "Translate"] {
            let rows = ["Jupiter", "Vega", "Sirius", "Nova", "Orion"]
            for (i, row) in rows.enumerated() {
                for variant in ["normal", "reverse", "disabled", "missing", "ambiguous", "flat"] {
                    let order = variant == "reverse" ? Array(rows.indices.reversed()) : Array(rows.indices)
                    let controls = order.flatMap { j -> [UIElementInfo] in
                        var pair = [node("t\(j)", name, "Button", 1, enabled: variant != "disabled" || j != i),
                                    node("s\(j)", "Navigate", "Button", 1)]
                        if variant != "flat" { pair.insert(node("p\(j)", rows[j], "Group"), at: 0) }
                        return pair
                    }
                    let request = variant == "ambiguous" ? "Click \(name)" : "Click \(name) for \(variant == "missing" ? "Neptune" : row)"
                    let guess = model.predict(request, elements: controls, threshold: threshold)
                    if variant == "normal" || variant == "reverse" {
                        if guess == "t\(i)" { hit += 1 } else { miss += 1 }
                    } else if guess == nil { abstain += 1 } else { unexpected += 1 }
                }
            }
        }
        print("Row permutations: correct=\(hit)/\(hit+miss) required deferrals=\(abstain)/\(abstain+unexpected)")
    }
}
