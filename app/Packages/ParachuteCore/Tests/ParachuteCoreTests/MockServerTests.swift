import Foundation
import Network
import Synchronization
import Testing
@testable import ParachuteCore

/// A local HTTP/1.1 server for exercising `LLM` without the network.
final class MockServer: Sendable {
    let listener: NWListener
    let port: UInt16
    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener; self.port = port
    }

    deinit { listener.cancel() }

    private final class Once: @unchecked Sendable {
        let lock = NSLock()
        var k: CheckedContinuation<UInt16, Never>?
        func resume(_ v: UInt16) {
            lock.lock(); defer { lock.unlock() }
            k?.resume(returning: v); k = nil
        }
    }

    static func start(_ handle: @escaping @Sendable (Conn) async -> Void) async throws -> MockServer {
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "mock")
        listener.newConnectionHandler = { c in
            c.start(queue: queue)
            Task { await handle(Conn(c)) }
        }
        let once = Once()
        let port = await withCheckedContinuation { (k: CheckedContinuation<UInt16, Never>) in
            once.k = k
            listener.stateUpdateHandler = { state in
                if case .ready = state { once.resume(listener.port?.rawValue ?? 0) }
            }
            listener.start(queue: queue)
        }
        return MockServer(listener: listener, port: port)
    }

    struct Conn: Sendable {
        let c: NWConnection
        init(_ c: NWConnection) { self.c = c }

        func receive() async -> (Data?, Bool) {
            await withCheckedContinuation { k in
                c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                    k.resume(returning: (data, complete || error != nil))
                }
            }
        }

        /// Reads one request; returns its body.
        func readRequest() async -> String {
            var buf = Data()
            while true {
                let (d, done) = await receive()
                if let d { buf.append(d) }
                if let h = buf.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: buf[..<h.lowerBound], as: UTF8.self).lowercased()
                    let len = head.split(separator: "\r\n").first { $0.hasPrefix("content-length:") }
                        .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                    if buf.count >= h.upperBound + len {
                        return String(decoding: buf[h.upperBound..<(h.upperBound + len)], as: UTF8.self)
                    }
                }
                if done { return "" }
            }
        }

        func send(_ s: String) async {
            await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
                c.send(content: Data(s.utf8), completion: .contentProcessed { _ in k.resume() })
            }
        }

        func close() { c.cancel() }
    }
}


private let head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n"

private func toolChunk(_ index: Int, id: String? = nil, name: String? = nil, _ args: String) -> String {
    var tc: [String: Any] = ["index": index, "function": ["arguments": args].merging(name.map { ["name": $0] } ?? [:]) { a, _ in a }]
    if let id { tc["id"] = id }
    let obj: [String: Any] = ["choices": [["index": 0, "delta": ["tool_calls": [tc]]]]]
    let data = try! JSONSerialization.data(withJSONObject: obj)
    return "data: " + String(decoding: data, as: UTF8.self) + "\n\n"
}

@Suite(.serialized) struct MockServerTests {
    @Test func toolCallsAreDispatchedBeforeTheStreamEnds() async throws {
        let body = Mutex<String>("")
        let server = try await MockServer.start { conn in
            let req = await conn.readRequest()
            body.withLock { $0 = req }
            await conn.send(head)
            await conn.send("data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"}}]}\n\n")
            await conn.send(toolChunk(0, id: "call_0", name: "key", ""))
            await conn.send(toolChunk(0, #"{"combo":"cmd+t","expect":"new tab"}"#))
            await conn.send(toolChunk(1, id: "call_1", name: "say", #"{"text":"Open"#))
            try? await Task.sleep(for: .milliseconds(300))
            await conn.send(toolChunk(1, #"ing"}"#))
            await conn.send("data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20,\"prompt_cache_hit_tokens\":90,\"prompt_cache_miss_tokens\":10}}\n\ndata: [DONE]\n\n")
            conn.close()
        }
        let llm = LLM(config: LLMConfig(apiKey: "test-key", baseURL: server.baseURL))
        var conv = Conversation()
        conv.appendUser("open a new tab")
        let start = ContinuousClock.now
        let seen = Mutex<[(Duration, LLMEvent)]>([])
        let turn = try await llm.decide(conv) { e in seen.withLock { $0.append((ContinuousClock.now - start, e)) } }

        let sent = try #require(JSONSerialization.jsonObject(with: Data(body.withLock { $0 }.utf8)) as? [String: Any])
        #expect(((sent["messages"] as? [[String: Any]])?[1]["content"]) as? String == "User: open a new tab")
        #expect(sent["stream"] as? Bool == true)

        let events = seen.withLock { $0 }
        let keyAt = try #require(events.first { if case .toolCall(let c) = $0.1 { c.name == "key" } else { false } }?.0)
        #expect(keyAt < .milliseconds(250), "first call at \(keyAt)")
        #expect(events.contains { if case .sayDelta(_, _, _, "Open") = $0.1 { $0.0 < .milliseconds(250) } else { false } })
        #expect(turn.toolCalls.count == 2)
        #expect(turn.toolCalls[1].args["text"] == .string("Opening"))
        #expect(turn.timings.total >= .milliseconds(300))
        #expect(turn.usage?.promptCacheHitTokens == 90)
        guard case .act(_, let planned)? = try? turn.steps.first?.get() else { Issue.record("no action"); return }
        #expect(planned.expect == "new tab")
    }

    @Test func cancellingTheTaskAbortsTheRequest() async throws {
        let hungUp = Mutex<Duration?>(nil)
        let server = try await MockServer.start { conn in
            _ = await conn.readRequest()
            await conn.send(head)
            await conn.send(toolChunk(0, id: "c", name: "say", #"{"text":"hel"#))
            let start = ContinuousClock.now
            // Wait for the client to hang up (receive completes with EOF or error).
            while true {
                let (d, done) = await conn.receive()
                if done || d == nil { break }
            }
            hungUp.withLock { $0 = ContinuousClock.now - start }
        }
        let llm = LLM(config: LLMConfig(apiKey: "test-key", baseURL: server.baseURL))
        var conv = Conversation()
        conv.appendUser("hi")
        let gotDelta = Mutex(false)
        let task = Task {
            try await llm.decide(conv) { e in if case .sayDelta = e { gotDelta.withLock { $0 = true } } }
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(gotDelta.withLock { $0 })
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        for _ in 0..<50 where hungUp.withLock({ $0 }) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let waited = try #require(hungUp.withLock { $0 }, "server never saw the hang-up")
        #expect(waited < .seconds(1))
    }
}
