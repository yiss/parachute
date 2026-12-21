import Foundation
import Synchronization
import Testing
@testable import ParachuteCore

/// Thread-safe event recorder for `@Sendable` callbacks.
final class EventLog: Sendable {
    private let events = Mutex<[LLMEvent]>([])
    func record(_ e: LLMEvent) { events.withLock { $0.append(e) } }
    var all: [LLMEvent] { events.withLock { $0 } }
}

func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "sse", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

/// Replays SSE bytes through the decoder and assembler, in chunks of `chunkSize` bytes.
func replay(_ data: Data, chunkSize: Int = 1) throws -> (AssistantTurn, [LLMEvent]) {
    let log = EventLog()
    var asm = StreamAssembler(emit: log.record)
    var sse = SSEDecoder()
    let bytes = Array(data)
    var i = 0
    outer: while i < bytes.count {
        for payload in sse.push(bytes[i..<min(i + chunkSize, bytes.count)]) {
            try asm.onData(payload)
            if asm.isDone { break outer }
        }
        i += chunkSize
    }
    if !asm.isDone, let p = sse.finish() { try asm.onData(p) }
    return (asm.finish(), log.all)
}

func summary(_ events: [LLMEvent]) -> [String] {
    events.compactMap {
        switch $0 {
        case .toolCallStarted(_, _, let name): "start:\(name)"
        case .sayDelta(_, _, let delta, _): "say:\(delta)"
        case .toolCall(let c): "call:\(c.name)"
        default: nil
        }
    }
}

@Suite struct StreamAssemblerTests {
    @Test func fireworksReportsTheServingModelAndNestedCacheCounts() throws {
        let sse = """
        data: {"model":"accounts/fireworks/models/deepseek-v4p1-flash-1214","choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"click","arguments":"{\\"id\\":\\"a1\\"}"}}]}}]}

        data: {"choices":[],"usage":{"prompt_tokens":4200,"prompt_tokens_details":{"cached_tokens":4096},"completion_tokens":19}}

        data: [DONE]

        """
        let (turn, _) = try replay(Data(sse.utf8), chunkSize: 3)
        #expect(turn.reportedModel == "accounts/fireworks/models/deepseek-v4p1-flash-1214")
        #expect(turn.toolCalls.first?.name == "click")
        #expect(turn.usage == Usage(promptTokens: 4200, completionTokens: 19, promptCacheHitTokens: 4096, promptCacheMissTokens: 104))
    }

    @Test func nativeCacheCountersTakePrecedence() throws {
        let json = #"{"prompt_tokens":100,"prompt_cache_hit_tokens":80,"prompt_cache_miss_tokens":20,"prompt_tokens_details":{"cached_tokens":0}}"#
        let usage = try JSONDecoder().decode(Usage.self, from: Data(json.utf8))
        #expect(usage.promptCacheHitTokens == 80)
        #expect(usage.promptCacheMissTokens == 20)
    }

    @Test func readOnlySummaryReachesTheUserExactlyOnce() {
        let answer = "Read the balance from the screen: $73 remaining."
        let done = ToolCall(index: 0, callID: "result", name: "done", args: .object(["summary": .string(answer)]), rawArgs: "{}")
        var turn = AssistantTurn(toolCalls: [done])
        #expect(turn.answerInSummary(for: "What's the remaining balance?") == answer)
        #expect(turn.answerInSummary(for: "Open the balance sheet") == nil)
        turn.content = "$73"
        #expect(turn.answerInSummary(for: "What's the remaining balance?") == nil)
        turn.content = ""
        turn.toolCalls.insert(ToolCall(index: 0, callID: "say", name: "say", args: .object([:]), rawArgs: "{}"), at: 0)
        #expect(turn.answerInSummary(for: "What's the remaining balance?") == nil)
    }

    @Test func interleavedParallelCallsAreEmittedWhenEachCloses() throws {
        let (turn, events) = try replay(fixture("interleaved"))
        let calls = events.compactMap { if case .toolCall(let c) = $0 { c.name } else { nil } }
        #expect(calls == ["key", "say", "click"])
        let sayText = events.compactMap { if case .sayDelta(_, _, let d, _) = $0 { d } else { nil } }.joined()
        #expect(sayText == "Café \"menu\" 🚀 done")
        // Text streams before the say call closes.
        let firstSay = try #require(events.firstIndex { if case .sayDelta = $0 { true } else { false } })
        let sayDone = try #require(events.firstIndex { if case .toolCall(let c) = $0 { c.name == "say" } else { false } })
        #expect(firstSay < sayDone)

        #expect(turn.toolCalls.map(\.name) == ["say", "click", "key"])
        #expect(turn.toolCalls[0].args["text"] == .string("Café \"menu\" 🚀 done"))
        #expect(turn.toolCalls[1].args["label"] == .string("Clicking \"OK\""))
        #expect(turn.toolCalls[2].rawArgs == #"{"combo": "cmd+}"}"#)
        #expect(turn.finishReason == "tool_calls")
        #expect(turn.usage?.promptCacheHitTokens == 896)
        #expect(turn.timings.firstToolCall != nil)
        #expect(turn.reasoningContent == nil)
    }

    @Test(arguments: [1, 7, 64, 100_000])
    func chunkingDoesNotChangeTheResult(chunkSize: Int) throws {
        for name in ["interleaved", "say_and_key", "thinking_say_key"] {
            let (a, ea) = try replay(fixture(name), chunkSize: 1)
            let (b, eb) = try replay(fixture(name), chunkSize: chunkSize)
            #expect(a.toolCalls == b.toolCalls)
            #expect(a.content == b.content)
            #expect(summary(ea) == summary(eb))
        }
    }

    @Test func recordedSayAndKey() throws {
        let (turn, events) = try replay(fixture("say_and_key"))
        #expect(turn.toolCalls.map(\.name) == ["say", "key"])
        #expect(turn.toolCalls[1].args["combo"] == .string("cmd+t"))
        let say = try #require(turn.toolCalls[0].args["text"]?.stringValue)
        let streamed = events.compactMap { if case .sayDelta(_, _, let d, _) = $0 { d } else { nil } }.joined()
        #expect(streamed == say)
        #expect(turn.unspokenContent == nil)
        let steps = turn.steps.compactMap { try? $0.get() }
        #expect(steps.count == 2)
    }

    @Test func recordedThinking() throws {
        let (turn, events) = try replay(fixture("thinking_say_key"))
        #expect(!(turn.reasoningContent ?? "").isEmpty)
        #expect(events.contains { if case .reasoningDelta = $0 { true } else { false } })
        let say = try #require(turn.toolCalls.first { $0.name == "say" }?.args["text"]?.stringValue)
        #expect(say.contains("\"like this\""))
        #expect(say.contains("🚀"))
        #expect(turn.toolCalls.contains { $0.name == "key" })
    }

    @Test func unterminatedCallIsFlushedAtFinish() throws {
        let log = EventLog()
        var asm = StreamAssembler(emit: log.record)
        try asm.onData(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"look","arguments":""}}]}}]}"#)
        let turn = asm.finish()
        #expect(turn.toolCalls.first?.args == .object([:]))
        #expect(log.all.contains { if case .toolCall = $0 { true } else { false } })
    }

    @Test func errorChunkThrows() {
        var asm = StreamAssembler(emit: { _ in })
        #expect(throws: LLMError.self) { try asm.onData(#"{"error":{"message":"boom"}}"#) }
    }
}
