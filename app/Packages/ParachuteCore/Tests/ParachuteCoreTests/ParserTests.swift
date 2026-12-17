import Foundation
import Testing
@testable import ParachuteCore

@Suite struct ArgsScannerTests {
    @Test func streamsTextAndDetectsCompletion() {
        var s = ArgsScanner(target: "text")
        var deltas: [String] = []
        var doneAt: Int?
        let chunks = ["{\"", "text", "\"", ": \"", "Open", "ing", " a \\\"tab\\", "\"", "\"", "}"]
        for (i, c) in chunks.enumerated() {
            deltas.append(s.feed(c))
            if s.isComplete && doneAt == nil { doneAt = i }
        }
        #expect(s.targetText == "Opening a \"tab\"")
        #expect(deltas[4] == "Open")
        #expect(doneAt == 9)
    }

    @Test func everySplitPointGivesTheSameResult() throws {
        let full = #"{"at": {"x": 1, "y": [2, {"text": "nested"}]}, "kind":"bubble", "text": "caf\u00e9 \ud83d\ude00 \n {x} ]", "z": "text"}"#
        let want = "café 😀 \n {x} ]"
        let scalars = Array(full.unicodeScalars)
        for split in 0..<scalars.count {
            let a = String(String.UnicodeScalarView(scalars[..<split]))
            let b = String(String.UnicodeScalarView(scalars[split...]))
            var s = ArgsScanner(target: "text")
            var acc = s.feed(a)
            #expect(!s.isComplete)
            acc += s.feed(b)
            #expect(s.isComplete, "split \(split)")
            #expect(acc == want, "split \(split)")
        }
    }

    @Test func scalarByScalar() {
        let full = #"{"text":"a\\b\/c\td","other":{"text":"no"}}"#
        var s = ArgsScanner(target: "text")
        var acc = ""
        for c in full.unicodeScalars { acc += s.feed(String(c)) }
        #expect(s.isComplete)
        #expect(acc == "a\\b/c\td")
    }

    @Test func completionWithoutTarget() {
        var s = ArgsScanner(target: nil)
        _ = s.feed("{\"combo\": \"cmd+}\"")
        #expect(!s.isComplete)
        _ = s.feed("}")
        #expect(s.isComplete)
        #expect(s.targetText.isEmpty)
    }
}

@Suite struct SSETests {
    @Test func splitsEventsAtAnyByte() {
        let raw = Array("data: {\"a\":\"é\"}\n\n: keep-alive\n\ndata: [DONE]\r\n\r\n".utf8)
        for split in 0..<raw.count {
            var d = SSEDecoder()
            var events = d.push(raw[..<split])
            events += d.push(raw[split...])
            #expect(events == ["{\"a\":\"é\"}", "[DONE]"])
            #expect(d.finish() == nil)
        }
    }

    @Test func unterminatedTail() {
        var d = SSEDecoder()
        #expect(d.push(Array("data: x".utf8)).isEmpty)
        #expect(d.finish() == "x")
    }
}
