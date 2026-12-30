# Contributing to Utter

Bug reports, documentation improvements, and focused pull requests are welcome. Please follow the [Code of Conduct](CODE_OF_CONDUCT.md). For security issues, use [private reporting](SECURITY.md) instead of a public issue.

## Prerequisites

- Apple Silicon Mac running macOS 26+.
- **Xcode 26 or later (with the macOS 26 SDK)**, with its command-line tools selected in Xcode → Settings → Locations. Tested on **Xcode 26+ in CI** and **Xcode 27 locally**.
- [Homebrew](https://brew.sh/) and [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
brew install xcodegen
```

An OpenRouter key is only needed to manually exercise cloud transcription/cleanup or cloud fallback. Automated tests use mocks and do not make paid API calls or download speech models.

## Build and test

```sh
git clone https://github.com/RajashekarSudireddy/utter.git
cd utter
xcodegen && xcodebuild -scheme Utter -destination 'platform=macOS,arch=arm64' build
xcodebuild -scheme Utter -destination 'platform=macOS,arch=arm64' test
```

To run in Xcode, use `open Utter.xcodeproj`, select the **Utter** scheme, and Run. `project.yml` is the source of truth; regenerate after changing it. Do not commit the generated `.xcodeproj`, DerivedData, or credentials. The end-user source installer is `./install.sh`; see the [README](README.md#install-from-source).

Grant Microphone, Accessibility, and Input Monitoring for manual use. Rebuilds with ad-hoc signatures can invalidate grants: remove stale entries with **−**, add the current app with **+**, enable access, then quit and reopen Utter. See the [update steps](README.md#updating).

## Optional local signing

Local development does not require a paid Apple Developer account. The distributed app is a **free, unsigned DMG**, ad-hoc signed, without notarization. Do not make Developer ID signing or notarization a prerequisite for using or contributing to Utter.

If you already have an Apple Development identity and want to use it locally, inspect identities with `security find-identity -v -p codesigning` and create an ignored `signing.xcconfig` at the repository root:

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
CODE_SIGN_IDENTITY = Apple Development
```

`Config.xcconfig` optionally includes it for Debug and Release, so local settings survive XcodeGen regeneration. Never commit that file. Without a development identity, builds can use ad-hoc signing; Xcode may warn that Hardened Runtime is disabled for that signature. Local signing does not change the unsigned distribution policy.

## Releasing

See [scripts/README.md](scripts/README.md) for the unsigned DMG release workflow and maintainer checks.

## Project layout and style

Read [AGENTS.md](AGENTS.md) for agent working rules and validation commands, and [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for module boundaries, engine protocols, pipeline lifetime, persistence, and privacy behavior.

Match the surrounding Swift style: four-space indentation, existing naming, small types, and explicit actor isolation where needed. Keep audio, hotkey, transcription, cleanup, insertion, and persistence responsibilities in their existing modules. Prefer injected dependencies and the existing protocols over new global state. Tests belong in `UtterTests/` and use **Swift Testing** (`@Test`, `#expect`); use mocks, synthetic audio, in-memory stores, and private pasteboards rather than real microphone/global input/cloud calls.

## Pull request checklist

- [ ] Explain the user-visible problem and resulting behavior; link a relevant issue.
- [ ] Keep the diff focused and match the existing style/module boundaries.
- [ ] Add or update meaningful tests for behavior changes.
- [ ] Run `xcodegen && xcodebuild -scheme Utter -destination 'platform=macOS,arch=arm64' build` and the test command above; report results and any limitations.
- [ ] Update user docs/changelog if behavior, setup, permissions, or data handling changes.
- [ ] Exclude keys, personal transcripts, signing settings, generated projects, and build output.
- [ ] State what needs a human check. For relevant changes, test real microphone/final words, hold/double-tap/Esc, permission grants after an update, target-app focus/paste/clipboard restoration, Apple assets/offline fallback, cloud errors/cleanup, history retention, and relaunch persistence. Do not imply these are covered by mocked tests.

## Report a bug or request a feature

Search [existing issues](https://github.com/RajashekarSudireddy/utter/issues), then use the [bug or feature form](https://github.com/RajashekarSudireddy/utter/issues/new/choose). Include macOS version, Utter version (or source commit), Apple Silicon model, STT engine, cleanup engine/model, selected language/hotkey, reproducible steps, and expected/actual behavior.

For diagnostic output, run this in Terminal, reproduce the issue, then press Control-C:

```sh
log stream --predicate 'subsystem == "com.rajashekar.utter"'
```

Utter logs latency and cleanup status without transcript text. Review logs/screenshots before posting and remove API keys, personal text, and other private information. Never upload `openrouter-key` or `PersonalData.store`. Submit vulnerabilities through [SECURITY.md](SECURITY.md).
