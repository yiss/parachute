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

- **Voice only.** On-device speech recognition; "stop", "wait" and "cancel" never leave the Mac.
- **Works through the UI.** Acts on visible controls like a person would. No scripts.
- **Fast.** Steps run as the model writes them, each checked before and after. About a second per turn.
- **Any model.** DeepSeek by default; any OpenAI-compatible provider or local endpoint.
- **Safe by default.** Never touches system password or permission prompts, never acts on a locked
  screen, and hands control back as soon as you move the mouse or type.
- **Small footprint.** 0% CPU on a still screen.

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

## Privacy

- The screen is captured only during a session, and frames stay in memory.
- Audio and screen checks stay on your Mac unless you choose cloud services for them.
- Your model provider receives your words, the focused window's controls as text, and crops of
  what changed on screen.
- Logs stay local in `~/Library/Logs/Parachute.log`.

## Documentation

- [Architecture](docs/architecture.md): how it works and the design decisions behind it
- [Development](docs/development.md): tests, dev hooks, tracing, benchmarks

## License

Apache-2.0. The on-device models have their own licenses: Cohere Transcribe 2 (Apache-2.0) and
Liquid AI d1-2B (LFM Open License v1.0).
