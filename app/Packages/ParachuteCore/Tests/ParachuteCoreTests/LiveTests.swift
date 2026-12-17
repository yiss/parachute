// Live tests against the real DeepSeek API. Skipped unless DEEPSEEK_API_KEY is set:
//
//     DEEPSEEK_API_KEY=… swift test --filter LiveTests
import CoreTestKit
import Foundation
import ParachuteKit
import Synchronization
import Testing
@testable import ParachuteCore

private let hasKey = LLMConfig.fromEnvironment() != nil

private func llm() -> LLM {
    LLM(config: LLMConfig.fromEnvironment()!)
}

private func ms(_ d: Duration?) -> String {
    d.map { "\(Int($0 / .milliseconds(1))) ms" } ?? "-"
}

private func report(_ name: String, _ t: AssistantTurn) {
    let u = t.usage ?? Usage()
    let calls = t.toolCalls.map { "\($0.name)(\($0.rawArgs))" }
    print("[\(name)] first_token=\(ms(t.timings.firstToken)) first_tool=\(ms(t.timings.firstToolCall)) total=\(ms(t.timings.total)) prompt=\(u.promptTokens) cached=\(u.promptCacheHitTokens) (\(Int(u.cacheHitRatio * 100))%) out=\(u.completionTokens) calls=\(calls) content=\(t.content.debugDescription)")
}

/// Decides and checks that `say` text streamed before the call completed.
private func decideLogged(_ b: LLM, _ conv: Conversation, options: DecideOptions = DecideOptions()) async throws -> AssistantTurn {
    let sayDeltas = Mutex(0)
    let turn = try await b.decide(conv, options: options) { e in
        if case .sayDelta = e { sayDeltas.withLock { $0 += 1 } }
    }
    if turn.toolCalls.contains(where: { $0.name == "say" }) {
        #expect(sayDeltas.withLock { $0 } > 0, "say text should stream")
    }
    return turn
}

private func screenOrReference(_ px: Int) -> (ScreenImage, String) {
    if let shot = TestKit.screenshot(maxPixels: px) { return (ScreenImage(jpeg: shot), "screenshot") }
    let refs = TestKit.referenceFrames()
    if let url = refs.first(where: { $0.lastPathComponent.hasPrefix("06-") }) ?? refs.first,
       let raw = try? Data(contentsOf: url), let img = TestKit.resizeJPEG(raw, maxPixels: px) {
        return (ScreenImage(jpeg: img), "reference frame (screen capture unavailable)")
    }
    return (ScreenImage(jpeg: TestKit.makeJPEG(width: px, height: px * 9 / 16)), "synthetic")
}

@Suite(.serialized, .enabled(if: hasKey, "set DEEPSEEK_API_KEY to run live tests"))
struct LiveTests {
    @Test func a_textOnlyNewTab() async throws {
        let b = llm()
        let w = try await b.warm()
        print("[a] warm \(ms(w.latency)) protocol=\(w.networkProtocol ?? "?")")
        var conv = Conversation()
        conv.appendNote("[session \(TestKit.nonce())]")
        conv.appendAX(TestKit.fakeSafariAX())
        conv.appendUser("open a new tab")
        let turn = try await decideLogged(b, conv)
        report("a text-only", turn)
        let ok = turn.steps.contains { r in
            guard case .act(_, let p)? = try? r.get() else { return false }
            switch p.action {
            case .press(let id): return id == "a10"
            case .key(let combo): return combo.lowercased().replacingOccurrences(of: " ", with: "").contains("cmd+t")
            default: return false
            }
        }
        #expect(ok, "expected press(a10) or key(cmd+t)")
    }

    @Test func b_visionSayFrontApp() async throws {
        let b = llm()
        try await b.warm()
        let (img, source) = screenOrReference(1280)
        print("[b] image source: \(source), \(img.width)x\(img.height)")
        var conv = Conversation()
        conv.appendNote("[session \(TestKit.nonce())]")
        conv.appendScreen(header: "[f1 +0.00s full display 1 \(img.width)x\(img.height)]", image: img)
        conv.appendUser("what app is in front? say it")
        // The model occasionally asks for a fresh `look` first; allow one retry.
        var turn = try await decideLogged(b, conv)
        report("b vision", turn)
        if !turn.toolCalls.contains(where: { $0.name == "say" }) {
            turn = try await decideLogged(b, conv)
            report("b vision retry", turn)
        }
        let say = try #require(turn.toolCalls.first { $0.name == "say" })
        print("[b] said: \(say.args["text"]?.stringValue ?? "")")
    }

    @Test func c_primingSixImages() async throws {
        let b = llm()
        try await b.warm()
        let frames = TestKit.sampleFrames(6)
        var conv = Conversation()
        conv.appendNote("[session \(TestKit.nonce())]")
        for (i, f) in frames.enumerated() {
            let kind = i == 0 ? "full" : "atlas A=(0,0)"
            conv.appendScreen(header: String(format: "[f%d +%.2fs %@ display 1 %dx%d]", i, Double(i) * 0.7, kind, f.width, f.height), image: f)
        }
        conv.appendAX(TestKit.fakeSafariAX())
        let start = ContinuousClock.now
        let pu = try await b.prime(conv)
        print("[c] prime: \(ms(ContinuousClock.now - start)) prompt=\(pu.promptTokens) cached=\(pu.promptCacheHitTokens) est=\(conv.estimatedTokens)")
        conv.appendUser("go back to the previous page")
        let turn = try await decideLogged(b, conv)
        report("c primed", turn)
        let u = try #require(turn.usage)
        #expect(Double(u.promptCacheHitTokens) > 0.8 * Double(u.promptTokens), "cache hit \(u.promptCacheHitTokens)/\(u.promptTokens)")
    }

    @Test func d_parallelToolCalls() async throws {
        let b = llm()
        try await b.warm()
        let session = TestKit.nonce()
        func run(_ user: String) async throws -> AssistantTurn {
            var conv = Conversation()
            conv.appendNote("[session \(session)]")
            conv.appendNote("[ax] Finder — \"Desktop\"\na1 Button \"Back\"\na2 Button \"Forward\"\na3 TextField \"Search\"")
            conv.appendUser(user)
            let streamed = Mutex(0)
            let turn = try await b.decide(conv) { e in if case .toolCall = e { streamed.withLock { $0 += 1 } } }
            #expect(streamed.withLock { $0 } == turn.toolCalls.count)
            return turn
        }
        // The model acts step by step: after launching an app it usually waits for the next
        // screenshot, so this often yields only `open_app` (recorded, not asserted).
        report("d open+type+return", try await run("open TextEdit, type hello, press return"))
        // Overlay + action in one turn is reliably parallel.
        let t = try await run("tell me you're on it, then open TextEdit")
        report("d say+open", t)
        let names = t.toolCalls.map(\.name)
        #expect(names.count >= 2 && names.contains("open_app"), "\(names)")
    }

    @Test(arguments: [Thinking.off, .low])
    func e_multiTurnRoundTrip(thinking: Thinking) async throws {
        let b = llm()
        try await b.warm()
        let opts = DecideOptions(thinking: thinking)
        var conv = Conversation()
        conv.appendNote("[session \(TestKit.nonce())]")
        conv.appendAX(TestKit.fakeSafariAX())
        conv.appendUser("open a new tab")
        let t1 = try await decideLogged(b, conv, options: opts)
        report("e \(thinking) turn1", t1)
        if thinking != .off { #expect(t1.reasoningContent != nil) }
        conv.appendAssistant(t1)
        for c in t1.toolCalls { try conv.appendToolResult(callID: c.callID, text: "ok") }
        conv.appendUser("now go to apple.com/mac")
        let t2 = try await decideLogged(b, conv, options: opts)
        report("e \(thinking) turn2", t2)
        #expect(!t2.toolCalls.isEmpty)
        #expect((t2.usage?.promptCacheHitTokens ?? 0) > 0)
    }

    @Test func f_uploadedImages() async throws {
        let b = llm()
        try await b.warm()
        let frames = TestKit.sampleFrames(2)
        var conv = Conversation()
        conv.appendNote("[session \(TestKit.nonce())]")
        var ids: [String] = []
        for (i, f) in frames.enumerated() {
            let start = ContinuousClock.now
            let id = try await b.uploadImage(f)
            print("[f] upload \(f.jpeg.count / 1024) KB: \(ms(ContinuousClock.now - start))")
            conv.appendScreen(header: "[f\(i) full display 1 \(f.width)x\(f.height)]", image: f.withFileID(id))
            ids.append(id)
        }
        _ = try await b.prime(conv)
        conv.appendUser("describe what is on the latest screen in one short sentence")
        var turn = try await decideLogged(b, conv)
        report("f file_id", turn)
        if !turn.toolCalls.contains(where: { $0.name == "say" }) {
            turn = try await decideLogged(b, conv)
            report("f file_id retry", turn)
        }
        #expect(turn.toolCalls.contains { $0.name == "say" })
        for id in ids { try await b.deleteFile(id) }
    }
}
