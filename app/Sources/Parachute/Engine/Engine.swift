import CoreGraphics
import Foundation
import ParachuteCore
import ParachuteKit

/// Runs a session: what you say and what is on screen go to the model; the steps it answers with
/// run through the UI as they stream in, each checked; then the model sees what changed. The
/// concerns are split across `Engine+*.swift`.
@MainActor
final class Engine {
    weak var host: EngineHost?
    private(set) var config: EngineConfig
    var llm: LLM
    var conversation = Conversation()
    private(set) var displays: [DisplayInfo] = []
    var current: Task<Void, Never>?
    var nextBubble: UInt32 = 0
    var nextActionID: UInt64 = 0
    var lastAX: AXSnapshot?
    /// Screen images shown to the model by keyframe id (for `frame` coordinates and headers).
    var shown: [UInt64: CapturedFrame] = [:]
    /// The latest full frame shown per display: the default coordinate space.
    var lastFull: [DisplayID: CapturedFrame] = [:]
    /// The latest keyframe shown per display; later changes are sent relative to it.
    var lastShown: [DisplayID: UInt64] = [:]
    /// The display of the most recent screen image: what the model is looking at, and where
    /// coordinates without a `display` or `frame` belong.
    var currentDisplay: DisplayID?
    /// Keyframes uploaded in the background (keyframe id → file id) to providers with a Files API
    /// (DeepSeek), so a request references the screen by id instead of carrying it inline.
    var uploads: [UInt64: String] = [:]
    var inFlight: Set<UInt64> = []
    var sessionActive = false
    /// The accessibility map the model last saw in full or as changes, for diffs.
    var lastAXSent: AXSnapshot?
    var diffsSinceFull = 0
    var sayChain: Task<Void, Never>?
    /// A task is being worked on (between the user's words and the end of the run).
    var running = false
    /// The model just asked the user something: the next words are an answer, even a short one.
    var awaitingAnswer = false

    /// The task being worked on. It outlives a run: when the user interrupts (a question, "what
    /// are you doing?"), the next run answers and then picks the task up again.
    struct TaskState {
        var request: String
        var todo: [TodoItem] = []
        var actions = 0
        var doneRefusals = 0
        var open: [TodoItem] { todo.filter { !$0.done } }
        var inProgress: Bool { actions > 0 || !todo.isEmpty }
    }
    var task: TaskState?
    /// A task was started and isn't done (the user can say "continue").
    var hasOpenTask: Bool { task?.inProgress == true }

    var lastScroll: InstantCommands.LastScroll?
    /// The last step's expected outcome (a relevance target for the UI graph).
    var lastExpect: String?
    /// When the last batch ended, to log slow starts of the next request.
    var lastStepEnd: Double?
    /// Apps whose notes are already in the conversation.
    var notesSent: Set<String> = []
    /// Tool results of the turn being streamed: added once the turn itself is in the conversation.
    var deferred: [(callID: String, text: String, image: ScreenImage?)]?
    /// The other visible windows, one line, sent when they change: what else is on screen and could
    /// be switched to (from the window list; no accessibility calls).
    var lastOtherWindows = ""
    /// Frames (global points) of graph elements that appeared, changed or went away in the last
    /// update: screen changes inside them are already described in text.
    var graphChangeFrames: [CGRect] = []

    /// Generous: long tasks (organizing files, forms) take many turns. Stalls end a run sooner.
    static let maxTurns = 120
    static let maxDuration: Duration = .seconds(15 * 60)

    init(config: EngineConfig) {
        self.config = config
        llm = LLM(config: config.llm)
    }

    func setDisplays(_ displays: [DisplayInfo]) { self.displays = displays }

    /// A new provider, model or key (from onboarding or Settings).
    func updateConfig(_ config: EngineConfig) {
        self.config = config
        llm = LLM(config: config.llm)
    }

    // MARK: - Session

    func startSession() {
        host?.phaseChanged(.listening)
        conversation = newConversation()
        shown = [:]
        lastFull = [:]
        lastShown = [:]
        currentDisplay = nil
        uploads = [:]
        lastAXSent = nil
        task = nil
        notesSent = []
        lastOtherWindows = ""
        sessionActive = true
        guard config.ready else { return }
        let llm = llm
        Task.detached { try? await llm.warm() }
        // While the user is still talking, take and upload the first full frame.
        Task { [weak self] in
            if let f = await self?.host?.fullFrame(display: nil) { self?.upload(f) }
        }
    }

    /// A keyframe was recorded (only when the screen changed): when idle, upload it in the
    /// background so a decision can reference it by file id right away.
    func frameProduced(_ frame: CapturedFrame) {
        // Only while a task runs: browsing during a session shouldn't upload every change.
        if running, inFlight.isEmpty { upload(frame) }
    }

    func endSession() {
        current?.cancel()
        current = nil
        task = nil
        sessionActive = false
        host?.phaseChanged(.idle)
    }

    /// Something the user said (or a dev request): starts a run, replacing any run in progress.
    func userSaid(_ text: String) {
        current?.cancel()
        current = Task { [weak self] in await self?.run(text) }
    }

    func stop(_ reason: String) {
        current?.cancel()
        current = nil
        task = nil
        host?.log(reason)
        host?.phaseChanged(.listening)
    }

    // MARK: - Loop

    func run(_ text: String) async {
        guard let host else { return }
        awaitingAnswer = false
        running = true
        lastStepEnd = nil
        defer { running = false }
        if text == "__demo__" { await runDemo(host); return }
        guard config.ready else {
            await say("Choose a model and add its API key in Parachute’s Settings first.")
            host.phaseChanged(.listening)
            return
        }
        guard !ScreenLock.isLocked else {
            host.log("refused: screen is locked")
            host.phaseChanged(.listening)
            return
        }
        // "scroll down", "next tab", "press command t": no model needed.
        let focused = WindowList.current().first(where: \.focused)?.frame
        let scrollAt = focused.map { CGPoint(x: $0.midX, y: $0.midY) }
            ?? displays.first(where: \.isMain).map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) } ?? CGPoint(x: 700, y: 450)
        if let instant = InstantCommands.match(text, scrollAt: scrollAt, last: lastScroll) {
            await runInstant(instant, text: text, host: host)
            return
        }
        host.phaseChanged(.thinking)
        await host.overlay(.clear)
        var trace = RunTrace(text: text, model: config.llm.model, log: { host.log($0) })

        // What's on screen right now (or what changed since the model last looked).
        let axTask = Task { await RunTrace.timed { await host.axSnapshot() } }
        let (frames, frameMs) = await RunTrace.timed { await host.screenChanges(after: lastShown) }
        let (ax, axMs) = await axTask.value
        if let ax { appendAX(ax) }
        appendOtherWindows()
        let notes = await showScreen(frames)
        trace.perception(axMs: axMs, ax: ax, frameMs: frameMs, frames: frames, notes: notes)
        conversation.appendUser(text)
        if var t = task {
            // The user spoke while a task was under way (or after it was interrupted).
            if t.inProgress {
                conversation.appendNote("[core] Unfinished task: “\(t.request)”\(Self.openList(t)). Reply to the user if they asked something, then carry on with the task unless they changed or cancelled it.")
            }
            t.request = String((t.request + " / " + text).suffix(600))
            t.doneRefusals = 0
            task = t
        } else {
            task = TaskState(request: text)
        }

        var turns = 0
        var idleNudged = false
        var stillTurns = 0
        var lastSignature = "", repeats = 0
        /// Actions taken in this run (the task's count includes earlier, interrupted runs).
        var actedInRun = 0
        let started = ContinuousClock.now
        while !Task.isCancelled {
            if turns >= Self.maxTurns || ContinuousClock.now - started > Self.maxDuration {
                await say("I’ve been at this a while, so I paused. Say “continue” to keep going.")
                host.log("paused: turn or time budget reached")
                break
            }
            turns += 1
            host.phaseChanged(.thinking)
            if conversation.needsNewEpoch(), let f = await host.fullFrame(display: nil) {
                // Compact rather than forget: the model keeps the user's words and what it tried.
                conversation.compactEpoch(note: "[earlier screen images were dropped to keep this short; the current screen follows]",
                                          keyframeHeader: header(for: f, read: nil), keyframe: image(for: f))
                host.log("conversation compacted")
                notesSent = []
                if let t = task, t.inProgress {
                    conversation.appendNote("[core] Task in progress: “\(t.request)”\(Self.openList(t)). Done so far: \(t.todo.filter(\.done).map(\.text).joined(separator: "; ")).")
                }
                lastShown = [:]
                register(f)
                lastAXSent = nil
                upload(f)
            }
            // Each step runs as soon as its tool call is complete, while the model is still writing
            // the next ones. Results wait until the whole turn is in the conversation.
            let body = llm.requestBody(conversation, stream: true)
            trace.dump(body, turn: turns)
            let (incoming, feed) = AsyncStream.makeStream(of: ToolCall.self)
            // Off the main actor: a busy main thread must never hold the request back.
            if let gap = lastStepEnd.map({ HostClock.now() - $0 }), gap > 1.5 {
                host.log("slow start: \(Int(gap * 1000)) ms between the last step and this request")
            }
            let request = Task.detached { [llm, conversation] () async throws -> AssistantTurn in
                defer { feed.finish() }
                return try await llm.decide(conversation, onEvent: { event in
                    if case let .toolCall(call) = event { feed.yield(call) }
                })
            }
            deferred = []
            var followUp = false
            var finished = false
            var acted = 0
            var stopped = false
            var previous: Action?
            var ran: Set<String> = []

            func run(_ call: ToolCall) async {
                ran.insert(call.callID)
                // Several actions in one call: each runs like a call of its own, and their results
                // come back as one result for the call.
                if let parts = Tools.expandSteps(call) {
                    for part in parts where !stopped { await run(part) }
                    combine(call.callID, parts: parts.map(\.callID))
                    followUp = true
                    return
                }
                let step: Step
                do {
                    step = try Step(call)
                } catch {
                    record(call.callID, "error: \(error)")
                    followUp = true
                    stopped = true
                    return
                }
                // Let the previous action take effect before the next one in the batch.
                if case .act = step, let previous, let wait = Self.interStepWait(after: previous) {
                    let (_, ms) = await RunTrace.timed { await host.waitForSettle(timeout: wait) }
                    trace.action("(settle)", ms: ms, args: "")
                }
                let (outcome, ms) = await RunTrace.timed { await execute(step, verify: true) }
                trace.action(call.name, ms: ms, args: call.rawArgs)
                if case let .act(_, plan) = step {
                    previous = plan.action
                    acted += 1
                    task?.actions += 1
                }
                followUp = followUp || outcome.followUp
                finished = finished || outcome.finished
                if outcome.stop { stopped = true }
            }

            for await call in incoming {
                if Task.isCancelled { request.cancel(); deferred = nil; return }
                if !stopped { await run(call) }
            }
            let turn: AssistantTurn
            do {
                turn = try await request.value
            } catch {
                deferred = nil
                if Task.isCancelled { return }
                await say(Self.explain(error))
                host.log("model error: \(error)")
                break
            }
            // Providers that deliver a call only at the end of the stream: run what is left.
            for call in turn.toolCalls where !ran.contains(call.callID) && !stopped {
                if Task.isCancelled { deferred = nil; return }
                await run(call)
            }
            if let usage = turn.usage { conversation.observeUsage(usage) }
            conversation.appendAssistant(turn)
            trace.turn(turns, turn, requestBytes: body.count, images: conversation.imageCount)
            let results = deferred ?? []
            deferred = nil
            lastStepEnd = HostClock.now()
            for r in results { try? conversation.appendToolResult(callID: r.callID, text: r.text, image: r.image) }
            conversation.resolvePending(Conversation.notExecuted)
            if let unspoken = turn.unspokenContent { await say(unspoken) }
            if finished || Task.isCancelled { break }
            if !followUp {
                // A turn with nothing to do: an answer, a question, or the model stopping early. A
                // task under way isn't over until `done`: remind it once.
                // A short task (no real checklist) that has acted and now answers in words is done:
                // nudging it to call `done` only cost a turn.
                // Not a question written as plain text, and not an interrupted task answering a
                // side question: only words after acting in this very run.
                if let t = task, t.todo.count <= 3, actedInRun > 0, !awaitingAnswer,
                   let words = turn.unspokenContent, !words.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") {
                    host.log("done: answered after acting")
                    task = nil
                    break
                }
                guard let t = task, t.inProgress, !awaitingAnswer, !idleNudged else { break }
                idleNudged = true
                conversation.appendNote("[core] The task isn’t marked done\(Self.openList(t)). If it is complete, call done; otherwise continue with the next steps.")
                host.log("nudged: no action, task not done")
                continue
            }
            actedInRun += acted
            if acted > 0 { idleNudged = false }
            let signature = turn.toolCalls.map { $0.name + $0.rawArgs }.joined(separator: "|")
            repeats = signature == lastSignature && acted > 0 ? repeats + 1 : 0
            lastSignature = signature

            // Once the UI has reacted: what changed during the batch, as recorded.
            let (_, settleMs) = await RunTrace.timed { await host.waitForSettle(timeout: 1.2) }
            let ax2 = Task { await RunTrace.timed { await host.axSnapshot() } }
            let (f2, f2Ms) = await RunTrace.timed { await host.screenChanges(after: lastShown) }
            // The graph first: screen changes it already explains then need no image.
            let (axn, ax2Ms) = await ax2.value
            var axChanged = false
            if let axn { axChanged = appendAX(axn) }
            appendOtherWindows()
            let notes2 = await showScreen(f2)
            trace.look(settleMs: settleMs, axMs: ax2Ms, ax: axn, frameMs: f2Ms, frames: f2, notes: notes2)

            // Stalls: actions that change nothing, or the same actions again and again.
            if acted > 0 { stillTurns = f2.isEmpty && !axChanged ? stillTurns + 1 : 0 }
            if stillTurns == 3 || repeats == 2 {
                conversation.appendNote("[core] Your last actions changed nothing on screen\(repeats >= 2 ? " (the same actions three times)" : ""). Don’t repeat them: try another way (a menu, a keyboard shortcut, another control), or ask_user if you are blocked.")
                host.log("stall: told the model to change approach")
            }
            if stillTurns >= 6 || repeats >= 4 {
                await say("I’m stuck: nothing I try changes the screen. Tell me how you’d like to go on.")
                host.log("stall: gave up")
                break
            }
        }
        // A question answered without acting: nothing to resume.
        if let t = task, !t.inProgress, !awaitingAnswer { task = nil }
        trace.finish(turns: turns)
        host.phaseChanged(.listening)
    }

    /// Runs a request that needs no model, and notes it in the conversation for context.
    func runInstant(_ m: InstantCommands.Match, text: String, host: EngineHost) async {
        host.phaseChanged(.acting)
        await host.overlay(.clear)
        var details: [String] = []
        for action in m.actions {
            nextActionID += 1
            let request = ActionRequest(id: nextActionID, action: action, label: m.label)
            await host.overlay(.step(id: request.id, label: m.label, state: .running))
            let result = await host.perform(request)
            await host.overlay(.step(id: request.id, label: m.label, state: result.ok ? .done : .failed))
            details.append((result.ok ? "ok: " : "failed: ") + result.detail)
        }
        if let dy = m.scroll { lastScroll = InstantCommands.LastScroll(dy: dy, at: Date()) }
        conversation.appendUser(text)
        conversation.appendNote("[core] done without the model: \(m.label) (\(details.joined(separator: "; ")))")
        host.log("instant: \(m.label) · \(details.joined(separator: "; "))")
        host.phaseChanged(.listening)
    }

    // MARK: - Frames

    /// Appends the accessibility map — as changes against the last one the model saw when that is
    /// clearly smaller (ids are stable), with a full map at least every few updates.
    /// Sends the UI graph, as changes when that is shorter. Returns whether it changed.
    @discardableResult

    // MARK: - Speech bubbles

    /// Scripted session used to check the overlay without a model.
    func runDemo(_ host: EngineHost) async {
        host.phaseChanged(.thinking)
        await host.overlay(.clear)
        let plan = ["Opening Safari", "Going to apple.com", "Opening MacBook Pro"]
        for (i, label) in plan.enumerated() {
            await host.overlay(.step(id: UInt64(1000 + i), label: label, state: .running))
            host.phaseChanged(.acting)
            try? await Task.sleep(for: .milliseconds(1100))
            await host.overlay(.step(id: UInt64(1000 + i), label: label, state: .done))
        }
        host.phaseChanged(.listening)
        await say("Apple’s MacBook Pro page: new models with a brighter display and longer battery life.")
    }
}
