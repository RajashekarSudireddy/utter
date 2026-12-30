# Changelog

All notable changes to Utter are documented here, following [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.2.0] - 2026-12-30

### Changed

- Migrated pure domain logic into a compiled **Blood (`0.0.28`) static core** (`blood/` workspace) linked into a thin native macOS 26 Swift/SwiftUI shell:
  - Implemented 7 Blood packages (`utter_hotkey`, `utter_dictionary`, `utter_audio`, `utter_cleanup`, `utter_openrouter`, `utter_state`, and `utter_core` C ABI) with zero `std.Unsafe`, `std.hot.try_box_new_shared` stateful handles, 83 `utter_*` C ABI exports + 5 `utter_rt_*` runtime symbols, and 153/153 passing Blood tests.
  - Added `scripts/build-blood-core.sh` (caching `libutter_core.a` outside Desktop at `~/Library/Caches/utter-blood/release` and syncing `Utter/Core/UtterCore.h`), `Utter/Core/UtterCoreBridge.swift` (per-thread runtime registration, inline stack buffers with `utter_buf_*` overflow handles, binary framing), and Swift↔Blood FFI integration and multi-threaded concurrency tests (`UtterTests/BloodCoreBridgeTests.swift`).
  - Retained a thin native Swift shell for Swift-only macOS 26 SDKs (`Speech.SpeechAnalyzer`, `FoundationModels`), `SwiftUI`, `SwiftData` (`PersonalData.store`), macOS system adapters, and audited system TLS (`URLSession`, avoiding Blood `0.0.28`'s pre-alpha unaudited TLS packages).
  - Accelerated cached dictionary replacement (`PersonalDataStore.replace`, 100 rules × 4 KB) from `0.793 ms` (Swift Trie) to `0.027 ms` (Blood Trie) and OpenRouter 15 s WAV request serialization from `0.180 ms` to `0.133 ms`.
- Redesigned `RecordingOverlay` with a flat, solid-color 19-bar GPU `Canvas` audio-reactive waveform (`WaveformEngine`), pulsing live beacon, traveling processing waves, and Reduce Motion support.
- Overhauled end-to-end latency, concurrency, and energy efficiency across insertion, transcription, cleanup, audio capture, dictionary replacement, storage, permissions polling, and SwiftUI views:
  - Eliminated the unconditional 200 ms activation sleep when the target app is already frontmost, detached the 350 ms clipboard restoration timer from blocking post-paste readiness (still serialized across rapid dictations and awaited on shutdown), and cached keyboard-layout `"v"` keycode resolution.
  - Added real standby `SpeechAnalyzer` (`prepareToAnalyze`) prewarming, cached locale/format metadata, off-`@MainActor` analysis, and fast Float32→Int16 / zero-copy audio conversion in `AppleSpeechTranscriptionEngine`.
  - Fixed `AppleFoundationModelsCleanupEngine` prewarming by retaining tone- and spellings-keyed `LanguageModelSession` instances with `prewarm(promptPrefix:)`, greedy decoding, bounded response tokens, and off-`@MainActor` generation.
  - Added zero-disk audio capture in purely local on-device mode, reduced tap latency to 1,024 frames, moved RMS metering, `CloudAudioChunker`, WAV encoding, and OpenRouter audio JSON assembly off `@MainActor`, coalesced `HEAD` prewarms on a dedicated ephemeral HTTP/2 `URLSession`, and bypassed mid-stream upload concurrency caps for the final post-release tail chunk.
  - Replaced per-dictation regex recompilation in `DictionaryReplacer` with a cached Unicode-aware case-insensitive Trie, moved `PersonalDataStore` to incremental updates with O(1) expiry checks and conditional file hardening, backed off `PermissionManager` polling from 1 Hz to 60 s when ready, and cached derived state across `RecordingOverlay`, `HistoryView`, `DictionaryView`, `SettingsView`, and `CleanupSettingsView`.

## [0.1.0] - 2026-11-01

### Added

- Native Apple Silicon menu-bar dictation for macOS 26+, with a non-activating recording overlay and unified **Utter Settings** (`Settings…`, `⌘,`) window featuring collapsible **Permissions** and **Try Dictation** sections.
- Always-English transcription and translation across any spoken or mixed language (such as Telugu + English), with provider translation prompts, `NLLanguageRecognizer` and non-Latin script detection, automatic OpenRouter routing when non-English speech is detected, and short-transcript translation support.
- Hold-to-talk, double-tap locking, Escape cancellation, chord/modifier abort guards, selectable modifier hotkeys, and a 10-minute recording limit.
- Live on-device Apple speech, language asset downloads, and opt-in OpenRouter cloud fallback (`cloudFallbackEnabled`, Off by default).
- Optional OpenRouter cloud transcription with live chunks, silent-tail filtering, short-tail padding, ordered joining, and whole-recording retry.
- Optional AI cleanup through OpenRouter or Apple Intelligence, with English translation, filler removal, grammar/self-correction editing, per-app tones and overrides, and deadline/error fallback.
- Personal dictionary with preferred vocabulary hints and Unicode/CJK/code-safe deterministic phrase replacements.
- Searchable local text history, raw/final comparison, copy/delete controls, retention settings, SQLite WAL truncation on clear, cleanup status, and STT/cleanup/total timings.
- Insertion into the original app with keyboard-layout-aware `Cmd+V`, serialized clipboard restoration, and manual last-transcript copy.
- Locally stored owner-only (`0600`, backup-excluded) OpenRouter key, configurable models/language, and launch at login.
- End-user installation, update and privacy documentation, contributor architecture/setup guides, MIT license, community policies, and issue/PR templates.
