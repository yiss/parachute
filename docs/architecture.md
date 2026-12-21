# Architecture

Parachute is a Swift 6 macOS app. During a session it keeps a local view of the focused
window and the displays around it. For each command, the configured language model decides
which actions to take. The app checks each target, delivers input through macOS and reports
what changed. The same loop handles a single shortcut and a task that spans several apps.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="diagrams/overview-dark.svg">
  <img alt="Screen changes, the screen graph and checks feed the run loop. The configured model returns steps, the executor operates the UI, and the next observation captures the result." src="diagrams/overview.svg">
</picture>

The diagram shows the local speech and checks configuration. Speech recognition and screen
checks can each use a separate service. The agent provider can also be a local endpoint.

## Session and command lifetime

[`AppModel`](../app/Sources/Parachute/App/AppModel.swift) owns the session. Right Command
toggles it. Starting a session resets element IDs, caches and the task, starts the Accessibility
watcher and serializes capture startup behind any previous shutdown. The engine warms the model
connection. Capture and recognition can prepare observations before a command arrives.

`Engine.userSaid` starts a **run** for a completed utterance or a development request. A run
can make several model requests, called **turns**. One turn can contain several tool calls,
including a `steps` batch. A replacement command cancels the pending decision and waits for the
old run to finish cleanup, including releasing a drag. A session revision prevents results from
an earlier session or provider from being attached to the new one.

### Speech

- **Hands-free:** voice activity starts a screen refresh. Partial text updates the HUD. A local
  completeness check can start early and be reused for matching final text. Resuming speech
  invalidates it. The app can hold a fragment for the next utterance or ignore brief small talk.
- **Hold to command:** hold right Option during a session. Pauses stay inside the command.
  With local recognition, 32 ms of quiet can start a draft transcription. New speech invalidates
  the draft. Release submits the final utterance; another key, a click, an overlong hold or
  session end discards it. Remote recognition does not use speculative transcription.
- **Stop:** short stop and cancellation phrases are handled locally. Double Escape ends the
  session. While the agent is thinking or acting, the input monitor also watches for user
  keyboard, pointer and scroll events. The executor tags its own events, including AppKit keys
  WebKit may send back through the local event monitor.

## Screen graph

The app updates two kinds of state on separate schedules. `VisionHub` processes each complete
ScreenCaptureKit frame. `UIWatcher` and visual changes schedule a refresh of the focused window's
Accessibility (AX) tree. The engine joins them when it needs an observation.

| Source | Stored state | When it becomes stale |
|---|---|---|
| `AXSnapshotter` | Session-local `a` IDs, live AX references, window identity, tree, labels, values and ranges | Focus or AX generation changes, an action runs, or the window's pixels change after prefetch |
| `VisionEngine` | Per-display frame, 32 × 32 pixel tile revisions, keyframes and changed regions | A new capture epoch or display geometry invalidates the prior tile coordinates |
| `ScreenTextScanner` | OCR lines, labels for unnamed AX controls and visual `v` IDs | The window changes or a tile overlapping a target changes |
| `Perceiver` | Keyframe-specific dialog, loading, error and optional expectation readings | Each result belongs to its own frame and expectation; missing results remain unknown |

**Pixel freshness.** A [`TileSnapshot`](../app/Packages/ParachuteVision/Sources/ParachuteVision/TileSnapshot.swift)
records raw revisions independently of the keyframes selected for the model. Even a change
suppressed from the image stream can invalidate an OCR target. The scanner translates global
points into display pixels, including displays with negative origins. It reuses unchanged lines
and reads small edits in groups of up to four. New text, changed AX coverage or ambiguous edits
trigger a new scan of the uncovered regions. `locate` can add a visual target using local d1;
the app checks the region again after inference.

**What the model sees.** `Frontier` ranks the focused tree against the request and outstanding
steps. Large groups can collapse to counts. `GraphView` compares the selected nodes with the
last view sent to the model. It reports changed IDs, nearby labels for repeated controls,
numeric rows and movement. A window or page change requires a fresh map. The engine can append
other window titles and recent events, including a dialog that has already disappeared.

**Image delivery.** An image-capable model can receive a full keyframe or a composite of changed
regions. The engine can omit an image when the graph explains the damage. After a sequence of
key presses it can replace several ordinary deltas with a single current frame. Each region
retains its mapping to the source display. The text-only path uses the graph, events and
available check results. Long conversations periodically compact around the current task,
outstanding steps and a new observation.

## A turn

[`Engine.run`](../app/Sources/Parachute/Engine/Engine.swift) coordinates the following stages:

1. **Observe.** Obtain the AX snapshot and screen changes concurrently. Append the graph first
   so the engine can decide which images add information. Include any available check results.
2. **Decide.** Serialize the conversation once and start the streaming request off the main
   actor. A complete tool call can execute while the provider generates later calls. Call IDs
   prevent a call from executing again when the final response arrives.
3. **Validate.** Decode a complete `steps` call and preflight its items before the first input.
   A malformed or rejected batch gets a correction opportunity. Repeated rejection pauses the
   run. Before dispatch, check that IDs belong to the current graph, that visual regions are
   fresh and that image coordinates fall inside a known source region.
4. **Act.** `AppModel` checks screen lock, protected UI, focus and target availability.
   `Executor` uses native AX actions when available and otherwise uses pointer and keyboard
   events. An ambiguous native write stops the action to avoid applying it twice. Long key
   sequences, text entry and drags check for cancellation during execution. A model-supplied
   `until` can end a repeated key sequence when the requested text appears.
5. **Observe the result.** Settling uses the action type, target-region changes, AX quiet and
   page loading, with bounded waits. A new structural event or available error reading can
   interrupt a batch. An explicit `expect` requires a matching post-action reading. A negative
   or unavailable result stops the batch and returns control to the model.

For example, suppose the model chooses the second **Show Grid** checkbox and the window
switches while the request is in flight. The process ID may be unchanged. The stored AX window
reference allows the app to reject the click and report the new state for another decision.

`ActionFeedback` reports ineffective batches and pauses after repeated writes or sustained
lack of progress. Navigation may repeat while the observed screen changes. `done` records
model-reported completion. Only a task-specific check can mark the outcome independently
verified. A visual change alone is insufficient. The ordinary loop also has limits of 120 turns
and 15 minutes, checked between turns.

## Data and model boundaries

| Service | Input | Responsibility |
|---|---|---|
| Agent provider | Request, task history, projected UI graph, events and supported images | Chooses actions, asks questions and reports completion |
| Speech backend | Microphone audio | Transcribes speech locally or with the configured remote service |
| Checks backend | Selected transcript text or keyframe images and check questions | Estimates completeness and UI state; can be local, remote or off |

Local d1 runs as a Python service on `127.0.0.1:9931` by default. Its queue gives pending speech
work priority over images. `Perceiver` prioritizes frames with an outstanding expectation.
A running inference finishes before queued work starts.

Ordinary sessions keep captured pixels in memory. Depending on settings, a provider may receive
full displays, crops, visible text and window titles. Providers with file support can receive
an uploaded frame once and refer to it by ID on later turns. Ordinary timing logs omit the
request, tool arguments and answer. Development tools can save complete request bodies,
images and detailed actions. Treat those artifacts as sensitive.

Fireworks uses the [Nexus chat-completions endpoint](https://docs.fireworks.ai/nexus/apis-and-sdks).
`auto` delegates model choice to the router. A pinned model ID fixes the requested route.
The streaming client records the model reported by the service and reads both DeepSeek's
cache counters and OpenAI-style `prompt_tokens_details.cached_tokens`. Batched tools declare
their nested argument fields so constrained decoders can emit complete actions.

## Modules

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="diagrams/modules-dark.svg">
  <img alt="Parachute.app uses Core, Vision, Voice and D1 with shared Kit types. D1 connects to the local checks service." src="diagrams/modules.svg">
</picture>

| Module | Owns |
|---|---|
| `ParachuteKit` | Actions, graph nodes, window identity, overlay commands, monotonic host clock |
| `ParachuteCore` | Prompt, graph projection, tool validation, conversation, streaming client and visual task evidence |
| `ParachuteVision` | Tile revisions, change detection, keyframe selection, settling and optional clip recording |
| `ParachuteVoice` | Audio, voice activity, speech recognition and manual endpoints |
| `ParachuteD1` and `sidecars/d1` | Checks protocol, client and local inference service |
| `app/Sources/Parachute` | Session, engine, sensors, executor, input monitors, HUD, settings and development modes |

## Timing

`CommandTiming` measures from text submission or estimated speech end. It records transcription,
first tool, dispatch, reaction, verification and completion separately. Streaming overlaps work,
so adding stage durations can overstate elapsed time. See [Development](development.md#diagnostics)
for the log location and how to interpret the timing fields.
