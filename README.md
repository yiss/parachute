<img alt="Parachute: use your computer at the speed of words." src="docs/media/cover.png">

# Parachute

A voice-controlled computer-use agent for macOS. Tap the right ⌘ key, say what you want, and
Parachute does it through your apps' own interface: it clicks, types, sets values, scrolls and
drags. Speech recognition and screen checks run on your Mac; decisions come from a model you choose.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/overview-dark.svg">
  <img alt="Perceive, decide, act: screen changes, the screen graph and on-device checks feed the run loop, which asks the model and runs its steps through the executor." src="docs/diagrams/overview.svg">
</picture>

**Status:** early (0.1). No signed download yet; build and run it locally.

## Demo

[![Parachute finds a pancake recipe on YouTube and adds its ingredients to an Instacart cart](docs/media/demo-poster.jpg)](docs/media/demo.mp4)

Finding a pancake recipe on YouTube and adding its ingredients to an Instacart cart. Real recording
at 4× with DeepSeek-V4.1-Flash-1214; the request was sent as text.

## Features

- **Voice control.** Use hands-free listening or hold right Option. Parachute handles short
  stop commands locally once they are transcribed.
- **Works through the UI.** Acts on visible controls like a person would. No scripts.
- **Streaming actions.** Parachute checks each batch before starting it and can execute a
  complete tool call while the model generates the next one. Latency varies by provider and task.
- **Model choice.** DeepSeek by default, [Fireworks Nexus](https://docs.fireworks.ai/nexus),
  or another OpenAI-compatible provider or local endpoint.
- **User control.** Lock and protected-window checks can stop input. Moving the mouse or typing
  during a command interrupts Parachute. Keep sensitive actions under supervision.

## Requirements

- Apple silicon, macOS 26 or later
- Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- An API key for a model provider
- Optional, for the on-device models: [uv](https://github.com/astral-sh/uv) and about 3 GB of disk

## Build and run

```sh
git clone https://github.com/yiss/parachute.git && cd parachute
scripts/stage-models.sh          # optional: bundle the on-device models (2.8 GB)
cd app && xcodegen generate
xcodebuild -project Parachute.xcodeproj -scheme Parachute -configuration Release \
  -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Release/Parachute.app
```

Without staged models the app is about 10 MB and offers them as downloads, or uses cloud services.

**Signing.** Builds are signed to run locally (ad-hoc), so macOS asks again for Accessibility,
Screen Recording and keychain access after each rebuild. To avoid that, copy
`app/Config/Signing.local.xcconfig.example` to `Signing.local.xcconfig` and set your team ID (a free
Personal Team works).

## Usage

1. On first launch, grant Accessibility, Screen Recording and Microphone, then pick a model and
   paste its API key (stored in your keychain).
2. Tap the right ⌘ key and speak: "Compute 128 times 37 in Calculator", "Send Maya a message on
   Teams saying I'm running late".
3. Stop with "stop", Esc twice, the stop button, or by moving the mouse.

To control when a command ends, enable **Hold right Option to speak** in **Settings → General →
Shortcuts**. Tap right ⌘ to start a session, hold right ⌥ while speaking, then release it to submit.
Another key or a mouse click during the hold discards the recording.

Your configured model chooses the actions, including shortcuts and repeated keys. Parachute
tracks changes on your Mac, checks targets and reports what happened after each batch.

## Privacy

- During normal sessions, Parachute processes captured screens in memory. Development tools
  can save screenshots locally.
- Audio and screen checks stay on your Mac unless you choose cloud services for them.
- Your model provider can receive your words, visible controls, window titles, recognized text,
  and, for image-capable models, full screenshots or crops. Close unrelated sensitive content first.
- Local diagnostics are in `~/Library/Logs/Parachute.log`. Ordinary command timing logs omit the
  request, tool arguments and answer. Explicit request traces can include them.

## Documentation

- [Architecture](docs/architecture.md): how it works and the design decisions behind it
- [Development](docs/development.md): building, testing and debugging the app

## License

Apache-2.0. The on-device models have their own licenses: Cohere Transcribe 2 (Apache-2.0) and
Liquid AI d1-2B (LFM Open License v1.0).
