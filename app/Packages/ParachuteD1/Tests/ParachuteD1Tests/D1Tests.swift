import CoreGraphics
import Foundation
import Testing
@testable import ParachuteD1

func fixture(_ name: String, _ ext: String = "json") throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

@Suite struct ParsingTests {
    @Test func mlxImageAnswers() throws {
        let r = try D1Response.decode(fixture("mlx_image"))
        #expect(r.model == "d1-2B-MLX-4bit")
        #expect(r.inputTokens == 1545)
        #expect(r.serverMilliseconds == 1440.96)
        let a = r.answers
        #expect(a.yes("modal_open"))
        #expect(abs(try #require(a.probability("modal_open")) - 0.9352) < 1e-3)

        guard case .choice(let kind, let confidence, let probabilities) = a["screen_kind"] else {
            Issue.record("screen_kind: \(String(describing: a["screen_kind"]))"); return
        }
        #expect(kind == "editor")
        #expect(confidence > 0.8)
        #expect(probabilities.count == 4)

        guard case .choices(let chosen, let each) = a["widgets"] else {
            Issue.record("widgets: \(String(describing: a["widgets"]))"); return
        }
        #expect(Set(chosen) == ["button", "text_field"])
        #expect(each.count == 3)

        guard case .score(let score, _, let levels, let names) = a["clutter"] else {
            Issue.record("clutter"); return
        }
        #expect(score == 0)
        #expect(levels.count == 3 && abs(levels.reduce(0, +) - 1) < 1e-6)
        #expect(names == ["low", "medium", "high"])

        let save = try #require(a["save"]?.box)
        #expect(abs(save.rect.minX - 0.656) < 1e-9 && abs(save.rect.maxX - 0.716) < 1e-9)
        #expect(abs(save.rect.minY - 0.408) < 1e-9 && abs(save.rect.maxY - 0.434) < 1e-9)
        #expect(save.confidence > 0.9 && save.found == 1)

        guard case .box(let giraffe, let found) = a["giraffe"] else { Issue.record("giraffe"); return }
        #expect(giraffe == nil)
        #expect(found < 0.5)

        guard case .boxes(let boxes, let count, let atLeast) = a["buttons"] else { Issue.record("buttons"); return }
        #expect(count == 2 && boxes.count == 2 && !atLeast)
    }

    @Test func mlxTypedReads() throws {
        let a = try D1Response.decode(fixture("mlx_text")).answers
        #expect(a["payee"] == .text("ACME SA", found: 0.9998985252522758))
        guard case .number(let total, let unit, let text, _, let interval) = a["total"] else {
            Issue.record("total"); return
        }
        #expect(total == 1234.5 && unit == "EUR" && text == "1 234,50 EUR" && interval == nil)
        guard case .date(let due, _, _) = a["due"] else { Issue.record("due"); return }
        #expect(due == "2026-04-03")
        guard case .number(let vat, _, _, let found, _) = a["vat"] else { Issue.record("vat"); return }
        #expect(vat == nil && found == 0)
    }

    @Test func llamaAnswers() throws {
        let r = try D1Response.decode(fixture("llama_image"))
        #expect(r.inputTokens == 1151)
        #expect(r.serverMilliseconds == nil)
        #expect(r.answers["screen_kind"]?.choice == "editor")
        #expect(r.answers.yes("modal_open", threshold: 0.9))
        guard case .score(let s, _, let p, let names) = r.answers["urg"] else { Issue.record("urg"); return }
        #expect(s == 1 && p.count == 3 && names.first == "low")
    }

    @Test(arguments: [("mlx_error", "a box or boxes question"), ("llama_error", "must be one of")])
    func errors(name: String, needle: String) throws {
        let data = try fixture(name)
        #expect {
            try D1Response.decode(data, status: 400)
        } throws: { error in
            guard case D1Error.server(let code, let type, let message) = error else { return false }
            return code == 400 && type == "invalid_request_error" && message.contains(needle)
        }
    }

    @Test func nonJSONErrorBody() {
        #expect(throws: D1Error.self) { try D1Response.decode(Data("Bad Gateway".utf8), status: 502) }
    }

    @Test func unknownTypeIsKept() throws {
        let json = #"{"answers":{"x":{"type":"spans","spans":[]}},"usage":{"input_tokens":3}}"#
        #expect(try D1Response.decode(Data(json.utf8)).answers["x"] == .unknown(type: "spans"))
    }
}

@Suite struct EncodingTests {
    func json(_ value: some Encodable) throws -> [String: Any] {
        let e = JSONEncoder()
        e.outputFormatting = [.withoutEscapingSlashes]
        return try #require(JSONSerialization.jsonObject(with: e.encode(value)) as? [String: Any])
    }

    @Test func requestShape() throws {
        let image = Data([0xFF, 0xD8, 0xFF, 0xE0, 0xFB, 0xFF])  // base64 has "/" and "+"
        let body = Wire.Request(state: nil, images: [D1Client.dataURL(image)], questions: D1Questions.keyframe(expect: "Did it open?"))
        let raw = try String(decoding: { let e = JSONEncoder(); e.outputFormatting = [.withoutEscapingSlashes]; return try e.encode(body) }(), as: UTF8.self)
        #expect(raw.contains(#""state":null"#))
        #expect(raw.contains("data:image/jpeg;base64,/9j/4Pv/"))
        let obj = try json(body)
        let qs = try #require(obj["questions"] as? [String: [String: Any]])
        #expect(qs.count == 5)
        #expect(qs["expectation_met"]?["type"] as? String == "noul")
        #expect((qs["screen_kind"]?["criteria"] as? [String: String])?.count == 10)
        #expect(qs["screen_kind"]?["multiple"] == nil)
    }

    @Test func questionShapes() throws {
        #expect(try json(D1Question.choice("Which?", criteria: ["a": "A"], multiple: true))["multiple"] as? Bool == true)
        let score = try json(D1Question.score("How urgent?", levels: ["low", "high"]))
        #expect(score["criteria"] as? [String] == ["low", "high"])
        #expect(try json(D1Question.boxes("Every icon.", max: 4))["max"] as? Int == 4)
        let est = try json(D1Question.estimate("How many?", range: 0...10, step: 1))
        #expect(est["type"] as? String == "number" && est["range"] as? [Double] == [0, 10])
        #expect(!D1Question.box("x").llamaCompatible && D1Question.noul("x").llamaCompatible)
        #expect(!D1Question.choice("x", criteria: [:], multiple: true).llamaCompatible)
    }

    @Test func pngDataURL() {
        #expect(D1Client.dataURL(Data([0x89, 0x50, 0x4E, 0x47, 0x0D])).hasPrefix("data:image/png;base64,"))
    }

    @Test func boxScaling() {
        let b = D1Box(rect: CGRect(x: 0.5, y: 0.25, width: 0.1, height: 0.2), found: 1, confidence: 1)
        #expect(b.rect(in: CGSize(width: 1000, height: 800)) == CGRect(x: 500, y: 200, width: 100, height: 160))
        #expect(b.center == CGPoint(x: 0.55, y: 0.35))
    }
}

/// Needs a running sidecar: `sidecars/d1/run.sh`, then `D1_LIVE=1 swift test` (optionally `D1_URL=...`).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["D1_LIVE"] != nil))
struct LiveTests {
    let client = D1Client(baseURL: ProcessInfo.processInfo.environment["D1_URL"] ?? "http://127.0.0.1:9931")

    @Test func keyframeAndGrounding() async throws {
        #expect(await client.health())
        let jpeg = try fixture("editor_saveas_1280", "jpg")
        let a = try await client.ask(state: nil, images: [jpeg], questions: D1Questions.keyframe(expect: "Did a 'Save As' sheet appear?"))
        #expect(a.yes("modal_open"))
        #expect(a.yes("expectation_met"))
        #expect(!a.yes("error_visible"))
        #expect(a["screen_kind"]?.choice == "editor")

        let save = try #require(try await client.ask(state: nil, images: [jpeg], questions: D1Questions.locate("the Save button"))["target"]?.box)
        // Ground truth from the page layout: x 0.656...0.716, y 0.408...0.434.
        #expect(CGRect(x: 0.656, y: 0.408, width: 0.06, height: 0.026).contains(save.center))
    }

    @Test func intent() async throws {
        let a = try await client.ask(state: "open safari and search for flights to lisbon", questions: D1Questions.intent)
        #expect(a["intent"]?.choice == "command")
    }

    @Test func serverErrorsSurface() async {
        await #expect(throws: D1Error.self) {
            _ = try await client.ask(state: "hello", questions: ["b": .box("Where?")])
        }
    }
}
