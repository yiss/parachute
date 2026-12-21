import Foundation
import Testing
@testable import ParachuteCore

@Suite struct ActionValidationTests {
    private func batch(_ steps: String) throws -> [ToolCall] {
        let json = "{\"steps\":[" + steps + "]}"
        let args = try #require(JSONValue.parse(json))
        return try #require(Tools.expandSteps(ToolCall(index: 0, callID: "b", name: "steps", args: args, rawArgs: json)))
    }

    @Test func failBeforeFirstWrite() throws {
        let first = #"{"tool":"click","id":"a2"},"#
        for bad in [#"{"tool":"click","x":1}"#, #"{"tool":"click","id":"a3","x":1,"y":3}"#,
                    #"{"tool":"click","x":20,"y":35,"frame":"gone"}"#, #"{"tool":"click","id":"a2","modifiers":["unknown"]}"#,
                    #"{"tool":"select","ids":["a2",null]}"#, #"{"tool":"select","ids":["a3","a3"]}"#,
                    #"{"tool":"type_text","text":"abc","into":""}"#, #"{"tool":"open_url","url":"file:///tmp/example"}"#,
                    #"{"tool":"scroll","x":2,"y":4,"dy":"1e150"}"#, #"{"tool":"steps","steps":[]}"#,
                    #"{"tool":"done"},{"tool":"click","id":"a3"}"#] {
            let parts = try batch(first+bad)
            #expect(Tools.batchIssue(parts)?.hasPrefix("Action 2:") == true)
        }
        #expect(Tools.batchIssue([]) != nil)
        let good = try batch(first + #"{"tool":"key","combo":"tab"},{"tool":"done"}"#)
        #expect(Tools.batchIssue(good) == nil)
        #expect(Tools.batchIssue(good, validate: { if case .key = $0.action { "no keyboard" } else { nil } }) == "Action 2: no keyboard")
        #expect(Tools.batchIssue(Array(repeating: good[0], count: 65)) != nil)
    }

    @Test func navigationUsesOnlyWebAddresses() {
        #expect(Tools.webURL("example.org/test")?.absoluteString == "https://example.org/test")
        #expect(Tools.webURL("http://localhost:3000")?.scheme == "http")
        for invalid in ["", "https://", "file:///Applications", "https://example.org\naddress", "https://person@example.org/"] {
            #expect(Tools.webURL(invalid) == nil)
        }
    }
}
