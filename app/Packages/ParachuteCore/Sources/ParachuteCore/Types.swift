import Foundation

/// Reasoning mode. `.off` is the default for interactive use; `.low` for the first plan of long tasks.
public enum Thinking: String, Sendable, Codable {
    case off, low, high
}

/// How a provider speaks the OpenAI chat-completions protocol.
public enum Dialect: String, Sendable, Codable {
    /// DeepSeek: `thinking` switch, Files API for images, prompt-cache usage fields.
    case deepseek
    /// Any other OpenAI-compatible endpoint (OpenRouter, OpenAI, LM Studio, …): images inline.
    case openAI
}

public struct LLMConfig: Sendable {
    public var apiKey: String
    public var dialect: Dialect = .deepseek
    /// Sent with every request (e.g. OpenRouter's app attribution headers).
    public var extraHeaders: [String: String] = [:]
    /// The model sees images. Text-only models get the UI graph and d1's readings instead.
    public var supportsImages = true
    /// Sent as `reasoning_effort` when thinking is off (e.g. "none" for local reasoning models,
    /// which otherwise think by default). Nil: nothing is sent.
    public var reasoningOff: String?
    /// The provider can store images (Files API) so requests reference them by id.
    public var supportsFiles: Bool { dialect == .deepseek && supportsImages }
    /// e.g. `https://api.deepseek.com` (without `/chat/completions`).
    public var baseURL: URL
    public var model: String
    public var thinking: Thinking
    public var maxTokens: Int
    /// Ignored by the API in thinking mode.
    public var temperature: Double?

    public static let defaultBaseURL = URL(string: "https://api.deepseek.com")!
    public static let defaultModel = "deepseek-flash"

    public init(apiKey: String, baseURL: URL = LLMConfig.defaultBaseURL, model: String = LLMConfig.defaultModel,
                thinking: Thinking = .off, maxTokens: Int = 1024, temperature: Double? = nil) {
        self.apiKey = apiKey; self.baseURL = baseURL; self.model = model
        self.thinking = thinking; self.maxTokens = maxTokens; self.temperature = temperature
    }

    /// Reads `DEEPSEEK_API_KEY` (and optional `DEEPSEEK_BASE_URL`).
    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> LLMConfig? {
        guard let key = env["DEEPSEEK_API_KEY"], !key.isEmpty else { return nil }
        var c = LLMConfig(apiKey: key)
        if let s = env["DEEPSEEK_BASE_URL"], let u = URL(string: s) { c.baseURL = u }
        return c
    }
}

/// Per-request overrides of `LLMConfig`.
public struct DecideOptions: Sendable {
    public var thinking: Thinking?
    public var maxTokens: Int?
    public init(thinking: Thinking? = nil, maxTokens: Int? = nil) {
        self.thinking = thinking; self.maxTokens = maxTokens
    }
}

/// Token usage as reported by the provider (cache fields where it reports them).
public struct Usage: Sendable, Equatable, Codable {
    public var promptTokens: Int
    public var completionTokens: Int
    public var promptCacheHitTokens: Int
    public var promptCacheMissTokens: Int

    public init(promptTokens: Int = 0, completionTokens: Int = 0, promptCacheHitTokens: Int = 0, promptCacheMissTokens: Int = 0) {
        self.promptTokens = promptTokens; self.completionTokens = completionTokens
        self.promptCacheHitTokens = promptCacheHitTokens; self.promptCacheMissTokens = promptCacheMissTokens
    }

    public var cacheHitRatio: Double {
        promptTokens == 0 ? 0 : Double(promptCacheHitTokens) / Double(promptTokens)
    }

    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens", completionTokens = "completion_tokens"
        case promptCacheHitTokens = "prompt_cache_hit_tokens", promptCacheMissTokens = "prompt_cache_miss_tokens"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        promptTokens = try c.decodeIfPresent(Int.self, forKey: .promptTokens) ?? 0
        completionTokens = try c.decodeIfPresent(Int.self, forKey: .completionTokens) ?? 0
        // Fireworks and other OpenAI-compatible services report cache hits inside
        // prompt_tokens_details. Preserve unknown cache statistics when neither is present.
        enum Details: String, CodingKey { case prompt = "prompt_tokens_details", cached = "cached_tokens" }
        let usage = try decoder.container(keyedBy: Details.self)
        let details = try? usage.nestedContainer(keyedBy: Details.self, forKey: .prompt)
        let hits = try c.decodeIfPresent(Int.self, forKey: .promptCacheHitTokens)
            ?? details?.decodeIfPresent(Int.self, forKey: .cached)
        promptCacheHitTokens = hits ?? 0
        let misses = try c.decodeIfPresent(Int.self, forKey: .promptCacheMissTokens)
        promptCacheMissTokens = misses ?? (hits == nil ? 0 : max(0, promptTokens - promptCacheHitTokens))
    }
}

/// A complete tool call from the model.
public struct ToolCall: Sendable, Equatable {
    /// Position in the assistant turn (parallel calls have 0, 1, 2…).
    public var index: Int
    public var callID: String
    public var name: String
    /// Parsed arguments; `.null` if the model produced invalid JSON (see `rawArgs`).
    public var args: JSONValue
    /// Arguments exactly as generated; replayed verbatim so the history stays cache-identical.
    public var rawArgs: String

    public init(index: Int, callID: String, name: String, args: JSONValue, rawArgs: String) {
        self.index = index; self.callID = callID; self.name = name; self.args = args; self.rawArgs = rawArgs
    }
}

public enum TimingMark: Sendable, Equatable {
    /// Response headers received.
    case headers
    /// First SSE chunk (usually an empty role delta).
    case firstChunk
    /// First generated token of any kind (reasoning, content or tool call).
    case firstToken
    /// First tool call whose arguments are complete.
    case firstToolCall
    case done
}

/// Events streamed by `LLM.decide` while the model is generating.
public enum LLMEvent: Sendable, Equatable {
    /// Elapsed time since the request was sent.
    case timing(TimingMark, Duration)
    case reasoningDelta(String)
    /// Plain assistant content (outside tool calls).
    case contentDelta(String)
    /// A tool call began (name known, arguments still streaming).
    case toolCallStarted(index: Int, callID: String, name: String)
    /// Incremental `text` of a `say` call, decoded from the partial JSON.
    case sayDelta(index: Int, callID: String, delta: String, textSoFar: String)
    /// A tool call whose arguments are complete; execute it right away.
    case toolCall(ToolCall)
    case usage(Usage)
}

public struct Timings: Sendable, Equatable {
    public var headers: Duration?
    public var firstChunk: Duration?
    public var firstToken: Duration?
    public var firstToolCall: Duration?
    public var total: Duration = .zero
    public init() {}
}

/// The finished assistant turn. Append it with `Conversation.appendAssistant(_:)`.
public struct AssistantTurn: Sendable, Equatable {
    public var reportedModel: String?
    public var content: String = ""
    /// Present only when thinking was on; must be replayed in later requests.
    public var reasoningContent: String?
    /// Ordered by index.
    public var toolCalls: [ToolCall] = []
    public var finishReason: String?
    public var usage: Usage?
    public var timings = Timings()
    /// Messages in the request that produced this turn (for token calibration).
    var promptMessages = 0
    var epoch = 0

    public init(content: String = "", reasoningContent: String? = nil, toolCalls: [ToolCall] = [],
                finishReason: String? = nil, usage: Usage? = nil) {
        self.content = content; self.reasoningContent = reasoningContent; self.toolCalls = toolCalls
        self.finishReason = finishReason; self.usage = usage
    }

    /// Decodes every tool call into a `Step`, in order.
    public var steps: [Result<Step, StepError>] {
        toolCalls.map { call in
            do throws(StepError) { return .success(try Step(call)) } catch { return .failure(error) }
        }
    }

    /// A truncated outer `steps` JSON object has no executable prefix. Keep the raw text
    /// out of the next prompt so the model doesn't copy a long malformed response again.
    public var onlyInvalidBatches: Bool {
        !toolCalls.isEmpty && toolCalls.allSatisfy { call in
            guard call.name == "steps" else { return false }
            guard case let .array(items)? = call.args["steps"] else { return true }
            return items.isEmpty
        }
    }

    /// Plain content the model wrote instead of calling `say` (it occasionally answers a question
    /// that way). Show it as a bubble when non-nil.
    public var unspokenContent: String? {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && !toolCalls.contains { $0.name == "say" } ? text : nil
    }

    /// Some models answer a direct question via the normally silent completion tool.
    /// The caller checks that the run has made no changes and has not already answered.
    public func answerInSummary(for request: String) -> String? {
        guard unspokenContent == nil, toolCalls.count == 1, let call = toolCalls.first,
              case .done(_, let summary)? = try? Step(call) else { return nil }
        let question = request.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard ["what ", "what's ", "what’s ", "how many ", "how much ", "which ", "who ", "when ", "where ", "tell me "]
            .contains(where: question.hasPrefix) else { return nil }
        let answer = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return answer.isEmpty ? nil : answer
    }
}

public enum LLMError: Error, Sendable, Equatable {
    case http(String)
    case api(status: Int, body: String)
    case stream(String)
}
