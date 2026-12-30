# AGENTS.md

Utter is a native macOS 26+ (Apple Silicon) menu-bar hold-to-talk dictation app written in Swift and SwiftUI with zero third-party runtime dependencies. [CLAUDE.md](CLAUDE.md) delegates directly to this file.

## Conditional Context Pointers

Load only the documents relevant to your task:

- **Resuming active work or closing a task boundary:** read and update [HANDOFF.md](HANDOFF.md).
- **Changing pipeline state, hotkeys, audio capture, transcription/cleanup engines, dictionary matching, insertion, or persistence:** read [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).
- **Changing API key storage, SwiftData permissions/compaction, entitlements, or cloud data boundaries:** read [SECURITY.md](SECURITY.md).
- **Changing `install.sh`, `scripts/*.sh`, CI/release workflows, or DMG packaging:** read [scripts/README.md](scripts/README.md).
- **Changing user-visible behavior, settings, permissions, speed, or privacy guarantees:** update [README.md](README.md) and [CHANGELOG.md](CHANGELOG.md).

## Source Map

| Path | Ownership |
| --- | --- |
| [Utter/](Utter) | App source (`App/`, `Pipeline/`, `Hotkey/`, `Audio/`, `Transcription/`, `Cleanup/`, `Dictionary/`, `History/`, `Insertion/`, `Settings/`, `UI/`) |
| [UtterTests/](UtterTests) | Hosted Swift Testing suites (`@Test`, `#expect`) using mocks, synthetic audio, isolated defaults/stores, and private pasteboards |
| [project.yml](project.yml), [Config.xcconfig](Config.xcconfig) | XcodeGen source of truth and optional local signing include (`signing.xcconfig`) |
| [install.sh](install.sh), [scripts/](scripts) | Source installer, CI Xcode selector, unsigned DMG packager, and shell test suites |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Implemented system architecture, runtime data flows, concurrency contracts, and verification boundaries |
| [.github/workflows/](.github/workflows) | CI (`ci.yml`) and Release (`release.yml`) automation on `macos-26` arm64 |

Keep generated and local outputs uncommitted (gitignored): `*.xcodeproj/`, `DerivedData/`, `.build/`, `build/`, `dist/`, `*.dmg`, and `signing.xcconfig`.

## Core Invariants

- **Always-English Output:** Spoken input in any language or code-switched mix (such as Telugu + English) must transcribe and translate into fluent English. Cloud STT sends `OpenRouterRequestBuilder.englishPrompt` for `openai/` and `groq/` models; `CleanupPromptBuilder` translates non-English and transliterated speech into English; `DictationPipeline.requiresEnglishTranslation` prevents short-transcript skipping on non-English input; and `SelectedCleanupEngine` routes non-English transcripts to OpenRouter whenever an API key is saved (even when AI cleanup is `On-device` or `Off`).
- **Source of Truth for Project Config:** Edit [project.yml](project.yml) and run `xcodegen` after adding, removing, or moving files or changing targets/build settings. Never hand-edit or commit `Utter.xcodeproj`.
- **Build Outside the Checkout:** Pass `-derivedDataPath` outside the repository (for example, `/tmp/utter-derived` or `"$HOME/Library/Caches/utter-build"`). Building inside Desktop or iCloud-synced folders attaches Finder extended attributes that break `codesign` with `"resource fork, Finder information, or similar detritus not allowed"`.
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

Run the checks matching your change scope. Run `xcodebuild` outside restricted sandboxes that block Xcode's `swift-plugin-server` XPC service required by `@Observable` and `@Model` macros.

1. **Generate Project & Run Unit Tests:**
   ```sh
   xcodegen
   xcodebuild -project Utter.xcodeproj -scheme Utter -configuration Debug \
     -destination 'platform=macOS,arch=arm64' \
     -derivedDataPath /tmp/utter-derived \
     CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= test
   ```

2. **Release Build & Entitlement Verification:**
   ```sh
   xcodebuild -project Utter.xcodeproj -scheme Utter -configuration Release \
     -destination 'platform=macOS,arch=arm64' \
     -derivedDataPath /tmp/utter-derived \
     CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
   codesign -dv --entitlements - /tmp/utter-derived/Build/Products/Release/Utter.app
   ```
   Confirm `com.apple.security.device.audio-input = true` and `com.apple.security.get-task-allow` is absent.

3. **Installer & Packaging Scripts (when changing `install.sh`, `scripts/`, or workflows):**
   ```sh
   shellcheck install.sh scripts/*.sh
   bash scripts/test-install.sh
   scripts/make-dmg.sh /tmp/utter-derived/Build/Products/Release/Utter.app 0.1.0
   scripts/test-dmg.sh dist/Utter-0.1.0.dmg
   ```

4. **Local App Installation (only when requested or preparing a live smoke test):**
   ```sh
   ./install.sh --no-reset
   ```
   Replaces `/Applications/Utter.app` without clearing TCC grants or defaults (macOS may still require re-toggling Accessibility and Input Monitoring after an ad-hoc signature change).
