# Architecture

Parachute is a native macOS app (Swift 6) plus a small local service that runs the d1-2B vision
model. It perceives the screen on the Mac, asks a cloud model what to do, and acts through the UI.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="diagrams/overview-dark.svg">
  <img alt="Perceive, decide, act: screen changes, the screen graph and on-device checks feed the run loop, which asks the model and runs its steps through the executor." src="diagrams/overview.svg">
</picture>

## Components

| Component | Role |
|---|---|
| Voice | Voice activity detection and speech recognition on device; a filter that holds half sentences and handles "stop" locally. |
| Change map | Compares screen tiles against what the model last saw and keeps only the regions that changed. |
| Screen graph | The focused window's accessibility tree, plus text read from the screen where the tree has gaps. Stable ids. |
| Checks | d1-2B on device: is a dialog open, is the page loading, is there an error, did the step work. ~0.4 s. |
| Run loop | Builds each request, streams the model's tool calls and runs them as they arrive. |
| Executor | Accessibility actions first, real pointer and keyboard events otherwise. |
| HUD | Shows what you said, the current action and answers. |

## A turn

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="diagrams/turn-dark.svg">
  <img alt="One turn: perceive, ask the model, then for each step check the target, act, settle and verify." src="diagrams/turn.svg">
</picture>

The model receives the graph (or its changes) and the changed screen regions, and answers with tool
calls. Each step runs as soon as its call is complete:

1. **Check** the target still exists and is enabled.
2. **Act** through the UI.
3. **Settle**: wait until the screen and the accessibility tree are still and no page is loading.
4. **Verify**: a new dialog, an error or an unmet `expect` stops the batch, and the model sees why.

A task ends when the model calls `done` or asks you something.

## Screen graph

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="diagrams/screen-graph-dark.svg">
  <img alt="The accessibility tree, screen text, locate and other windows feed one graph; the task plan selects what the model sees; the executor checks each id before acting." src="diagrams/screen-graph.svg">
</picture>

- **`a` ids:** accessibility elements, with roles, labels, values and ranges.
- **`v` ids:** text recognised on screen where the tree has gaps (Electron apps, canvases, unlabelled
  buttons), and icons found on request with d1.
- **Frontier:** in large windows the model sees what the current step needs in full and the rest as
  counts. Changes the graph already explains are sent as text instead of images.

## Design decisions

- **Native Swift on Apple frameworks.** Every hot path (capture, encoding, accessibility, input) is
  an Apple API, so there is no second language or FFI.
- **Perception local, decisions in the cloud.** Cheap yes/no questions about the screen are answered
  on device in ~0.4 s; only decisions go to the model.
- **Changes, not video.** The model gets the regions that changed, packed into one image, instead
  of full frames.
- **One graph for accessibility and pixels.** Accessibility is precise where it exists; screen text
  fills the gaps; the accessibility tree wins where both exist.
- **Act through the UI only.** No scripts or hand-built URLs: the model works the way a person
  would, and you can follow along.
- **Stream and verify each step.** Steps run while the model is still writing; every step is
  checked, so a batch never continues on the wrong screen.
- **Wait on events, not timers.** Settling is detected from the screen, the accessibility tree and
  page loading, typically in 50 to 400 ms.
- **Append-only conversation.** Messages are never rewritten, so the provider's prompt cache serves
  80 to 93% of input tokens.
- **Safety in the app, not the prompt.** Locked screens, system prompts and stale targets are refused
  by the app before any action runs.

## Modules

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="diagrams/modules-dark.svg">
  <img alt="Parachute.app uses ParachuteCore, ParachuteVision, ParachuteVoice and ParachuteD1, which share ParachuteKit; ParachuteD1 talks HTTP to the local d1 service." src="diagrams/modules.svg">
</picture>

| Module | Owns |
|---|---|
| `ParachuteKit` | Shared types: actions, UI graph nodes, overlay commands. |
| `ParachuteCore` | Prompt, tool schema, graph rendering, conversation, streaming LLM client. |
| `ParachuteVision` | Change map, settling, keyframes. |
| `ParachuteVoice` | Audio, voice activity, speech recognition. |
| `ParachuteD1` | Client for the d1 service. |
| `app/Sources/Parachute` | The app: run loop (`Engine`), sensors, executor, HUD, settings. |
| `sidecars/d1` | The d1 service: Python, mlx-vlm, on `127.0.0.1:9931`. |

## Performance

Measured on an M3 Pro:

| | |
|---|---|
| Model turn (DeepSeek V4.1 Flash) | ~1 s |
| Wait after a step | 50 to 400 ms |
| Change map per frame | < 1 ms |
| CPU on a still screen | 0% |
| Cost per task (DeepSeek) | $0.0005 to $0.004 |

## Limitations

- Not a video model: fast visual tasks (games, drawing) are out of reach.
- Icon-only interfaces rely on `locate`, which takes about a second.
- No notarized build yet.
