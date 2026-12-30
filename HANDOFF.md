# Utter Project Handoff

**Date:** 2026-12-30  
**Repository:** `utter_macapp` (Utter)  
**Branch:** `blood-migration`  
**Status:** Blood (`0.0.28`) static core migration complete across all 7 Blood packages, Swift FFI bridge, installer/CI/release workflows, expanded Swift↔Blood integration/concurrency tests, and refreshed project documentation.

---

## 1. Completed Architecture & Migration Summary

### Blood `0.0.28` Static Core (`blood/`)

- **Toolchain & Workspace:** [`blood/workspace.blood`](blood/workspace.blood) pinned to **`blood 0.0.28`** with **7 packages**, **zero `std.Unsafe`**, and **153/153 passing Blood tests** (`blood check`, `blood test --release`):
  - `blood/hotkey/` (`utter_hotkey`): clock-driven `HotkeyGesture` reducer and preset titles.
  - `blood/dictionary/` (`utter_dictionary`): bounded `DictionaryHints` and Unicode-aware NFC/NFD case-insensitive Trie replacer with protected URL/email/code/CJK boundaries.
  - `blood/audio/` (`utter_audio`): adaptive RMS `CloudAudioChunker`, `PCMChunkWAV` encoder, `ChunkTranscriptJoiner`, RMS level meter, and Float32→Int16 PCM conversion.
  - `blood/cleanup/` (`utter_cleanup`): `TonePreset` resolver/instructions, `CleanupPromptBuilder` (system/user/prefix prompts and output sanitizer), non-Latin/short-transcript/language-probe classifiers, and slow/reasoning model classifiers.
  - `blood/openrouter/` (`utter_openrouter`): OpenRouter STT/cleanup/key JSON request builders, response & catalog decoders, HTTP status validators, endpoint validator, and key normalization.
  - `blood/state/` (`utter_state`): `DictationPipeline` core phase/generation/commit/shutdown state machine, latency formatter, API key normalization, `HistoryRetention` cutoffs, and `SpeechLocaleReservations` eviction/locking state.
  - `blood/cabi/` (`utter_core`): C ABI facade exporting **83 `utter_*` functions + 5 `utter_rt_*` runtime symbols** (`--rt-prefix utter_rt`), with all stateful handles backed by `std.hot.try_box_new_shared` (using `with_shared_box`/`with_shared_box_mut` over `std.hot.try_box_lease` so concurrent `.Busy` slots wait cleanly).
- **Build & Swift FFI Bridge:**
  - [`scripts/build-blood-core.sh`](scripts/build-blood-core.sh) builds `libutter_core.a` + `Utter/Core/UtterCore.h` outside Desktop/iCloud at `~/Library/Caches/utter-blood/release` (overrideable via `UTTER_BLOOD_OUT_DIR` + `LIBRARY_SEARCH_PATHS`) and is invoked from [`project.yml`](project.yml) pre-build scripts and [`install.sh`](install.sh).
  - [`Utter/Core/UtterCoreBridge.swift`](Utter/Core/UtterCoreBridge.swift) registers calling OS threads lazily via `pthread_key_t` → `utter_rt_thread_enter()`, marshals results via an inline stack buffer fast path with automatic `utter_buf_*` overflow handles, and frames multi-value payloads in little-endian binary format.

### Thin Native macOS 26 Swift Shell (`Utter/`)

Why a thin native Swift shell remains around `libutter_core.a`:

- **Swift-only macOS 26 SDKs:** `Speech.SpeechAnalyzer` and `FoundationModels` expose zero C/Objective-C headers in the macOS 26 SDK.
- **Native UI & Persistence:** `SwiftUI` and `SwiftData` (`PersonalData.store`) require Swift, alongside native macOS system adapters (`AVAudioEngine`, `CGEventTap`, `NSPasteboard`, `NLLanguageRecognizer`, `SMAppService`).
- **Audited System TLS:** Apple `URLSession` is retained for all HTTPS transport to OpenRouter because Blood `0.0.28` marks its `tls` / `http.tls` packages as early pre-alpha and unaudited.

### Packaging, CI, Tests, and Documentation

- Updated [`install.sh`](install.sh), [`scripts/test-install.sh`](scripts/test-install.sh), [`scripts/README.md`](scripts/README.md), [`.github/workflows/ci.yml`](.github/workflows/ci.yml), and [`.github/workflows/release.yml`](.github/workflows/release.yml) for Blood `0.0.28` verification and pre-Xcode staticlib builds.
- Expanded [`UtterTests/BloodCoreBridgeTests.swift`](UtterTests/BloodCoreBridgeTests.swift) with tests covering `UtterCoreBridge.version == 1`, inline + overflow `utter_buf_*` round-trips, end-to-end Swift↔Blood integration across all 6 core packages, and 16-thread concurrent detached-task calls exercising `utter_rt_thread_enter()` and shared `std.hot` handles.
- Refreshed [`AGENTS.md`](AGENTS.md), [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md), [`README.md`](README.md), [`CHANGELOG.md`](CHANGELOG.md), and [`HANDOFF.md`](HANDOFF.md).

---

## 2. Verification Evidence

Executed on Apple M4 Pro (`arm64`), macOS 26+/27, Blood `0.0.28`:

- **Blood Core Suite:**
  - `cd blood && blood check && blood test --release` → **153 / 153 Blood tests passed** across 7 packages (`0` errors, `0` warnings).
  - `bash scripts/test-blood-build.sh` → **PASS** (12/12 assertions).
- **Swift Unit, Integration & Concurrency Test Suite:**
  - `xcodegen` + Debug `xcodebuild -project Utter.xcodeproj -scheme Utter -configuration Debug -destination 'platform=macOS,arch=arm64' ... test` (linked against Release `libutter_core.a`) → **197 / 197 tests passed** across **30 suites** (`0` failures, **0 Swift warnings** under `SWIFT_STRICT_CONCURRENCY: complete`).
- **Installer & CI Shell Checks:**
  - `shellcheck install.sh scripts/*.sh` → `0` warnings; `bash scripts/test-install.sh` → **PASS** (15/15 assertions).
- **Measured Subsystem Benchmarks (Debug `PerformanceTests` linked against Release `libutter_core.a`, Apple M4 Pro):**
  - `PersonalDataStore.replace` (cached 100×4 KB): `0.793 ms` (Swift Trie) → **`0.025 ms`** (Blood Trie, ~31.7× faster; ~695× faster than original Swift regex)
  - `DictionaryReplacer.Compiled` (cached 100×4 KB): **`0.142 ms`** (uncached oneshot: `0.551 ms`)
  - `OpenRouterRequestBuilder` (15 s WAV JSON): `0.180 ms` → **`0.128 ms`**
  - `CloudAudioChunker` (30 s speech): **`1.133 ms`**
  - `AudioWriter` (10 s stereo 48 kHz zero-disk local): **`1.437 ms`** (`3.348 ms` with WAV)
  - `TextInserter` non-blocking paste (frontmost): **`0.227 ms`**

---

## 3. Remaining Work & Unverified Boundaries

1. **Final Release Build, Entitlements & DMG Check on Integrated Branch:**
   - After merging all worker branches into `blood-migration`, run full Blood tests (`cd blood && blood check && blood test --release`), Debug `xcodebuild test`, Release `xcodebuild build`, `codesign -dv --entitlements -` (confirming `com.apple.security.device.audio-input = true` and `com.apple.security.get-task-allow` absent), and `scripts/make-dmg.sh` + `scripts/test-dmg.sh`.
2. **Human Live-Hardware Smoke Test (Unverified by Mocked Tests):**
   - Test real-microphone hold-to-talk dictation in `/Applications/Utter.app` (both English on-device and mixed/non-English translation) and inspect **History…** timings.
   - Verify Accessibility and Input Monitoring TCC grants (or re-toggle in **System Settings → Privacy & Security**) after ad-hoc rebuild via `./install.sh --no-reset`.
   - Verify Bluetooth HFP hot-swap, live Apple `SpeechAnalyzer` / `FoundationModels`, live OpenRouter requests, and rapid back-to-back clipboard restoration into third-party apps.
3. **Branch Reconciliation:**
   - Merge/rebase `blood-migration` onto `main` and reconcile with `origin/main` before pushing or tagging a release.
