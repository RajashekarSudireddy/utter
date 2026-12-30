# AGENTS.md

Utter is a native macOS 26+ (Apple Silicon) menu-bar hold-to-talk dictation app powered by a compiled **Blood (`blood 0.0.28`) static core (`libutter_core.a`)** and a thin native Swift/SwiftUI macOS shell with zero third-party runtime dependencies. [CLAUDE.md](CLAUDE.md) delegates directly to this file.

## Conditional Context Pointers

Load only the documents relevant to your task:

- **Resuming active work or closing a task boundary:** read and update [HANDOFF.md](HANDOFF.md).
- **Changing Blood core logic, C ABI exports, Swift↔Blood bridge, pipeline state, hotkeys, audio capture, transcription/cleanup engines, dictionary matching, insertion, or persistence:** read [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).
- **Changing API key storage, SwiftData permissions/compaction, entitlements, TLS boundaries, or cloud data boundaries:** read [SECURITY.md](SECURITY.md).
- **Changing `install.sh`, `scripts/*.sh`, Blood build scripts, CI/release workflows, or DMG packaging:** read [scripts/README.md](scripts/README.md).
- **Changing user-visible behavior, settings, permissions, speed, or privacy guarantees:** update [README.md](README.md) and [CHANGELOG.md](CHANGELOG.md).

## Source Map

| Path | Ownership |
| --- | --- |
| [blood/](blood) | Blood `0.0.28` workspace ([`workspace.blood`](blood/workspace.blood)) with 7 packages: `hotkey` (`utter_hotkey`), `dictionary` (`utter_dictionary`), `audio` (`utter_audio`), `cleanup` (`utter_cleanup`), `openrouter` (`utter_openrouter`), `state` (`utter_state`), and `cabi` (`utter_core` staticlib C ABI) |
| [Utter/](Utter) | Thin native macOS 26 Swift/SwiftUI shell (`Core/` FFI bridge + generated `UtterCore.h`, `App/`, `Pipeline/`, `Hotkey/`, `Audio/`, `Transcription/`, `Cleanup/`, `Dictionary/`, `History/`, `Insertion/`, `Settings/`, `UI/`) |
| [UtterTests/](UtterTests) | Hosted Swift Testing suites (`@Test`, `#expect`) covering Swift↔Blood integration/concurrency (`BloodCoreBridgeTests.swift`), mocks, synthetic audio, isolated defaults/stores, private pasteboards, and benchmarks (`PerformanceTests.swift`) |
| [project.yml](project.yml), [Config.xcconfig](Config.xcconfig) | XcodeGen source of truth (including the Blood pre-build script and `-lutter_core` linking) and optional local signing include (`signing.xcconfig`) |
| [install.sh](install.sh), [scripts/](scripts) | Source installer, Blood core staticlib builder (`build-blood-core.sh`, `test-blood-build.sh`), CI Xcode selector, unsigned DMG packager, and shell test suites |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Implemented Blood Core + Swift shell architecture, C ABI contract, runtime data flows, concurrency rules, and verification boundaries |
| [.github/workflows/](.github/workflows) | CI (`ci.yml`) and Release (`release.yml`) automation on `macos-26` arm64 |

Keep generated and local outputs uncommitted (gitignored): `*.xcodeproj/`, `DerivedData/`, `.build/`, `build/`, `dist/`, `*.dmg`, `signing.xcconfig`, `.blood/`, and `blood/.blood/`.

## Core Invariants

- **Blood Core & Thin Native Shell Boundary:**
  - Pure domain logic lives in [blood/](blood) (`blood 0.0.28`, zero `std.Unsafe`, stateful handles via `std.hot.try_box_new_shared`), exported through `utter_core` (83 `utter_*` C ABI functions + 5 `utter_rt_*` runtime symbols) and bridged by [Utter/Core/UtterCoreBridge.swift](Utter/Core/UtterCoreBridge.swift).
  - Never hand-edit the generated C header [Utter/Core/UtterCore.h](Utter/Core/UtterCore.h); regenerate it via `scripts/build-blood-core.sh`.
  - Keep a thin native macOS 26 Swift shell for Swift-only Apple SDKs (`Speech.SpeechAnalyzer`, `FoundationModels`, which expose zero C/Objective-C headers), `SwiftUI`, `SwiftData` (`PersonalData.store`), macOS system bindings (`AVAudioEngine`, `CGEventTap`, `NSPasteboard`, `NLLanguageRecognizer`, `SMAppService`), and audited system TLS (`URLSession`, since Blood `0.0.28` marks `tls` / `http.tls` as early pre-alpha and unaudited).
- **Always-English Output:** Spoken input in any language or code-switched mix (such as Telugu + English) must transcribe and translate into fluent English. Cloud STT sends `OpenRouterRequestBuilder.englishPrompt` for `openai/` and `groq/` models; `CleanupPromptBuilder` translates non-English and transliterated speech into English; `DictationPipeline.requiresEnglishTranslation` prevents short-transcript skipping on non-English input; and `SelectedCleanupEngine` routes non-English transcripts to OpenRouter whenever an API key is saved (even when AI cleanup is `On-device` or `Off`).
- **Source of Truth for Project Config:** Edit [project.yml](project.yml) and run `xcodegen` after adding, removing, or moving files or changing targets/build settings. Never hand-edit or commit `Utter.xcodeproj`.
- **Build Outside the Checkout:** Pass `-derivedDataPath` outside the repository (for example, `/tmp/utter-derived` or `"$HOME/Library/Caches/utter-build"`), and let `scripts/build-blood-core.sh` cache `libutter_core.a` outside Desktop/iCloud at `~/Library/Caches/utter-blood/release` (or pass matching `UTTER_BLOOD_OUT_DIR` and `LIBRARY_SEARCH_PATHS` for isolated builds). Building inside Desktop or iCloud-synced folders attaches Finder extended attributes that break `codesign` with `"resource fork, Finder information, or similar detritus not allowed"`.
- **Strict Concurrency & Release Hardening:** Maintain `SWIFT_STRICT_CONCURRENCY: complete` with zero Swift warnings in both Debug and Release. Release builds set `CODE_SIGN_INJECT_BASE_ENTITLEMENTS: NO` so `com.apple.security.get-task-allow` is never embedded while `com.apple.security.device.audio-input` stays `true`.
- **Privacy & Local Storage Boundaries:**
  - Purely local configurations make zero OpenRouter network requests (no `HEAD /api/v1/models` pre-warm and no model catalog fetches).
  - Purely local on-device dictation (`sttEngine == .onDevice` without active cloud fallback) skips writing temporary WAV files to disk.
  - `AppSettings.cloudFallbackEnabled` defaults to `false` (explicit opt-in). Local silence (`""`) reports `"No speech was detected"` without uploading audio.
  - `~/Library/Application Support/com.rajashekar.utter` (`0700`) and its files (`openrouter-key`, `PersonalData.store`, and `-wal`/`-shm` sidecars, all `0600`) enforce `isExcludedFromBackup = true`. Clearing history (`clearHistory()` or setting retention to `Off`) executes `PRAGMA wal_checkpoint(TRUNCATE); VACUUM;` synchronously before returning.
- **Insertion & Shutdown Safety:** `TextInserter` skips activation waits when the target app is already frontmost and detaches the 350 ms clipboard restoration timer after `Cmd+V`. Rapid re-dictations must flush any pending restoration before snapshotting, and `DictationPipeline.shutdown()` must await `inserter.waitForPendingRestore()`.
- **Unified Settings & Self-Dictation Guard:** All onboarding, permissions, **Try Dictation**, and preferences live in `SettingsView` (`Utter Settings`, `⌘,`). Dictating into Utter itself is allowed only when the **Try Dictation** field in `Utter Settings` is focused, and never into `NSSecureTextField` or other settings fields.
- **Hosted Test Isolation:** `UtterTests` runs hosted inside `Utter.app`. `AppModel.isRunningTests` isolates `UserDefaults`, temporary application-support directories, in-memory `ModelContainer` instances, window presentation, prewarm tasks, and global event taps so tests never mutate host user data or steal focus.

## Validation Gates

Prerequisites: **Xcode 26+**, **XcodeGen**, and **Blood `0.0.28`** (`curl -fsSL https://blood-lang.org/install.sh | sh`, installed in `~/.blood/bin`). Run the checks matching your change scope. Run `xcodebuild` and Blood staticlib builds outside restricted sandboxes that block Xcode's `swift-plugin-server` XPC service (`@Observable` / `@Model`) or the Blood compiler cache.

1. **Blood Core Typecheck, Unit Tests & Static Library Build:**
   ```sh
   (cd blood && blood check && blood test --release)
   bash scripts/test-blood-build.sh
   ```

2. **Generate Project & Run Swift Unit Tests (Links Release `libutter_core.a`):**
   ```sh
   xcodegen
   xcodebuild -project Utter.xcodeproj -scheme Utter -configuration Debug \
     -destination 'platform=macOS,arch=arm64' \
     -derivedDataPath /tmp/utter-derived \
     CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= test
   ```
   For parallel or isolated test runs, pass matching `UTTER_BLOOD_OUT_DIR=/tmp/utter-blood-iso` and `LIBRARY_SEARCH_PATHS=/tmp/utter-blood-iso` to avoid concurrent writes to `~/Library/Caches/utter-blood/release/blood-db`.

3. **Release Build & Entitlement Verification:**
   ```sh
   xcodebuild -project Utter.xcodeproj -scheme Utter -configuration Release \
     -destination 'platform=macOS,arch=arm64' \
     -derivedDataPath /tmp/utter-derived \
     CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
   codesign -dv --entitlements - /tmp/utter-derived/Build/Products/Release/Utter.app
   ```
   Confirm `com.apple.security.device.audio-input = true` and `com.apple.security.get-task-allow` is absent.

4. **Installer & Packaging Scripts (when changing `install.sh`, `scripts/`, or workflows):**
   ```sh
   shellcheck install.sh scripts/*.sh
   bash scripts/test-install.sh
   scripts/make-dmg.sh /tmp/utter-derived/Build/Products/Release/Utter.app 0.1.0
   scripts/test-dmg.sh dist/Utter-0.1.0.dmg
   ```

5. **Local App Installation (only when requested or preparing a live smoke test):**
   ```sh
   ./install.sh --no-reset
   ```
   Replaces `/Applications/Utter.app` without clearing TCC grants or defaults (macOS may still require re-toggling Accessibility and Input Monitoring after an ad-hoc signature change).
