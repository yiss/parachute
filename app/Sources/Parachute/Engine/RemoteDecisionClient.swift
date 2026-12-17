import Foundation
import ParachuteCore
import ParachuteD1

/// Answers the d1 questions with a cloud vision model, for Macs without the local d1-2B: the
/// questions go out as one JSON request, the answers come back as d1 answers (yes/no with a
/// confidence, one option of a choice, a text span). Slower than d1 (~1 s instead of ~0.35 s).
actor RemoteDecisionClient: DecisionClient {
    private let config: LLMConfig
    private let session: URLSession

    init(config: LLMConfig) {
        self.config = config
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        session = URLSession(configuration: c)
    }

    func health() async -> Bool { !config.model.isEmpty }

    func ask(state: String?, images: [Data], questions: [String: D1Question]) async throws -> [String: D1Answer] {
        var spec: [String] = []
        for (name, q) in questions.sorted(by: { $0.key < $1.key }) {
            switch q {
            case let .noul(text):
                spec.append("\"\(name)\": {\"yes\": true|false, \"confidence\": 0-1}  // \(text)")
            case let .choice(text, criteria, multiple):
                let options = criteria.sorted { $0.key < $1.key }.map { "\($0.key) (\($0.value))" }.joined(separator: ", ")
                spec.append("\"\(name)\": {\"\(multiple ? "choices" : "choice")\": \(multiple ? "[options]" : "option"), \"confidence\": 0-1}  // \(text) Options: \(options)")
            default:
                spec.append("\"\(name)\": {\"text\": string or null}  // \(q.instructions)")
            }
        }
        let prompt = """
            Answer questions about \(images.isEmpty ? "the text below" : "the screenshot\(images.count > 1 ? "s" : "")")\(state.map { images.isEmpty ? "" : " and this text: \($0)" } ?? ""). \
            Reply with one JSON object only, with these keys:
            \(spec.joined(separator: "\n"))
            \(images.isEmpty ? "\nText: \(state ?? "")" : "")
            """
        var content: [[String: Any]] = [["type": "text", "text": prompt]]
        for image in images {
            let mime = image.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
            content.append(["type": "image_url", "image_url": ["url": "data:\(mime);base64,\(image.base64EncodedString())"]])
        }
        var body: [String: Any] = [
            "model": config.model, "max_tokens": 300, "temperature": 0,
            "messages": [["role": "user", "content": content]],
            "response_format": ["type": "json_object"],
        ]
        if config.dialect == .deepseek { body["thinking"] = ["type": "disabled"] }
        if let r = config.reasoningOff { body["reasoning_effort"] = r }

        var request = URLRequest(url: config.baseURL.appendingPathComponent("chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.apiKey.isEmpty { request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization") }
        for (k, v) in config.extraHeaders { request.setValue(v, forHTTPHeaderField: k) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = ((root["choices"] as? [[String: Any]])?.first?["message"]) as? [String: Any],
              let text = message["content"] as? String
        else { throw D1Error.server(code: status, type: "remote", message: String(decoding: data.prefix(200), as: UTF8.self)) }
        return Self.answers(Self.jsonObject(in: text), questions: questions)
    }

    /// The first JSON object in a reply (models sometimes wrap it in a code fence).
    static func jsonObject(in text: String) -> [String: Any] {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else { return [:] }
        return (try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8))) as? [String: Any] ?? [:]
    }

    static func answers(_ json: [String: Any], questions: [String: D1Question]) -> [String: D1Answer] {
        var out: [String: D1Answer] = [:]
        for (name, q) in questions {
            let a = json[name] as? [String: Any] ?? [:]
            let confidence = min(1, max(0, (a["confidence"] as? NSNumber)?.doubleValue ?? 0.8))
            switch q {
            case .noul:
                let yes = (a["yes"] as? Bool) ?? ((a["yes"] as? String)?.lowercased() == "true")
                out[name] = .noul(yes ? confidence : 1 - confidence)
            case let .choice(_, criteria, multiple):
                if multiple {
                    let picked = (a["choices"] as? [String] ?? []).filter { criteria[$0] != nil }
                    out[name] = .choices(picked, probabilities: Dictionary(uniqueKeysWithValues: criteria.keys.map { ($0, picked.contains($0) ? confidence : 1 - confidence) }))
                } else if let c = a["choice"] as? String, criteria[c] != nil {
                    out[name] = .choice(c, confidence: confidence, probabilities: [c: confidence])
                }
            default:
                let t = a["text"] as? String
                out[name] = .text(t, found: t == nil ? 0 : confidence)
            }
        }
        return out
    }
}
