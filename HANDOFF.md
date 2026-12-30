# Utter Project Handoff

**Date:** 2026-12-30  
**Repository:** `utter_macapp` (Utter)  
**Branch / HEAD:** `main` @ `6484aaf` (`ahead 14, behind 15` relative to `origin/main`)  
**Working Tree:** Dirty — uncommitted Always-English translation updates, full-app 10×+ performance overhaul, new `PerformanceTests` suite, and refreshed project documentation.

---

## 1. Active Objective & Completed Changes

### Completed Since `6484aaf`

1. **Always-English Transcription & Translation (Uncommitted Prior Work Retained):**
   - [Utter/Transcription/TranscriptionEngine.swift](Utter/Transcription/TranscriptionEngine.swift) — Sends `OpenRouterRequestBuilder.englishPrompt` (with bounded hints) for `openai/` and `groq/` STT models.
   - [Utter/Cleanup/AI/CleanupPromptBuilder.swift](Utter/Cleanup/AI/CleanupPromptBuilder.swift) — Instructs fluent English translation for non-English, code-switched, and transliterated speech while preserving meaning.
   - [Utter/Pipeline/DictationPipeline.swift](Utter/Pipeline/DictationPipeline.swift) & [Utter/Cleanup/AI/SelectedCleanupEngine.swift](Utter/Cleanup/AI/SelectedCleanupEngine.swift) — Ensures non-English transcripts never skip as short transcripts and route to OpenRouter (when a key is saved) or on-device translation even when AI cleanup is `Off` or `On-device`.

2. **Full-App 10×+ Performance Overhaul:**
   - **Insertion & Clipboard ([Utter/Insertion/TextInserter.swift](Utter/Insertion/TextInserter.swift)):** Eliminated the unconditional 200 ms sleep when the target app is already frontmost (using event-driven `NSWorkspace.didActivateApplicationNotification` up to 200 ms otherwise), detached the 350 ms clipboard restoration timer from blocking post-paste readiness (flushing on rapid re-dictation and awaiting `waitForPendingRestore()` in `DictationPipeline.shutdown()`), and cached keyboard-layout `"v"` keycode lookups with zero-allocation `UCKeyTranslate`.
   - **On-Device Speech & Foundation Models ([Utter/Transcription/AppleSpeechTranscriptionEngine.swift](Utter/Transcription/AppleSpeechTranscriptionEngine.swift), [Utter/Transcription/SelectedTranscriptionEngine.swift](Utter/Transcription/SelectedTranscriptionEngine.swift), [Utter/Cleanup/AI/AppleFoundationModelsCleanupEngine.swift](Utter/Cleanup/AI/AppleFoundationModelsCleanupEngine.swift), [Utter/Cleanup/AI/CleanupSettings.swift](Utter/Cleanup/AI/CleanupSettings.swift)):** Added standby `SpeechAnalyzer` (`prepareToAnalyze`) prewarming, cached locale availability and preferred audio formats, moved analysis/conversion off `@MainActor` with zero-copy pass-through and SIMD Float32→Int16 conversion; retained tone- and spellings-keyed `LanguageModelSession` instances with `prewarm(promptPrefix:)`, greedy decoding, bounded response tokens, and off-`@MainActor` generation; short-circuited `CleanupSettings.init` on warm launches.
   - **Audio Capture & Cloud Pipeline ([Utter/Audio/AudioRecorder.swift](Utter/Audio/AudioRecorder.swift), [Utter/Transcription/CloudAudioChunker.swift](Utter/Transcription/CloudAudioChunker.swift), [Utter/Transcription/ChunkedCloudTranscriptionEngine.swift](Utter/Transcription/ChunkedCloudTranscriptionEngine.swift), [Utter/Transcription/TranscriptionEngine.swift](Utter/Transcription/TranscriptionEngine.swift), [Utter/Cleanup/AI/OpenRouterCleanupEngine.swift](Utter/Cleanup/AI/OpenRouterCleanupEngine.swift), [Utter/App/AppModel.swift](Utter/App/AppModel.swift)):** Skipped disk WAV writes in purely local on-device mode and converted audio once into Apple's preferred live format; reduced tap size to `1024` frames; vectorized RMS metering (~20 Hz throttled) and cloud chunking via Accelerate (`vDSP`); moved OpenRouter disk reads, direct raw-base64 JSON assembly, response decoding, and catalog decoding off `@MainActor`; coalesced `HEAD` prewarms on a dedicated ephemeral HTTP/2 `URLSession`; bypassed mid-stream upload caps for the final post-release tail chunk; deduplicated `requiresEnglishTranslation` with a shared locked `NLLanguageRecognizer`.
   - **Dictionary, Storage, Polling & UI ([Utter/Dictionary/DictionaryReplacer.swift](Utter/Dictionary/DictionaryReplacer.swift), [Utter/Dictionary/DictionaryHints.swift](Utter/Dictionary/DictionaryHints.swift), [Utter/History/PersonalDataStore.swift](Utter/History/PersonalDataStore.swift), [Utter/History/PersonalDataConfiguration.swift](Utter/History/PersonalDataConfiguration.swift), [Utter/History/DictationRecord.swift](Utter/History/DictationRecord.swift), [Utter/App/PermissionManager.swift](Utter/App/PermissionManager.swift), [Utter/UI/RecordingOverlay.swift](Utter/UI/RecordingOverlay.swift), [Utter/History/HistoryView.swift](Utter/History/HistoryView.swift), [Utter/Dictionary/DictionaryView.swift](Utter/Dictionary/DictionaryView.swift), [Utter/Settings/SettingsView.swift](Utter/Settings/SettingsView.swift), [Utter/Cleanup/AI/CleanupSettingsView.swift](Utter/Cleanup/AI/CleanupSettingsView.swift), [Utter/UI/SpeechAssetsView.swift](Utter/UI/SpeechAssetsView.swift)):** Replaced per-dictation regex compilation with a cached Unicode-aware case-insensitive Trie (`DictionaryReplacer.Compiled`), switched `PersonalDataStore` to incremental in-memory updates with O(1) expiry checks and conditional file hardening (preserving synchronous WAL scrubbing on `clearHistory()` and retention `Off`), backed off `PermissionManager` polling from 1 s to 60 s when ready with diff-guarded `@Observable` writes, isolated `LevelMeterView` and lazy panel creation in `RecordingOverlay`, and cached derived SwiftUI view state while gating closed-window `didBecomeActive` handlers.
   - **Tests ([UtterTests/PerformanceTests.swift](UtterTests/PerformanceTests.swift)):** Added regression tests for non-blocking paste/restore, zero-disk `AudioWriter`, coalesced connection warming, adaptive permission polling, SIMD Float32→Int16 conversion, and subsystem benchmarks.

3. **Project Docs Sync & Local Release Install:**
   - Refreshed [AGENTS.md](AGENTS.md), [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), [README.md](README.md), [CHANGELOG.md](CHANGELOG.md), and [HANDOFF.md](HANDOFF.md), and added [CLAUDE.md](CLAUDE.md) as a thin pointer shim to `AGENTS.md`.
   - Built and installed Release `/Applications/Utter.app` via `./install.sh --no-reset`.

---

## 2. Verification Evidence

Executed on macOS 27.3.1 (Apple M4 Pro, arm64) with Xcode 27.3 (`Build 27C47`). *Note: the subsequent documentation sync (`AGENTS.md`, `CLAUDE.md`, `docs/ARCHITECTURE.md`, `README.md`, `HANDOFF.md`) made doc-only edits after the final `xcodebuild` and `./install.sh --no-reset` runs.*

- **Unit & Performance Test Suite:**
  - `xcodegen generate` → succeeded.
  - `xcodebuild -project Utter.xcodeproj -scheme Utter -destination 'platform=macOS,arch=arm64' -derivedDataPath /tmp/utter-derived test` → **188 / 188 tests passed** across 29 suites (`0` failures, **0 Swift warnings** under `SWIFT_STRICT_CONCURRENCY: complete`).
- **Release Build & Entitlements:**
  - `xcodebuild -project Utter.xcodeproj -scheme Utter -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath /tmp/utter-derived CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build` → **BUILD SUCCEEDED (0 Swift warnings)**.
  - `codesign -dv --entitlements - /tmp/utter-derived/Build/Products/Release/Utter.app` → `flags=0x10002(adhoc,runtime)`, `com.apple.security.device.audio-input = true`, `com.apple.security.get-task-allow` **absent**.
- **Measured Subsystem Benchmarks (Debug build, Apple M4 Pro):**
  - Frontmost paste + post-paste lockout: `572.733 ms` → `0.241 ms` (~2,376×)
  - Warm launch `CleanupSettings.init`: `1.097 ms` → `0.013 ms` (~84×)
  - `PersonalDataStore.record` (1,000-row DB): `51.404 ms` → `0.854 ms` (~60×)
  - `TextInserter.currentPasteKeyCode`: `0.006 ms` → `0.0001 ms` (~60×)
  - Idle `PermissionManager` polling wakeups (ready): `60/min` → `1/min` (60×)
  - `CloudAudioChunker` (30 s audio): `26.438 ms` → `1.021 ms` (~26×)
  - `PersonalDataStore.replace` (100 rules × 4 KB): `17.385 ms` → `0.793 ms` (~22×)
  - `AudioWriter` (10 s stereo 48 kHz, zero-disk local): `27.866 ms` → `1.313 ms` (~21×; `2.823 ms` with WAV)
  - `OpenRouterRequestBuilder` (15 s WAV JSON): `1.003 ms` → `0.180 ms` (~5.6×)
  - `requiresEnglishTranslation` per dictation (3× → 1×): `3.337 ms` → `0.790 ms` (~4.2×)
- **Local Release Installation:**
  - `./install.sh --no-reset` → succeeded, verified ad-hoc signature (`codesign --verify --deep --strict`), replaced `/Applications/Utter.app`, and launched Utter.

---

## 3. Remaining Work & Unverified Boundaries

1. **Human Live-Hardware Smoke Test (Unverified by Mocked Tests):**
   - Test real-microphone hold-to-talk dictation in `/Applications/Utter.app` (both English on-device and mixed/non-English translation) and inspect **History…** timings.
   - Verify Accessibility and Input Monitoring grants survived or re-toggle them in **System Settings → Privacy & Security** after the ad-hoc rebuild.
   - Verify rapid back-to-back dictations preserve the original user clipboard across the background 350 ms restore window.
2. **Commit & Reconcile Branch with `origin/main`:**
   - Review `git status` and commit the pending Always-English, performance overhaul, test, and doc changes.
   - Rebase or merge `main` against `origin/main` (15 commits behind), re-run full `xcodebuild test`, Release build, `shellcheck install.sh scripts/*.sh`, and `bash scripts/test-install.sh` before pushing.
3. **Optional Cleanup & Release Packaging:**
   - Remove the stale untracked `Utter 2.xcodeproj/` directory in the workspace root if no longer needed (gitignored via `*.xcodeproj/`).
   - If cutting a release, package and verify the DMG via `scripts/make-dmg.sh /Applications/Utter.app 0.1.0` and `scripts/test-dmg.sh dist/Utter-0.1.0.dmg`.
