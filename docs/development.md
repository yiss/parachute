# Development

Follow the [build instructions](../README.md#build-and-run) to generate the Xcode project and
run Parachute. Edit `app/project.yml` when changing targets or dependencies, then run
`xcodegen generate` from `app/`. The generated project is ignored by Git.

## Tests

Each package under `app/Packages` builds and tests independently. From the repository root:

```sh
swift test --package-path app/Packages/ParachuteCore
swift test --package-path app/Packages/ParachuteKit
swift test --package-path app/Packages/ParachuteVision
swift test --package-path app/Packages/ParachuteVoice
swift test --package-path app/Packages/ParachuteD1
```

Core's live tests require `DEEPSEEK_API_KEY` and can incur provider charges. D1's live tests
require `D1_LIVE=1` and a running d1 service.

## Dev hooks

Launch with `PARACHUTE_DEV=1` to enable distributed notifications for development. The `run`
hook can operate the desktop, so enable it only during a supervised test session.

| Notification | Object | Effect |
|---|---|---|
| `app.parachute.debug.run` | A request or `__end__` | Runs a typed request or ends the session. |
| `app.parachute.debug.capture` | A folder | Captures the HUD in each state. |
| `app.parachute.debug.windows` | A folder | Captures onboarding and Settings. |

```sh
swift -e 'import Foundation; DistributedNotificationCenter.default().postNotificationName(
  .init("app.parachute.debug.run"), object: "open Calculator", userInfo: nil, deliverImmediately: true)'
```

## Environment

| Variable | Effect |
|---|---|
| `PARACHUTE_DEV` | Enables the dev hooks. |
| `PARACHUTE_PROVIDER`, `PARACHUTE_MODEL` | With `PARACHUTE_DEV`, override the agent provider and model for this launch. |
| `<PROVIDER>_API_KEY` | Supplies a key when the provider has no saved Keychain entry. |
| `PARACHUTE_TRACE` | Saves model request bodies in the specified folder. |
| `PARACHUTE_BUNDLE_MODELS=0` | Builds the app without bundled on-device models. |
| `PARACHUTE_FRAMES` | Supplies a folder of screenshots for tests. |

## Diagnostics

`~/Library/Logs/Parachute.log` records per-turn timings, token counts and cache hits. The
`latency:` entries show milliseconds from text submission or estimated speech end. `plan`
marks the first complete tool call, `dispatch` the first input attempt and `end` the end of
the run. A dash means that milestone was unavailable. `verified` requires independent evidence
of the requested outcome.

Request traces can contain spoken commands, window titles, screen text and images. Keep traces,
screenshots and API keys out of commits and public issue reports.

## Diagrams

Generate the light and dark diagrams from the repository root:

```sh
pip install fonttools brotli
python3 docs/diagrams/make.py --mono CommitMono-Regular.otf --sans InterDisplay-Regular.ttf
```

The script embeds subsets of [Commit Mono](https://commitmono.com) and
[Inter](https://rsms.me/inter/), both under the SIL Open Font License.
