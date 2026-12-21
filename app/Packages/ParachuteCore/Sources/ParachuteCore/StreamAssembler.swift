import Foundation

private struct Chunk: Decodable {
    var model: String?
    var choices: [Choice]?
    var usage: Usage?
    var error: JSONValue?

    struct Choice: Decodable {
        var delta: Delta?
        var finish_reason: String?
    }

    struct Delta: Decodable {
        var content: String?
        var reasoning_content: String?
        var tool_calls: [ToolCallDelta]?
    }

    struct ToolCallDelta: Decodable {
        var index: Int
        var id: String?
        var function: FunctionDelta?
    }

    struct FunctionDelta: Decodable {
        var name: String?
        var arguments: String?
    }
}

/// Turns streamed chat-completion chunks into `LLMEvent`s and a final `AssistantTurn`.
struct StreamAssembler {
    /// Tool whose `text` argument is streamed as `.sayDelta`.
    static let sayTool = "say"

    private struct PartialCall {
        var id = ""
        var name = ""
        var args = ""
        var scanner = ArgsScanner(target: nil)
        var started = false
        var emitted: ToolCall?
    }

    private let start: ContinuousClock.Instant
    private let emit: (LLMEvent) -> Void
    private var content = ""
    private var reasoning = ""
    private var sawReasoning = false
    private var calls: [Int: PartialCall] = [:]
    private var finishReason: String?
    private var usage: Usage?
    private var model: String?
    private var timings = Timings()
    private(set) var isDone = false
    private let decoder = JSONDecoder()

    init(start: ContinuousClock.Instant = .now, emit: @escaping (LLMEvent) -> Void) {
        self.start = start
        self.emit = emit
    }

    mutating func mark(_ m: TimingMark) {
        let at = ContinuousClock.now - start
        switch m {
        case .headers: guard timings.headers == nil else { return }; timings.headers = at
        case .firstChunk: guard timings.firstChunk == nil else { return }; timings.firstChunk = at
        case .firstToken: guard timings.firstToken == nil else { return }; timings.firstToken = at
        case .firstToolCall: guard timings.firstToolCall == nil else { return }; timings.firstToolCall = at
        case .done: timings.total = at
        }
        emit(.timing(m, at))
    }

    /// Handles one SSE `data:` payload.
    mutating func onData(_ payload: String) throws {
        let data = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if data.isEmpty { return }
        if data == "[DONE]" { isDone = true; return }
        mark(.firstChunk)
        let chunk: Chunk
        do {
            chunk = try decoder.decode(Chunk.self, from: Data(data.utf8))
        } catch {
            throw LLMError.stream("bad chunk: \(data.prefix(200))")
        }
        if model == nil { model = chunk.model }
        if let err = chunk.error {
            throw LLMError.api(status: 200, body: "\(err)")
        }
        for choice in chunk.choices ?? [] {
            if let d = choice.delta {
                if let r = d.reasoning_content {
                    sawReasoning = true
                    if !r.isEmpty {
                        mark(.firstToken)
                        reasoning += r
                        emit(.reasoningDelta(r))
                    }
                }
                if let c = d.content, !c.isEmpty {
                    mark(.firstToken)
                    content += c
                    emit(.contentDelta(c))
                }
                for tc in d.tool_calls ?? [] {
                    mark(.firstToken)
                    onToolDelta(tc)
                }
            }
            if let f = choice.finish_reason { finishReason = f }
        }
        if let u = chunk.usage {
            usage = u
            emit(.usage(u))
        }
    }

    private mutating func onToolDelta(_ tc: Chunk.ToolCallDelta) {
        let index = tc.index
        var call = calls[index] ?? PartialCall()
        defer { calls[index] = call }
        if let id = tc.id { call.id += id }
        if let n = tc.function?.name { call.name += n }
        if !call.started && !call.name.isEmpty {
            call.started = true
            if call.name == Self.sayTool { call.scanner = ArgsScanner(target: "text") }
            emit(.toolCallStarted(index: index, callID: call.id, name: call.name))
        }
        guard let frag = tc.function?.arguments, !frag.isEmpty else { return }
        call.args += frag
        guard call.emitted == nil else { return }
        let delta = call.scanner.feed(frag)
        if !delta.isEmpty {
            emit(.sayDelta(index: index, callID: call.id, delta: delta, textSoFar: call.scanner.targetText))
        }
        if call.scanner.isComplete, let args = JSONValue.parse(call.args) {
            let done = ToolCall(index: index, callID: call.id, name: call.name, args: args, rawArgs: call.args)
            call.emitted = done
            mark(.firstToolCall)
            emit(.toolCall(done))
        }
    }

    /// Ends the stream: emits any call that never closed and builds the turn.
    mutating func finish() -> AssistantTurn {
        var toolCalls: [ToolCall] = []
        for index in calls.keys.sorted() {
            let call = calls[index]!
            if var tc = call.emitted {
                tc.rawArgs = call.args // whitespace may follow the closing brace
                toolCalls.append(tc)
            } else {
                let trimmed = call.args.trimmingCharacters(in: .whitespacesAndNewlines)
                let args: JSONValue = trimmed.isEmpty ? .object([:]) : (JSONValue.parse(call.args) ?? .null)
                let tc = ToolCall(index: index, callID: call.id, name: call.name, args: args, rawArgs: call.args)
                mark(.firstToolCall)
                emit(.toolCall(tc))
                toolCalls.append(tc)
            }
        }
        calls = [:]
        mark(.done)
        var turn = AssistantTurn(content: content, reasoningContent: sawReasoning ? reasoning : nil,
                                 toolCalls: toolCalls, finishReason: finishReason, usage: usage)
        turn.reportedModel = model
        turn.timings = timings
        return turn
    }
}
