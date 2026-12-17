import CoreGraphics
import Foundation

/// The `/v1/systemone` JSON shapes. llama.cpp and the mlx sidecar agree on the field names; mlx adds the
/// typed answers and `timings`.
enum Wire {
    struct Request: Encodable {
        var state: String?
        var images: [String]
        var questions: [String: D1Question]

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(state, forKey: .state)  // explicit null: the picture is the whole state
            if !images.isEmpty { try c.encode(images, forKey: .images) }
            try c.encode(questions, forKey: .questions)
        }

        enum CodingKeys: String, CodingKey { case state, images, questions }
    }

    struct Response: Decodable {
        var model: String?
        var answers: [String: Answer]
        var usage: Usage?
        var timings: Timings?
    }

    struct Usage: Decodable { var input_tokens: Int? }
    struct Timings: Decodable { var total_ms: Double? }

    struct ErrorBody: Decodable {
        struct Inner: Decodable {
            var code: Int?
            var message: String?
            var type: String?
        }
        var error: Inner
    }

    struct Edges: Decodable {
        var top: Double
        var bottom: Double
        var left: Double
        var right: Double

        var rect: CGRect { CGRect(x: left, y: top, width: right - left, height: bottom - top) }
    }

    struct BoxItem: Decodable {
        var box: Edges?
        var found: Double?
        var confidence: Double?
    }

    struct Answer: Decodable {
        var type: String
        var noul: Double?
        var choice: String?
        var choices: [String]?
        var confidence: Double?
        var probabilities: [String: Double]?
        var score: Double?
        var legend: [String: String]?
        var box: Edges?
        var boxes: [BoxItem]?
        var found: Double?
        var count: Int?
        var at_least: Bool?
        var text: String?
        var number: Double?
        var unit: String?
        var date: String?
        var interval: [Double]?
    }
}

extension D1Response {
    /// Decodes a `/v1/systemone` response body, throwing `D1Error.server` for an error body or a non-2xx status.
    public static func decode(_ data: Data, status: Int = 200) throws -> D1Response {
        let decoder = JSONDecoder()
        if !(200..<300).contains(status) || data.starts(with: Array(#"{"error""#.utf8)) {
            if let e = try? decoder.decode(Wire.ErrorBody.self, from: data) {
                throw D1Error.server(code: e.error.code ?? status, type: e.error.type ?? "error",
                                     message: e.error.message ?? "")
            }
            throw D1Error.server(code: status, type: "http", message: String(decoding: data.prefix(500), as: UTF8.self))
        }
        let wire: Wire.Response
        do {
            wire = try decoder.decode(Wire.Response.self, from: data)
        } catch {
            throw D1Error.badResponse(String(describing: error))
        }
        var answers: [String: D1Answer] = [:]
        answers.reserveCapacity(wire.answers.count)
        for (name, a) in wire.answers {
            answers[name] = try D1Answer(wire: a, name: name)
        }
        return D1Response(answers: answers, model: wire.model, inputTokens: wire.usage?.input_tokens,
                          serverMilliseconds: wire.timings?.total_ms)
    }
}

extension D1Answer {
    init(wire a: Wire.Answer, name: String) throws {
        func need<T>(_ v: T?, _ field: String) throws -> T {
            guard let v else { throw D1Error.badResponse("answer \(name) (\(a.type)) has no \(field)") }
            return v
        }
        switch a.type {
        case "noul":
            self = .noul(try need(a.noul, "noul"))
        case "choice":
            let probabilities = a.probabilities ?? [:]
            if let choices = a.choices {
                self = .choices(choices, probabilities: probabilities)
            } else {
                let choice = try need(a.choice, "choice")
                self = .choice(choice, confidence: a.confidence ?? probabilities[choice] ?? 0,
                               probabilities: probabilities)
            }
        case "score":
            let probs = (a.probabilities ?? [:]).compactMap { k, v in Int(k).map { ($0, v) } }.sorted { $0.0 < $1.0 }
            let levels = (a.legend ?? [:]).compactMap { k, v in Int(k).map { ($0, v) } }.sorted { $0.0 < $1.0 }
            self = .score(try need(a.score, "score"), confidence: a.confidence ?? 0,
                          probabilities: probs.map(\.1), levels: levels.map(\.1))
        case "box":
            let found = a.found ?? (a.box == nil ? 0 : 1)
            self = .box(a.box.map { D1Box(rect: $0.rect, found: found, confidence: a.confidence ?? 0) }, found: found)
        case "boxes":
            let boxes = (a.boxes ?? []).compactMap { item in
                item.box.map { D1Box(rect: $0.rect, found: item.found ?? 1, confidence: item.confidence ?? 0) }
            }
            self = .boxes(boxes, count: a.count ?? boxes.count, atLeast: a.at_least ?? false)
        case "text":
            self = .text(a.text, found: a.found ?? 0)
        case "number":
            let interval = a.interval.flatMap { $0.count == 2 && $0[0] <= $0[1] ? $0[0]...$0[1] : nil }
            self = .number(a.number, unit: a.unit, text: a.text, found: a.found, interval: interval)
        case "date":
            self = .date(a.date, text: a.text, found: a.found ?? 0)
        default:
            self = .unknown(type: a.type)
        }
    }
}
