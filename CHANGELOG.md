# Changelog

All notable changes to Utter are documented here, following [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.1.0] - Unreleased

### Changed

- Overhauled end-to-end latency, concurrency, and energy efficiency across insertion, transcription, cleanup, audio capture, dictionary replacement, storage, permissions polling, and SwiftUI views:
  - Eliminated the unconditional 200 ms activation sleep when the target app is already frontmost, detached the 350 ms clipboard restoration timer from blocking post-paste readiness (still serialized across rapid dictations and awaited on shutdown), and cached keyboard-layout `"v"` keycode resolution.
  - Added real standby `SpeechAnalyzer` (`prepareToAnalyze`) prewarming, cached locale/format metadata, off-`@MainActor` analysis, and SIMD Float32→Int16 / zero-copy audio conversion in `AppleSpeechTranscriptionEngine`.
  - Fixed `AppleFoundationModelsCleanupEngine` prewarming by retaining tone- and spellings-keyed `LanguageModelSession` instances with `prewarm(promptPrefix:)`, greedy decoding, bounded response tokens, and off-`@MainActor` generation.
  - Added zero-disk audio capture in purely local on-device mode, reduced tap latency to 1,024 frames, vectorized RMS metering and `CloudAudioChunker` with Accelerate (`vDSP`), assembled OpenRouter audio JSON directly from base64 bytes off `@MainActor`, coalesced `HEAD` prewarms on a dedicated ephemeral HTTP/2 `URLSession`, and bypassed mid-stream upload concurrency caps for the final post-release tail chunk.
  - Replaced per-dictation regex recompilation in `DictionaryReplacer` with a cached Unicode-aware case-insensitive Trie, moved `PersonalDataStore` to incremental updates with O(1) expiry checks and conditional file hardening, backed off `PermissionManager` polling from 1 Hz to 60 s when ready, and cached derived state across `RecordingOverlay`, `HistoryView`, `DictionaryView`, `SettingsView`, and `CleanupSettingsView`.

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
