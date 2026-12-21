import Foundation
import Synchronization

/// Result of `LLM.warm()`.
public struct WarmInfo: Sendable {
    public var latency: Duration
    /// ALPN protocol of the connection, e.g. "h2".
    public var networkProtocol: String?
}

/// The model client for any OpenAI-compatible provider: one dedicated `URLSession` (HTTP/2,
/// keep-alive) shared by all requests.
public actor LLM {
    public let config: LLMConfig
    private let session: URLSession
    private let chatURL: URL
    private let modelsURL: URL
    private let filesURL: URL

    public init(config: LLMConfig) {
        self.config = config
        let c = URLSessionConfiguration.ephemeral
        c.httpMaximumConnectionsPerHost = 4
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 300
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.waitsForConnectivity = false
        c.networkServiceType = .responsiveData
        session = URLSession(configuration: c)
        chatURL = config.baseURL.appending(path: "chat/completions")
        modelsURL = config.baseURL.appending(path: "models")
        filesURL = config.baseURL.appending(path: "files")
    }

    deinit {
        session.invalidateAndCancel()
    }

    private func request(_ url: URL, method: String = "GET") -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        if !config.apiKey.isEmpty { r.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization") }
        for (k, v) in config.extraHeaders { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    // MARK: Warm-up

    /// Opens (or refreshes) the pooled connection — TCP + TLS + HTTP/2 — with a cheap
    /// `GET /models`, so the next request costs a single round trip.
    @discardableResult
    public func warm() async throws -> WarmInfo {
        let metrics = MetricsCollector()
        let start = ContinuousClock.now
        let (_, response) = try await session.data(for: request(modelsURL), delegate: metrics)
        let latency = ContinuousClock.now - start
        try Self.check(response, body: Data())
        return WarmInfo(latency: latency, networkProtocol: metrics.protocolName)
    }

    // MARK: Requests

    /// Persists the conversation prefix in DeepSeek's cache with a `max_tokens: 1` request, so a
    /// following `decide` on `conv` + new entries only prefills the new part. Use the same
    /// `thinking` as the decision (the prompt template differs between modes).
    public func prime(_ conv: Conversation, options: DecideOptions = DecideOptions()) async throws -> Usage {
        var r = request(chatURL, method: "POST")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = requestBody(conv, options: DecideOptions(thinking: options.thinking, maxTokens: 1), stream: false)
        let (data, response) = try await perform { try await self.session.data(for: r) }
        try Self.check(response, body: data)
        struct Response: Decodable { var usage: Usage? }
        do {
            return try JSONDecoder().decode(Response.self, from: data).usage ?? Usage()
        } catch {
            throw LLMError.stream("bad prime response: \(String(decoding: data.prefix(200), as: UTF8.self))")
        }
    }

    /// Streams a decision. `onEvent` receives events as they arrive — tool calls as soon as their
    /// arguments are complete. Cancelling the calling task cancels the HTTP request.
    public func decide(_ conv: Conversation, options: DecideOptions = DecideOptions(), preparedBody: Data? = nil,
                       onEvent: @escaping @Sendable (LLMEvent) -> Void = { _ in }) async throws -> AssistantTurn {
        var r = request(chatURL, method: "POST")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        r.httpBody = preparedBody ?? requestBody(conv, options: options, stream: true)
        let promptMessages = conv.pendingCalls.isEmpty ? conv.count : 0
        let epoch = conv.epoch

        let start = ContinuousClock.now
        var assembler = StreamAssembler(start: start, emit: onEvent)
        let (bytes, response) = try await perform { try await self.session.bytes(for: r) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            var body = Data()
            for try await b in bytes { body.append(b) }
            throw LLMError.api(status: http.statusCode, body: String(decoding: body, as: UTF8.self))
        }
        assembler.mark(.headers)
        var sse = SSEDecoder()
        do {
            for try await byte in bytes {
                if let payload = sse.push(byte) {
                    try assembler.onData(payload)
                    if assembler.isDone { break }
                }
            }
        } catch let e as LLMError {
            throw e
        } catch {
            try Task.checkCancellation()
            throw LLMError.http(error.localizedDescription)
        }
        if !assembler.isDone, let payload = sse.finish() {
            try assembler.onData(payload)
        }
        var turn = assembler.finish()
        turn.promptMessages = promptMessages
        turn.epoch = epoch
        return turn
    }

    // MARK: Models

    /// A model offered by the provider.
    public struct ModelInfo: Sendable, Hashable, Identifiable {
        public var id: String
        public var name: String
        /// Known to accept images / tool calls (nil: the provider doesn't say).
        public var vision: Bool?
        public var tools: Bool?
        public var contextLength: Int?
    }

    /// `GET /models`, in OpenAI format (OpenRouter adds modalities and supported parameters).
    public func listModels() async throws -> [ModelInfo] {
        let (data, response) = try await perform { try await self.session.data(for: self.request(self.modelsURL)) }
        try Self.check(response, body: data)
        guard case .array(let items)? = JSONValue.parse(String(decoding: data, as: UTF8.self))?["data"] else { return [] }
        return items.compactMap { item in
            guard case .string(let id)? = item["id"] else { return nil }
            var name = id
            if case .string(let n)? = item["name"] { name = n }
            var vision: Bool?, tools: Bool?, context: Int?
            if case .array(let mods)? = item["architecture"]?["input_modalities"] {
                vision = mods.contains { if case .string("image") = $0 { true } else { false } }
            }
            if case .array(let params)? = item["supported_parameters"] {
                tools = params.contains { if case .string("tools") = $0 { true } else { false } }
            }
            if case .number(let n)? = item["context_length"] { context = Int(n) }
            return ModelInfo(id: id, name: name, vision: vision, tools: tools, contextLength: context)
        }
    }

    /// A one-token chat request: checks the key, the endpoint and the model together.
    public func ping() async throws {
        var r = request(chatURL, method: "POST")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data(#"{"model":\#(JSON.quote(config.model)),"max_tokens":1,"messages":[{"role":"user","content":"ping"}]}"#.utf8)
        let (data, response) = try await perform { try await self.session.data(for: r) }
        try Self.check(response, body: data)
    }

    /// Whether the model accepts an image: false if the provider rejects image input.
    public func acceptsImages() async throws -> Bool {
        // 1×1 white PNG.
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC"
        var r = request(chatURL, method: "POST")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data(#"{"model":\#(JSON.quote(config.model)),"max_tokens":1,"messages":[{"role":"user","content":[{"type":"text","text":"ok"},{"type":"image_url","image_url":{"url":"data:image/png;base64,\#(png)"}}]}]}"#.utf8)
        let (data, response) = try await perform { try await self.session.data(for: r) }
        if let http = response as? HTTPURLResponse, (400..<500).contains(http.statusCode), http.statusCode != 401, http.statusCode != 403 {
            let body = String(decoding: data, as: UTF8.self).lowercased()
            if body.contains("image") || body.contains("vision") || body.contains("multimodal") { return false }
        }
        try Self.check(response, body: data)
        return true
    }

    // MARK: Files API

    /// Uploads an image with the Files API and returns its id. Referencing uploaded images makes
    /// requests much faster than inline base64 (the bytes aren't re-sent every request). The
    /// file expires after `ttl` (clamped to 1 h…30 d); delete it earlier with `deleteFile`.
    public func uploadImage(_ image: ScreenImage, ttl: Duration = .seconds(3600)) async throws -> String {
        let boundary = "pccore-\(UUID().uuidString)"
        let seconds = min(max(Int(ttl.components.seconds), 3600), 2_592_000)
        var body = Data()
        for (name, value) in [("purpose", "user_data"), ("expires_after[anchor]", "created_at"),
                              ("expires_after[seconds]", String(seconds))] {
            body.appendUTF8("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        let ext = image.mimeType == "image/png" ? "png" : "jpg"
        body.appendUTF8("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"frame.\(ext)\"\r\nContent-Type: \(image.mimeType)\r\n\r\n")
        body.append(image.jpeg)
        body.appendUTF8("\r\n--\(boundary)--\r\n")
        var r = request(filesURL, method: "POST")
        r.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        r.httpBody = body
        let (data, response) = try await perform { try await self.session.data(for: r) }
        try Self.check(response, body: data)
        guard case .string(let id)? = JSONValue.parse(String(decoding: data, as: UTF8.self))?["id"] else {
            throw LLMError.stream("upload response without id")
        }
        return id
    }

    public func deleteFile(_ id: String) async throws {
        let (data, response) = try await perform {
            try await self.session.data(for: self.request(self.filesURL.appending(path: id), method: "DELETE"))
        }
        try Self.check(response, body: data)
    }

    // MARK: Body

    /// Builds the request body. Everything before `"messages"` is fixed for a given mode, and the
    /// messages are the conversation's pre-rendered JSON, so prefixes stay byte-identical.
    public nonisolated func requestBody(_ conv: Conversation, options: DecideOptions = DecideOptions(), stream: Bool) -> Data {
        let thinking = options.thinking ?? config.thinking
        var head = "{\"model\":" + JSON.quote(config.model)
        switch (config.dialect, thinking) {
        case (.deepseek, .off): head += ",\"thinking\":{\"type\":\"disabled\"}"
        case (.deepseek, .low): head += ",\"thinking\":{\"type\":\"enabled\"},\"reasoning_effort\":\"low\""
        case (.deepseek, .high): head += ",\"thinking\":{\"type\":\"enabled\"},\"reasoning_effort\":\"high\""
        case (.openAI, .off): if let r = config.reasoningOff { head += ",\"reasoning_effort\":" + JSON.quote(r) }
        case (.openAI, .low): head += ",\"reasoning_effort\":\"low\""
        case (.openAI, .high): head += ",\"reasoning_effort\":\"high\""
        }
        if thinking == .off, let t = config.temperature, t.isFinite { head += ",\"temperature\":\(t)" }
        head += ",\"max_tokens\":\(options.maxTokens ?? config.maxTokens)"
        if stream { head += ",\"stream\":true,\"stream_options\":{\"include_usage\":true}" }
        head += ",\"tools\":"
        var d = Data()
        d.reserveCapacity(conv.byteCountHint + conv.toolsJSON.utf8.count + head.utf8.count + 16)
        d.appendUTF8(head)
        d.appendUTF8(conv.toolsJSON)
        d.appendUTF8(",\"messages\":")
        conv.writeMessages(into: &d)
        d.append(UInt8(ascii: "}"))
        return d
    }

    // MARK: Helpers

    private func perform<T>(_ op: () async throws -> T) async throws -> T {
        do {
            return try await op()
        } catch let e as LLMError {
            throw e
        } catch {
            try Task.checkCancellation()
            if let u = error as? URLError, u.code == .cancelled { throw CancellationError() }
            throw LLMError.http(error.localizedDescription)
        }
    }

    private static func check(_ response: URLResponse, body: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            throw LLMError.api(status: http.statusCode, body: String(decoding: body, as: UTF8.self))
        }
    }
}

/// Captures the negotiated protocol of a task.
private final class MetricsCollector: NSObject, URLSessionTaskDelegate, Sendable {
    private let name = Mutex<String?>(nil)
    var protocolName: String? { name.withLock { $0 } }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let p = metrics.transactionMetrics.last?.networkProtocolName
        name.withLock { $0 = p }
    }
}
