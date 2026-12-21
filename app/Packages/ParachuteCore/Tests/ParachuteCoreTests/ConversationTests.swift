import CoreTestKit
import CoreGraphics
import Foundation
import ParachuteKit
import Testing
@testable import ParachuteCore

private func parse(_ d: Data) throws -> [[String: Any]] {
    try #require(JSONSerialization.jsonObject(with: d) as? [[String: Any]])
}

private func turn(_ ids: [String]) -> AssistantTurn {
    AssistantTurn(toolCalls: ids.enumerated().map { i, id in
        ToolCall(index: i, callID: id, name: "key", args: .object(["combo": .string("cmd+t")]), rawArgs: #"{"combo": "cmd+t"}"#)
    })
}

@Suite struct ConversationTests {
    let image = ScreenImage(jpeg: TestKit.makeJPEG(width: 1280, height: 800))

    @Test func readsImageSizeAndEstimatesTokens() {
        #expect(image.width == 1280 && image.height == 800)
        #expect(image.estimatedTokens == 643)
        #expect(ScreenImage(jpeg: Data(), width: 640, height: 360).estimatedTokens == 188)
        #expect(ScreenImage(jpeg: Data(), width: 3000, height: 2000).estimatedTokens == 1027)
    }

    @Test func bindFileSwapsTheInlineImageForItsFile() throws {
        var conv = Conversation()
        conv.appendScreen(header: "[screen] a", image: image.withKey(7))
        conv.appendAssistant(turn(["c1"]))
        try conv.appendToolResult(callID: "c1", text: "look", image: image.withKey(8))
        let before = conv.serialize()
        #expect(String(decoding: before, as: UTF8.self).contains("base64,"))
        let bound7 = conv.bindFile(key: 7, fileID: "file-7")
        let bound8 = conv.bindFile(key: 8, fileID: "file-8")
        let bound9 = conv.bindFile(key: 9, fileID: "file-9")
        #expect(bound7 && bound8 && !bound9)
        let after = String(decoding: conv.serialize(), as: UTF8.self)
        #expect(!after.contains("base64,"))
        #expect(after.contains(#""file_id":"file-7""#) && after.contains(#""file_id":"file-8""#))
        #expect(after.utf8.count < before.count / 10)
        _ = try parse(conv.serialize())
    }

    @Test func serializationIsAnAppendOnlyBytePrefix() throws {
        var conv = Conversation()
        var previous = conv.serializedPrefix()
        func check(_ c: Conversation) throws {
            let now = c.serializedPrefix()
            #expect(now.starts(with: previous), "not a byte prefix")
            #expect(now == c.serializedPrefix())
            let full = c.serialize()
            #expect(full.starts(with: now))
            _ = try parse(full)
            previous = now
        }
        conv.appendScreen(header: "[f1 +0.00s full display 1]", image: image)
        try check(conv)
        conv.appendUser("open a new tab")
        try check(conv)
        conv.appendAssistant(turn(["c1", "c2"]))
        try check(conv)
        conv.appendScreen(header: "[f2 +0.50s atlas A]", image: image) // queued behind pending calls
        try check(conv)
        try conv.appendToolResult(callID: "c1", text: "ok")
        try check(conv)
        try conv.appendToolResult(callID: "c2", text: "ok", image: image)
        try check(conv)
        conv.appendAX(TestKit.fakeSafariAX())
        try check(conv)

        // A copy extended independently (e.g. a speculative request) keeps the shared prefix.
        var copy = conv
        copy.appendUser("thanks")
        #expect(copy.serialize().starts(with: conv.serializedPrefix()))
    }

    @Test func messageOrderIsAlwaysValid() throws {
        var conv = Conversation()
        conv.appendUser("go")
        conv.appendAssistant(turn(["c1", "c2"]))
        conv.appendScreen(header: "[f2]", image: image)
        try conv.appendToolResult(callID: "c2", text: "ok")
        #expect(throws: ConversationError.unknownCallID("zz")) { try conv.appendToolResult(callID: "zz", text: "ok") }

        var msgs = try parse(conv.serialize())
        #expect(msgs.map { $0["role"] as? String } == ["system", "user", "assistant", "tool", "tool", "user"])
        #expect(msgs[4]["tool_call_id"] as? String == "c1")
        #expect(msgs[4]["content"] as? String == Conversation.interruptedResult)
        let calls = try #require(msgs[2]["tool_calls"] as? [[String: Any]])
        #expect((calls[0]["function"] as? [String: Any])?["arguments"] as? String == #"{"combo": "cmd+t"}"#)
        #expect(msgs[2]["reasoning_content"] == nil)
        #expect(((msgs[5]["content"] as? [[String: Any]])?[1]["type"]) as? String == "image_url")

        try conv.appendToolResult(callID: "c1", text: "done")
        msgs = try parse(conv.serialize())
        #expect(msgs[4]["content"] as? String == "done")
        #expect(msgs.count == 6)

        conv.appendScreen(header: "[f3]", image: image.withFileID("file-api-1"))
        msgs = try parse(conv.serialize())
        let part = try #require((msgs[6]["content"] as? [[String: Any]])?[1])
        #expect(part["type"] as? String == "file" && part["file_id"] as? String == "file-api-1")
    }

    @Test func reasoningIsReplayed() throws {
        var conv = Conversation()
        var t = turn(["c1"])
        t.reasoningContent = "think"
        conv.appendAssistant(t)
        conv.resolvePending("ok")
        let msgs = try parse(conv.serialize())
        #expect(msgs[1]["reasoning_content"] as? String == "think")
        #expect(msgs[2]["content"] as? String == "ok")
    }

    @Test func epochsResetHistory() throws {
        var conv = Conversation()
        for i in 0..<14 { conv.appendScreen(header: "[f\(i)]", image: image) }
        #expect(conv.needsNewEpoch(EpochPolicy(maxImages: 12)))
        #expect(!conv.needsNewEpoch())
        conv.appendAssistant(turn(["c1"]))
        conv.appendScreen(header: "[f15 queued]", image: image)
        conv.startEpoch(summary: "Opened Safari, new tab.", keyframeHeader: "[f16 full]", keyframe: image)
        #expect(conv.epoch == 1)
        #expect(conv.pendingCalls.isEmpty)
        #expect(conv.imageCount == 2)
        #expect(!conv.needsNewEpoch())
        let msgs = try parse(conv.serialize())
        #expect(msgs.count == 4)
        #expect((msgs[1]["content"] as? String)?.contains("Opened Safari") == true)
    }

    @Test func compactEpochKeepsWordsAndActionsDropsImages() throws {
        var conv = Conversation()
        conv.appendNote("[ax] Chrome — big map")
        conv.appendScreen(header: "[f1 full]", image: image)
        conv.appendUser("seek to minute 20")
        conv.appendAssistant(turn(["c1"]))
        try conv.appendToolResult(callID: "c1", text: "ok: pressed k", image: image)
        conv.appendScreen(header: "[f2 changes]", image: image)
        conv.compactEpoch(note: "[current screen]", keyframeHeader: "[f3 full]", keyframe: image)
        #expect(conv.epoch == 1)
        #expect(conv.imageCount == 1)
        let msgs = try parse(conv.serialize())
        let text = String(decoding: conv.serialize(), as: UTF8.self)
        #expect(text.contains("seek to minute 20") && text.contains("cmd+t") && text.contains("ok: pressed k (image dropped)"))
        #expect(text.contains("[f2 changes] (image dropped)") && text.contains("[earlier accessibility map dropped]"))
        #expect(!text.contains("big map"))
        #expect(msgs.last?["role"] as? String == "user")
    }

    @Test func compactEpochDropsOldestExchangesWhenStillTooBig() throws {
        var conv = Conversation()
        for i in 0..<40 {
            conv.appendUser("request \(i) " + String(repeating: "x", count: 2000))
            conv.appendAssistant(turn(["c\(i)"]))
            try conv.appendToolResult(callID: "c\(i)", text: "ok")
        }
        conv.compactEpoch(note: "[now]", keyframeHeader: "[f9 full]", keyframe: image, maxTokens: 8_000)
        let msgs = try parse(conv.serialize())
        #expect(msgs[1]["role"] as? String == "user")
        #expect(conv.estimatedTokens < 10_000)
        #expect(String(decoding: conv.serialize(), as: UTF8.self).contains("request 39"))
    }

    @Test func openAIDialectOmitsDeepSeekFields() throws {
        var config = LLMConfig(apiKey: "k", model: "openai/gpt-x")
        config.dialect = .openAI
        let body = String(decoding: LLM(config: config).requestBody(Conversation(), stream: true), as: UTF8.self)
        #expect(!body.contains("thinking"))
        #expect(body.contains(#""model":"openai/gpt-x""#))
        #expect(!config.supportsFiles)
        config.thinking = .low
        #expect(String(decoding: LLM(config: config).requestBody(Conversation(), stream: true), as: UTF8.self).contains(#""reasoning_effort":"low""#))
    }

    @Test func localTextOnlyModel() throws {
        var config = LLMConfig(apiKey: "", model: "lfm3:latest")
        config.dialect = .openAI
        config.supportsImages = false
        config.reasoningOff = "none"
        let body = String(decoding: LLM(config: config).requestBody(Conversation(), stream: true), as: UTF8.self)
        #expect(body.contains(#""reasoning_effort":"none""#))
        #expect(!config.supportsFiles)
    }

    @Test func calibrationFromUsage() {
        var conv = Conversation()
        conv.appendUser("hello")
        conv.observeUsage(Usage(promptTokens: 5000))
        #expect(conv.estimatedTokens == 5000)
        conv.appendUser("more")
        #expect(conv.estimatedTokens > 5000 && conv.estimatedTokens < 5020)
    }

    @Test func jsonEscaping() throws {
        var conv = Conversation()
        conv.appendUser("quote \" backslash \\ newline \n tab \t bell \u{7} emoji 🚀 sep \u{2028}")
        let msgs = try parse(conv.serialize())
        #expect(msgs[1]["content"] as? String == "User: quote \" backslash \\ newline \n tab \t bell \u{7} emoji 🚀 sep \u{2028}")
    }

    @Test func requestBody() throws {
        let llm = LLM(config: LLMConfig(apiKey: "test"))
        var conv = Conversation()
        conv.appendUser("hi")
        var b = try #require(JSONSerialization.jsonObject(with: llm.requestBody(conv, stream: true)) as? [String: Any])
        #expect((b["thinking"] as? [String: Any])?["type"] as? String == "disabled")
        #expect((b["stream_options"] as? [String: Any])?["include_usage"] as? Bool == true)
        #expect(((b["messages"] as? [[String: Any]])?[1]["content"]) as? String == "User: hi")
        #expect((b["tools"] as? [Any])?.count == 17)
        b = try #require(JSONSerialization.jsonObject(with: llm.requestBody(conv, options: DecideOptions(thinking: .low, maxTokens: 1), stream: false)) as? [String: Any])
        #expect(b["reasoning_effort"] as? String == "low")
        #expect(b["max_tokens"] as? Int == 1)
        #expect(b["stream"] == nil)
    }
}

@Suite struct PromptAndToolsTests {
    @Test func promptIsCompact() {
        #expect(Prompt.system.count < 1800 * 3)
        #expect(!Prompt.system.contains("\\\n"))
    }

    @Test func rendersAX() {
        let snap = AXSnapshot(timestamp: .now, app: "Safari", bundleID: "", pid: 0, windowTitle: "Apple", windowFrame: .zero, elements: [
            UIElementInfo(id: "a1", role: "AXButton", label: "New Tab", value: nil, frame: CGRect(x: 10, y: 20, width: 30, height: 40), enabled: true, focused: false),
            UIElementInfo(id: "a2", role: "AXTextField", label: "Address\nbar", value: "apple.com", frame: .zero, enabled: false, focused: true),
        ], truncated: false)
        #expect(Prompt.renderAX(snap) == "[ax] Safari — \"Apple\"\na1 Button \"New Tab\"\na2 TextField \"Address bar\" =\"apple.com\" *focused -disabled")
        #expect(Prompt.renderAX(snap, withFrames: true).contains("a1 Button \"New Tab\" @10,20 30x40"))
    }

    @Test func scopedBatchDeclaresTheAvailableActionFields() throws {
        let names: Set<String> = ["click", "drag", "type_text", "steps", "done"]
        let text = Tools.schema(names: names)
        #expect(text == Tools.schema(names: names))
        guard case .array(let tools) = JSONValue.parse(text),
              let batch = tools.first(where: { $0["function"]?["name"]?.stringValue == "steps" }),
              let items = batch["function"]?["parameters"]?["properties"]?["steps"]?["items"],
              let fields = items["properties"] else { Issue.record("Missing batch schema"); return }
        #expect(fields["tool"]?["enum"] == .array([.string("click"), .string("type_text"), .string("drag"), .string("done")]))
        #expect(fields["combo"] == nil)
        #expect(fields["url"] == nil)
        for item in tools where item["function"]?["name"]?.stringValue != "steps" {
            guard case .object(let direct) = item["function"]?["parameters"]?["properties"] else { Issue.record("Malformed tool"); continue }
            for (name, field) in direct { #expect(fields[name] == field) }
        }
    }

    @Test func schemaIsValidAndComplete() throws {
        let tools = try #require(JSONSerialization.jsonObject(with: Data(Tools.json.utf8)) as? [[String: Any]])
        let names = tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        #expect(names == ["click", "set_value", "select", "type_text", "key", "scroll", "drag", "open_app", "open_url",
                          "steps", "look", "locate", "read_page", "say", "todo", "ask_user", "done"])
        #expect(names == Tools.names)
        // `steps` is expanded into its actions before parsing.
        for name in names where name != "steps" {
            do {
                _ = try Step(ToolCall(index: 0, callID: "c", name: name, args: .object([:]), rawArgs: "{}"))
            } catch {
                guard case .field = error else { Issue.record("\(name): \(error)"); continue }
            }
        }
    }
}

@Suite struct StepMappingTests {
    func call(_ name: String, _ json: String) -> ToolCall {
        ToolCall(index: 0, callID: "c1", name: name, args: JSONValue.parse(json) ?? .null, rawArgs: json)
    }

    @Test func mapsClickWithCoordinateConversion() throws {
        let step = try Step(call("click", #"{"x": "100", "y": 50.5, "display": 2, "frame": "f12", "count": 2, "expect": "menu open"}"#))
        guard case .act(let id, let planned) = step else { Issue.record("not an action"); return }
        #expect(id == "c1")
        #expect(planned.display == 2 && planned.frame == 12 && planned.usesImageCoordinates)
        #expect(planned.label == "Clicking")
        let req = planned.request(id: 7) { d, f, p in
            #expect(d == 2 && f == 12)
            return CGPoint(x: p.x / 2 + 1000, y: p.y / 2)
        }
        #expect(req.id == 7)
        #expect(req.action == .click(x: 1050, y: 25.25, button: .left, count: 2))
        #expect(req.expect == "menu open")
    }

    @Test func mapsClickByIDAndSetValue() throws {
        #expect(try Step(call("click", ##"{"id": "#a12"}"##)) == .act(callID: "c1", PlannedAction(action: .press(id: "a12"), display: nil, expect: nil, label: "Clicking")))
        #expect(try Step(call("set_value", #"{"id": "a40", "value": "1:20"}"#)) == .act(callID: "c1", PlannedAction(action: .setValue(id: "a40", value: "1:20"), display: nil, expect: nil, label: "Setting")))
        #expect(throws: StepError.field(tool: "set_value", field: "value")) { try Step(call("set_value", #"{"id": "a40"}"#)) }
    }

    @Test func rendersGraphWithNestingAndRanges() {
        let snap = AXSnapshot(timestamp: .now, app: "Brave Browser", bundleID: "", pid: 1, windowTitle: "Tiny Desk", windowFrame: .zero, elements: [
            UIElementInfo(id: "a1", role: "WebArea", label: "Tiny Desk", value: nil, frame: .zero, enabled: true, focused: false, depth: 0, container: true),
            UIElementInfo(id: "a2", role: "Group", label: "Video player", value: nil, frame: .zero, enabled: true, focused: false, depth: 1, container: true),
            UIElementInfo(id: "a3", role: "Slider", label: "Seek slider", value: "4", frame: .zero, enabled: true, focused: false, depth: 2,
                          range: ValueRange(min: 0, max: 1531, value: 4, text: "0:04 of 25:31")),
        ], truncated: false, url: "https://www.youtube.com/watch?v=x")
        let text = Prompt.renderAX(snap)
        #expect(text.contains("<https://www.youtube.com/watch?v=x>"))
        #expect(text.contains("\n  a2 Group \"Video player\""))
        #expect(text.contains("\n    a3 Slider \"Seek slider\" 0:04 of 25:31 [0-1531]"))
    }

    @Test func fileWorkActions() throws {
        // A plain click presses; a double click or ⌘-click is a pointer click on the element.
        if case .act(_, let p) = try Step(call("click", #"{"id": "a3"}"#)) { #expect(p.action == .press(id: "a3")) } else { Issue.record("click") }
        if case .act(_, let p) = try Step(call("click", #"{"id": "a3", "count": 2}"#)) {
            #expect(p.action == .clickElement(id: "a3", button: .left, count: 2))
        } else { Issue.record("double click") }
        if case .act(_, let p) = try Step(call("click", #"{"id": "a4", "modifiers": ["cmd"]}"#)) {
            #expect(p.action == .clickElement(id: "a4", button: .left, count: 1))
            #expect(p.request(id: 1) { _, _, pt in pt }.modifiers == ["cmd"])
        } else { Issue.record("cmd click") }
        if case .act(_, let p) = try Step(call("drag", ##"{"from": "a4", "to": "#a9"}"##)) {
            #expect(p.action == .dragElements(from: "a4", to: "a9"))
        } else { Issue.record("drag ids") }
        #expect(try Step(call("todo", #"{"items": [{"text": "Screenshots", "done": true}, {"text": "PDFs", "done": false}]}"#))
            == .todo(callID: "c1", [TodoItem(text: "Screenshots", done: true), TodoItem(text: "PDFs", done: false)]))
        #expect(Tools.names.contains("todo"))
        let batch = call("steps", #"{"steps": [{"tool": "click", "id": "a12"}, {"tool": "type_text", "text": "hi", "into": "a14", "submit": true}, {"tool": "rm", "path": "/"}, {"tool": "done", "summary": "ok"}]}"#)
        let parts = try #require(Tools.expandSteps(batch))
        #expect(parts.map(\.callID) == ["c1#1", "c1#2", "c1#3", "c1#4"])
        if case .act(let id, let plan) = try Step(parts[0]) { #expect(id == "c1#1" && plan.action == .press(id: "a12")) } else { Issue.record("click in steps") }
        if case .act(_, let plan) = try Step(parts[1]) { #expect(plan.action == .type(text: "hi", into: "a14", submit: true)) } else { Issue.record("type_text in steps") }
        #expect(throws: (any Error).self) { try Step(parts[2]) }
        #expect(try Step(parts[3]) == .done(callID: "c1#4", summary: "ok"))
        #expect(Tools.expandSteps(call("look", "{}")) == nil)
        #expect(try Step(call("locate", #"{"what": "the play icon"}"#)) == .locate(callID: "c1", what: "the play icon"))
        if case .todo(_, let items) = try Step(call("todo", #"{"items": [{"text": "Find the thread", "done": false, "look_for": ["search field", "bedtime stories"]}]}"#)) {
            #expect(items.first?.lookFor == ["search field", "bedtime stories"])
        } else { Issue.record("todo look_for") }
        if case .act(_, let p) = try Step(call("select", #"{"ids": ["a1", "a2"]}"#)) { #expect(p.action == .select(ids: ["a1", "a2"])) } else { Issue.record("select") }
    }

    @Test func mapsOtherActions() throws {
        #expect(try Step(call("click", ##"{"id": "#a12", "label": "New tab"}"##))
            == .act(callID: "c1", PlannedAction(action: .press(id: "a12"), display: nil, expect: nil, label: "New tab")))
        if case .act(_, let p) = try Step(call("open_app", #"{"name": "TextEdit"}"#)) {
            #expect(p.label == "Opening TextEdit" && p.action == .openApp(name: "TextEdit"))
        } else { Issue.record("open_app") }
        if case .act(_, let p) = try Step(call("drag", #"{"from_x": 1, "from_y": 2, "to_x": 3, "to_y": 4}"#)) {
            let r = p.request(id: 1) { _, _, pt in CGPoint(x: pt.x * 10, y: pt.y * 10) }
            #expect(r.action == .drag(fromX: 10, fromY: 20, toX: 30, toY: 40))
        } else { Issue.record("drag") }
        #expect(try Step(call("look", "{}")) == .look(callID: "c1", display: nil, full: true))
        #expect(try Step(call("done", #"{"summary": "ok"}"#)) == .done(callID: "c1", summary: "ok"))
        // Tools that went around the UI are gone.
        #expect(throws: StepError.unknownTool("applescript")) { try Step(call("applescript", #"{"script": "beep"}"#)) }
    }

    @Test func centeredDragConvertsExactlyOnceAndRejectsAmbiguity() throws {
        guard case let .act(_, plan) = try Step(call("drag", #"{"box":[100,90,40,60]}"#)) else {
            Issue.record("missing gesture"); return
        }
        #expect(plan.action == .drag(fromX: 80, fromY: 60, toX: 120, toY: 120))
        let request = plan.request(id: 1) { _, _, p in CGPoint(x: p.x*2-360, y: p.y/2) }
        #expect(request.action == .drag(fromX: -200, fromY: 30, toX: -120, toY: 60))
        for invalid in [#"{"box":[1,2,3]}"#, #"{"box":[8,8,0,8]}"#, #"{"box":[1,2,6,4]}"#,
                        #"{"box":[5,6,2,2],"from":"a1","to":"a2"}"#, #"{"box":[5,6,2,2],"to_x":10}"#] {
            #expect(throws: StepError.field(tool: "drag", field: "box")) { try Step(call("drag", invalid)) }
        }
    }

    @Test func invalidBatchRecoveryNeverDropsValidCalls() {
        let broken = ToolCall(index: 0, callID: "bad", name: "steps", args: .null, rawArgs: "{")
        let empty = call("steps", #"{"steps":[]}"#)
        #expect(AssistantTurn(toolCalls: [broken, empty]).onlyInvalidBatches)
        #expect(!AssistantTurn().onlyInvalidBatches)
        #expect(!AssistantTurn(toolCalls: [call("key", #"{"combo":"up"}"#), broken]).onlyInvalidBatches)
        #expect(!AssistantTurn(toolCalls: [call("steps", #"{"steps":[{"tool":"done"}]}"#)]).onlyInvalidBatches)
    }

    @Test func relativeOffsetsRemainSingleModelSelectedDrags() throws {
        let c = call("drag", #"{"box":[100,100,30,10],"polar":[60,90]}"#)
        #expect(Tools.expandSteps(c) == nil)
        guard case let .act(_, plan) = try Step(c) else { Issue.record("expected drag"); return }
        #expect(plan.action == .drag(fromX: 85, fromY: 155, toX: 115, toY: 165))
        for json in [#"{"box":[50,20,40,20],"polar":[60,270]}"#, #"{"polar":[10,0]}"#,
                     #"{"box":[20,20,10,10],"polar":[1,2,3]}"#, #"{"box":[1,2,1,1],"polar":[-1,0]}"#] {
            #expect(throws: StepError.self) { try Step(call("drag", json)) }
        }
    }

    @Test func mapsKeySequences() throws {
        #expect(throws: StepError.self) { try Step(call("click", #"{"display":-1,"x":5,"y":5}"#)) }
        #expect(throws: StepError.self) { try Step(call("drag", #"{"display":1e35,"box":[20,30,5,5]}"#)) }
        #expect(Step.keySequence("left", repeat: 1e200, max: 3) == "left left left")
        func keys(_ json: String) throws -> String? {
            guard case .act(_, let planned) = try Step(call("key", json)), case .key(let combo) = planned.action else { return nil }
            return combo
        }
        #expect(try keys(#"{"combo": "cmd + t"}"#) == "cmd+t")
        #expect(try keys(#"{"combo": "down left", "repeat": 3}"#) == "down left down left down left")
        #expect(try keys(#"{"combo": "down, left x2"}"#) == "down left down left")
        #expect(try keys(#"{"combo": "x"}"#) == "x")
        #expect(try keys(#"{"combo": "up", "repeat": 1000}"#)?.split(separator: " ").count == Step.maxKeys)
        let run = try Step(call("key", #"{"combo": "down left", "repeat": 5000, "until": "256"}"#))
        guard case .act(_, let planned) = run, case .key(let combo) = planned.action else { Issue.record("not a key step"); return }
        #expect(planned.until == "256")
        #expect(combo.split(separator: " ").count == Step.maxKeysUntil)
    }

    @Test func mapsSay() throws {
        let step = try Step(call("say", #"{"text": "Click here", "at": {"x": 10, "y": 20}, "arrow_to": "a7"}"#))
        #expect(step == .overlay(callID: "c1", .say(text: "Click here", at: .point(CGPoint(x: 10, y: 20), display: nil), arrowTo: .element("a7"))))
    }

    @Test func reportsErrors() {
        #expect(throws: StepError.unknownTool("nope")) { try Step(call("nope", "{}")) }
        #expect(throws: StepError.invalidJSON(tool: "click")) { try Step(call("click", "not json")) }
        #expect(throws: StepError.field(tool: "key", field: "combo")) { try Step(call("key", "{}")) }
    }
}

@Suite struct AXDiffTests {
    private func snap(_ els: [(String, String, String?)], title: String = "Page") -> AXSnapshot {
        AXSnapshot(timestamp: Date(), app: "Safari", bundleID: "com.apple.Safari", pid: 42, windowTitle: title,
                   windowFrame: .zero, elements: els.map { UIElementInfo(id: $0.0, role: "Button", label: $0.1, value: $0.2, frame: .zero, enabled: true, focused: false) },
                   truncated: false)
    }

    @Test func diffListsAddedChangedAndGoneElements() throws {
        let a = snap([("a1", "Back", nil), ("a2", "Search", "mac"), ("a3", "Buy", nil)])
        let b = snap([("a1", "Back", nil), ("a2", "Search", "macbook"), ("a4", "Air", nil)])
        let d = try #require(Prompt.renderAXDiff(from: a, to: b))
        #expect(d.hasPrefix("[ax changes] Safari"))
        #expect(d.contains("\n~ a2 Button \"Search\" =\"macbook\""))
        #expect(d.contains("\n+ a4 Button \"Air\""))
        #expect(d.contains("\n- a3"))
        #expect(!d.contains("a1"))
        #expect(Prompt.renderAXDiff(from: a, to: a) == "[ax] unchanged")
        #expect(Prompt.renderAXDiff(from: a, to: snap([], title: "Other")) == nil)
    }
}
