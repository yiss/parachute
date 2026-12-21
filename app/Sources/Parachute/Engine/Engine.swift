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
    var sessionRevision: UInt64 = 0
    private var pendingDecision: Task<AssistantTurn, Error>?
    var sessionActive = false
    /// The accessibility map the model last saw in full or as changes, for diffs.
    var lastAXSent: GraphView?
    var lastGrid: NumericGrid?
    var lastObservation = 0.0
    var diffsSinceFull = 0
    var sayChain: Task<Void, Never>?
    /// A task is being worked on (between the user's words and the end of the run).
    var running = false
    private var needsModelImages = false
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

    func setDisplays(_ displays: [DisplayInfo]) {
        guard self.displays != displays else { return }
        self.displays = displays
        if sessionActive, host?.scopedRun == nil {
            stop("Display arrangement changed")
            shown.removeAll(); lastFull.removeAll(); lastShown.removeAll(); currentDisplay = nil
            clearGraph()
        }
    }

    /// A new provider, model or key (from onboarding or Settings).
    func updateConfig(_ config: EngineConfig) {
        let wasActive = sessionActive
        if wasActive { endSession() }
        self.config = config
        llm = LLM(config: config.llm)
        if wasActive { startSession() }
    }

    // MARK: - Session

    func startSession() {
        sessionRevision &+= 1
        inFlight.removeAll()
        host?.phaseChanged(.listening)
        conversation = newConversation()
        shown = [:]
        lastFull = [:]
        lastShown = [:]
        currentDisplay = nil
        uploads = [:]
        lastAXSent = nil
        lastGrid = nil
        lastAX = nil
        lastObservation = HostClock.now()
        lastExpect = nil
        diffsSinceFull = 0
        graphChangeFrames = []
        task = nil
        notesSent = []
        lastOtherWindows = ""
        awaitingAnswer = false
        sessionActive = true
        guard config.ready else { return }
        let llm = llm
        Task.detached { try? await llm.warm() }
        // Prefetch perception locally. Upload screen content only for an actual request.
    }

    /// Pre-upload full frames for the current task. Deltas wait for the graph coverage check.
    func frameProduced(_ frame: CapturedFrame) {
        // Only while a task runs: browsing during a session shouldn't upload every change.
        if running, needsModelImages, frame.full, frame.reason != "heartbeat", inFlight.isEmpty,
           frame.display == currentDisplay { upload(frame) }
    }

    func endSession() {
        cancelRun()
        sessionRevision &+= 1
        uploads.removeAll(); inFlight.removeAll()
        task = nil
        sessionActive = false
        shown = [:]; lastFull = [:]; lastShown = [:]; lastAXSent = nil; lastAX = nil
        lastGrid = nil
        conversation = newConversation()
        host?.phaseChanged(.idle)
    }

    /// Something the user said (or a dev request): starts a run, replacing any run in progress.
    func userSaid(_ text: String, timing: CommandTiming = CommandTiming()) {
        guard sessionActive else { return }
        let previous = current
        cancelRun()
        current = Task { [weak self] in
            // The old run may still be unwinding a drag or a suspended host call. Keep
            // its cleanup and deferred tool results out of the next command.
            await previous?.value
            await CommandTiming.$current.withValue(timing) {
                defer { self?.host?.log(timing.summary()) }
                guard !Task.isCancelled else { return }
                await self?.run(text)
            }
        }
    }

    private func cancelRun() {
        current?.cancel()
        pendingDecision?.cancel()
        pendingDecision = nil
        sayChain?.cancel()
        sayChain = nil
        needsModelImages = false
    }

    func stop(_ reason: String) {
        cancelRun()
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
        needsModelImages = false
        defer { running = false; needsModelImages = false; deferred = nil; pendingDecision = nil }
        if text == "__demo__" { await runDemo(host); return }
        guard !ScreenLock.isLocked else {
            host.log("refused: screen is locked")
            host.phaseChanged(.listening)
            return
        }
        guard !Task.isCancelled else { return }
        guard config.ready else {
            await say("Choose a model and add its API key in Parachute’s Settings first.")
            host.phaseChanged(.listening)
            return
        }
        let scope = host.scopedRun
        guard scope != nil || ProtectedUI.desktopAvailable else {
            host.log("refused: desktop unavailable")
            host.phaseChanged(.listening)
            return
        }
        needsModelImages = scope == nil
        host.phaseChanged(.thinking)
        await host.overlay(.clear)
        var trace = RunTrace(text: text, model: config.llm.model, includeContent: scope != nil, log: { host.log($0) })
        lastExpect = nil

        // What's on screen right now (or what changed since the model last looked).
        if let scope {
            guard let initial = await scope.observe(), !Task.isCancelled else { host.log("scope: no initial observation"); return }
            conversation = Conversation(systemPrompt: scope.instructions, toolsJSON: scope.toolsJSON)
            initial.append(to: &conversation)
        } else {
            let axTask = Task { await RunTrace.timed { await host.axSnapshot() } }
            let (frames, frameMs) = await RunTrace.timed { await host.screenChanges(after: lastShown) }
            let (ax, axMs) = await axTask.value
            guard !Task.isCancelled else { return }
            if let ax { appendAX(ax, request: text) } else { clearGraph() }
            appendOtherWindows()
            let notes = await showScreen(frames)
            guard !Task.isCancelled else { return }
            trace.perception(axMs: axMs, ax: ax, frameMs: frameMs, frames: frames, notes: notes)
        }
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
        conversation.appendUser(text)

        var turns = 0
        var idleNudged = false
        var invalidBatches = 0
        var feedback = ActionFeedback()
        /// Actions taken in this run (the task's count includes earlier, interrupted runs).
        var actedInRun = 0
        var answered = false
        let started = ContinuousClock.now
        while !Task.isCancelled {
            if let trial = host.desktopTrial, !trial.focused || turns >= trial.limit || trial.interrupted { break }
            if let scope, turns >= scope.maxTurns || scope.expired || scope.cancelled { host.log("scope: budget reached or cancelled"); break }
            if turns >= Self.maxTurns || ContinuousClock.now - started > Self.maxDuration {
                await say("I’ve been at this a while, so I paused. Say “continue” to keep going.")
                host.log("paused: turn or time budget reached")
                break
            }
            turns += 1
            host.phaseChanged(.thinking)
            if scope == nil, conversation.needsNewEpoch() {
                let fresh = config.llm.supportsImages ? await host.fullFrame(display: nil) : nil
                guard !Task.isCancelled else { return }
                // Compact rather than forget: the model keeps the user's words and what it tried.
                conversation.compactEpoch(note: "[history shortened; current UI follows]",
                                          keyframeHeader: fresh.map { header(for: $0, read: nil) } ?? "",
                                          keyframe: fresh.map { image(for: $0) })
                host.log("conversation compacted")
                notesSent = []
                if let t = task {
                    conversation.appendNote("[core] Task in progress: “\(t.request)”\(Self.openList(t)). Done so far: \(t.todo.filter(\.done).map(\.text).joined(separator: "; ")).")
                }
                lastShown = [:]; lastFull = [:]; shown = [:]
                if let f = fresh { register(f); upload(f) }
                lastAXSent = nil
                let freshAX = await host.axSnapshot()
                guard !Task.isCancelled else { return }
                if let freshAX { appendAX(freshAX) } else { clearGraph() }
            }
            // Each step runs as soon as its tool call is complete, while the model is still writing
            // the next ones. Results wait until the whole turn is in the conversation.
            guard !Task.isCancelled, scope != nil || ProtectedUI.desktopAvailable else { break }
            let serializationStart = HostClock.now()
            let body = llm.requestBody(conversation, stream: true)
            let serializationMs = (HostClock.now() - serializationStart) * 1000
            trace.dump(body, turn: turns)
            let (incoming, feed) = AsyncStream.makeStream(of: ToolCall.self)
            // Off the main actor: a busy main thread must never hold the request back.
            if let gap = lastStepEnd.map({ HostClock.now() - $0 }), gap > 1.5 {
                host.log("slow start: \(Int(gap * 1000)) ms between the last step and this request")
            }
            let request = Task.detached { [llm, conversation] () async throws -> AssistantTurn in
                defer { feed.finish() }
                return try await llm.decide(conversation, preparedBody: body, onEvent: { event in
                    if case let .toolCall(call) = event { feed.yield(call) }
                })
            }
            pendingDecision = request
            host.desktopTrial?.decisionBegan()
            deferred = []
            var followUp = false
            var finished = false
            var acted = 0
            var actions: [Action] = []
            var stopped = false
            var rejectedBatch: String?
            var previous: Action?
            var ran: Set<String> = []

            func run(_ call: ToolCall) async {
                guard !Task.isCancelled else { stopped = true; return }
                if CommandTiming.current?.planned == nil { CommandTiming.current?.planned = HostClock.now() }
                guard ran.insert(call.callID).inserted else {
                    stopped = true; followUp = true
                    host.log("stopped: repeated tool call ID")
                    return
                }
                if let scope, !scope.accepts(call.name, actions: acted) || scope.expired || scope.cancelled {
                    record(call.callID, "This call is outside the allowed actions for this observation.")
                    stopped = true; followUp = true
                    return
                }
                // Several actions in one call: each runs like a call of its own, and their results
                // come back as one result for the call.
                if let parts = Tools.expandSteps(call) {
                    let issue = Tools.batchIssue(parts) { plan in
                        scope == nil ? self.inputIssue(plan) : nil
                    } ?? scope?.batchIssue(parts)
                    if let reason = issue {
                        record(call.callID, "Batch rejected before any input. " + reason)
                        host.log(scope == nil ? "batch rejected before dispatch" : "scope: rejected batch: " + reason)
                        rejectedBatch = reason; followUp = true; stopped = true
                        return
                    }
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
                if scope == nil, case .act = step, let previous, let wait = Self.interStepWait(after: previous) {
                    let (_, ms) = await RunTrace.timed { await host.waitForSettle(timeout: wait) }
                    trace.action("(settle)", ms: ms, args: "")
                }
                guard !Task.isCancelled else { stopped = true; return }
                scope?.willExecute(call)
                let (outcome, ms) = await RunTrace.timed { await execute(step, verify: scope == nil) }
                guard !Task.isCancelled else { stopped = true; return }
                trace.action(call.name, ms: ms, args: call.rawArgs)
                if case let .act(_, plan) = step {
                    previous = plan.action
                    actions.append(plan.action)
                    acted += 1
                    task?.actions += 1
                }
                followUp = followUp || outcome.followUp
                finished = finished || outcome.finished
                if outcome.stop || outcome.finished { stopped = true }
            }

            for await call in incoming {
                if Task.isCancelled { request.cancel(); deferred = nil; return }
                if !stopped { await run(call) }
            }
            let turn: AssistantTurn
            do {
                turn = try await request.value
                pendingDecision = nil
                guard !Task.isCancelled else { return }
            } catch {
                deferred = nil
                if Task.isCancelled { return }
                host.desktopTrial?.providerFailed = true
                if host.desktopTrial == nil { await say(Self.explain(error)) }
                host.log("model error: \(Self.explain(error))")
                break
            }
            // Providers that deliver a call only at the end of the stream: run what is left.
            for call in turn.toolCalls where !ran.contains(call.callID) && !stopped {
                if Task.isCancelled { deferred = nil; return }
                await run(call)
            }
            guard !Task.isCancelled else { return }
            scope?.recordTurn(turn)
            if let usage = turn.usage { conversation.observeUsage(usage) }
            if acted == 0, !finished, turn.onlyInvalidBatches || rejectedBatch != nil {
                deferred = nil
                trace.turn(turns, turn, requestBytes: body.count, images: conversation.imageCount, serializationMs: serializationMs)
                invalidBatches += 1
                host.log("invalid steps: no action dispatched, finish=\(turn.finishReason ?? "unknown")")
                if invalidBatches >= 2 {
                    host.log("paused: two consecutive rejected batches")
                    if scope == nil { await say("I couldn’t read the next steps, so I paused.") }
                    break
                }
                if let rejectedBatch, scope != nil {
                    // The rejected geometry was never drawn. Conditioning on the whole failed
                    // plan led to verbatim repeats even after the model was given the bounds.
                    conversation.appendNote("[input check] No inputs ran. \(rejectedBatch) The last screenshot is current. Make a new, simpler plan. Use fewer than 22 actions total, and allow a generous margin at every edge.")
                } else if let rejectedBatch {
                    conversation.appendNote("[input check] No actions ran. \(rejectedBatch) Correct the batch or ask_user. Do not repeat the rejected plan.")
                } else {
                    conversation.appendNote("The steps batch was empty or incomplete. No actions ran. Return a shorter complete steps call with at most four actions. Do not repeat an action within it.")
                }
                continue
            }
            invalidBatches = 0
            conversation.appendAssistant(turn)
            trace.turn(turns, turn, requestBytes: body.count, images: conversation.imageCount, serializationMs: serializationMs)
            let results = deferred ?? []
            deferred = nil
            lastStepEnd = HostClock.now()
            for r in results { try? conversation.appendToolResult(callID: r.callID, text: r.text, image: r.image) }
            conversation.resolvePending(Conversation.notExecuted)
            if scope != nil, turn.toolCalls.isEmpty {
                guard !idleNudged else { host.log("scope: no tool call"); break }
                conversation.appendNote("No actions executed. Respond with the available tools only.")
                idleNudged = true
                continue
            }
            if scope == nil, let unspoken = turn.unspokenContent {
                await say(unspoken)
                answered = true
            } else if finished, !Task.isCancelled, actedInRun + acted == 0, !answered,
                      let answer = turn.answerInSummary(for: text) {
                await say(answer)
            }
            if turn.toolCalls.contains(where: { $0.name == "say" }) { answered = true }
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

            // Once the UI has reacted: what changed during the batch, as recorded.
            if let scope {
                guard let update = await scope.observe(), !Task.isCancelled else { host.log("scope: no stable observation"); break }
                update.append(to: &conversation)
                if scope.verified != nil { CommandTiming.current?.confirm(); task = nil; break }
                if scope.over { host.log("scope: reached terminal state"); break }
                if let note = feedback.observe(actions: actions, changed: update.changed, observed: true) { conversation.appendNote(note) }
                if feedback.shouldPause { host.log("scope: stalled"); break }
                continue
            }
            let (_, settleMs) = await RunTrace.timed {
                if acted > 0 { await host.waitForSettle(timeout: Self.batchSettle(after: previous)) }
            }
            let ax2 = Task { await RunTrace.timed { await host.axSnapshot() } }
            let (f2, f2Ms) = await RunTrace.timed { await host.screenChanges(after: lastShown) }
            // The graph first: screen changes it already explains then need no image.
            let (axn, ax2Ms) = await ax2.value
            guard !Task.isCancelled else { return }
            let hadGraph = lastAXSent != nil
            var axChanged = false
            if let axn { axChanged = appendAX(axn) } else { clearGraph() }
            appendOtherWindows()
            let notes2 = await showScreen(f2, after: previous)
            guard !Task.isCancelled else { return }
            if let t = task, !t.open.isEmpty || turns.isMultiple(of: 4) || stopped {
                conversation.appendNote(Prompt.nextDecision(request: t.request, outstanding: t.open.map(\.text)))
            }
            trace.look(settleMs: settleMs, axMs: ax2Ms, ax: axn, frameMs: f2Ms, frames: f2, notes: notes2)

            // A batch can be productive many times. Repetition alone says nothing about progress.
            let change = axChanged || !f2.isEmpty
            let observed = (hadGraph && axn != nil) || !lastShown.isEmpty
            if let note = feedback.observe(actions: actions, changed: change, observed: observed) {
                conversation.appendNote(note)
            }
            if feedback.shouldPause {
                await say("I can’t confirm any progress, so I paused.")
                host.log("stall: gave up")
                break
            }
        }
        guard !Task.isCancelled else { return }
        // A question answered without acting: nothing to resume.
        if let t = task, !t.inProgress, !awaitingAnswer { task = nil }
        trace.finish(turns: turns)
        host.phaseChanged(.listening)
    }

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
