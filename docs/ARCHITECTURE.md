# Utter Architecture

Utter is an unsandboxed native macOS 26+ (Apple Silicon) menu-bar hold-to-talk dictation application built with Swift, SwiftUI, AppKit, AVFoundation, Accelerate, Speech, FoundationModels, NaturalLanguage, and SwiftData, with zero third-party runtime dependencies. [project.yml](../project.yml) is the XcodeGen source of truth (`SWIFT_STRICT_CONCURRENCY: complete`, `ARCHS: arm64`, `MACOSX_DEPLOYMENT_TARGET: 26.0`). `LSUIElement` hides the Dock icon while no regular window is open. Release builds enable Hardened Runtime with `com.apple.security.device.audio-input` and set `CODE_SIGN_INJECT_BASE_ENTITLEMENTS: NO` so `com.apple.security.get-task-allow` is never embedded in shipped binaries.

## Runtime Entrypoint and End-to-End Flow

Execution starts at [`UtterApp`](../Utter/App/UtterApp.swift) (`@main`), which attaches `UtterAppDelegate` (`NSApplicationDelegate`). `UtterAppDelegate` instantiates [`AppModel`](../Utter/App/AppModel.swift) and calls `model.start()` in `applicationDidFinishLaunching` (skipped when `AppModel.isRunningTests` is true).

```mermaid
flowchart LR
    HM["HotkeyMonitor (CGEventTap)"] -->|"start / stop / cancel"| DP["DictationPipeline"]
    DP -->|"onBuffer (live)"| AR["AudioRecorder / AudioWriter"]
    AR -->|"1024-frame buffers"| TE["SelectedTranscriptionEngine"]
    TE -->|"Apple live (default)"| AS["AppleSpeechTranscriptionEngine"]
    TE -->|"Cloud / opt-in fallback"| CC["ChunkedCloudTranscriptionEngine"]
    CC -->|"POST base64 WAV JSON"| ORT["OpenRouterTranscriptionEngine"]
    TE -->|"raw transcript"| DP
    DP -->|"English / non-English check"| CE["SelectedCleanupEngine"]
    CE -->|"On-device"| AFM["AppleFoundationModelsCleanupEngine"]
    CE -->|"Cloud / non-English"| ORC["OpenRouterCleanupEngine"]
    CE -->|"cleaned text"| DR["DictionaryReplacer (Trie)"]
    DR -->|"final text"| TI["TextInserter (Cmd+V)"]
    TI -->|"onPaste"| PDS["PersonalDataStore (SwiftData)"]
    DP -.->|"state & level"| OV["RecordingOverlay (NSPanel)"]
```

## Modules and Ownership

Paths below are relative to [`Utter/`](../Utter):

| Folder | Responsibility |
| --- | --- |
| [`App/`](../Utter/App) | `UtterApp` scenes/menu, `UtterAppDelegate` bounded shutdown, `AppModel` composition, `OnboardingState`, `PermissionManager` adaptive TCC polling, and `SettingsWindowPresenter` / `WindowActivationCoordinator` |
| [`Pipeline/`](../Utter/Pipeline) | `DictationPipeline` state machine, generation tokens, language/short-transcript gating (`NLLanguageRecognizer`), latency tracking, and shutdown coordination |
| [`Hotkey/`](../Utter/Hotkey) | Pure `HotkeyGesture` clock-driven reducer and `HotkeyMonitor` listen-only `CGEventTap` adapter |
| [`Audio/`](../Utter/Audio) | `AudioRecorder` per-session `AVAudioEngine` lifecycle, hot-swap observation, `AudioWriter` serial conversion/metering, zero-disk local path, and temporary WAV barrier |
| [`Transcription/`](../Utter/Transcription) | `TranscriptionEngine` protocol, `OpenRouterConnectionWarmer`, `OpenRouterNetwork` ephemeral session, `AppleSpeechTranscriptionEngine` standby analyzer & SIMD converter, `SelectedTranscriptionEngine` routing, `CloudAudioChunker` (vDSP), `ChunkedCloudTranscriptionEngine`, and `SpeechLocaleReservations` |
| [`Cleanup/`](../Utter/Cleanup) | `CleanupEngine` protocol and `DictationContext`; [`AI/`](../Utter/Cleanup/AI) contains `AppleFoundationModelsCleanupEngine`, `OpenRouterCleanupEngine`, `SelectedCleanupEngine`, `TimedCleanupEngine`, `CleanupPromptBuilder`, `TonePreset`, `CleanupSettings`, and `CleanupSettingsView` |
| [`Dictionary/`](../Utter/Dictionary) | `DictionaryEntry` model, bounded `DictionaryHints`, Unicode-aware case-insensitive Trie `DictionaryReplacer`, and `DictionaryView` |
| [`History/`](../Utter/History) | `PersonalDataStore` incremental SwiftData store, `PersonalDataConfiguration` (`0600` + backup exclusion), `DictationRecord`, `HistorySettings`, `HistoryView`, and `PersonalDataSettingsView` |
| [`Insertion/`](../Utter/Insertion) | `TextInserter` frontmost fast-path activation, cached layout-aware `Cmd+V` keycode, multi-item `PasteboardSnapshot`, and detached tracked clipboard restoration |
| [`Settings/`](../Utter/Settings) | `AppSettings` UserDefaults preferences, `FileAPIKeyStorage` / `APIKeyStore` (`0600` cached plaintext key), `OpenRouterKeyTest`, `OpenRouterKeyView`, and unified `SettingsView` (`Utter Settings`, `⌘,`) |
| [`UI/`](../Utter/UI) | `PermissionsView`, `SpeechAssetsView`, `AboutView`, and lazy non-activating `RecordingOverlay` (`OverlayView` + isolated `LevelMeterView`) |

[`AppModel`](../Utter/App/AppModel.swift) wires all dependencies using a dedicated ephemeral HTTP/2 `URLSession` (`OpenRouterNetwork.makeSession()`), configures `AudioRecorder.shouldRecordToFile` and `preferredLiveFormat`, isolates `UserDefaults`, support directories, in-memory `ModelContainer` instances, window presentation, prewarm tasks, and global event taps under `AppModel.isRunningTests`, and opens `Utter Settings` automatically on first launch, after permission relaunches, or when required permissions are missing. Launch at login uses `SMAppService.mainApp`.

## Pipeline State, Concurrency, and Lifetime

[`DictationPipeline`](../Utter/Pipeline/DictationPipeline.swift) owns:

```text
idle → recording → transcribing → cleaning → inserting → idle
                                  (optional)
failure → error(message)
cancel  → idle
```

- **Start (`start(hints:)`):** Accepts `.idle` or `.error`, captures the frontmost app's bundle ID, name, process ID, and cached dictionary hints (short-circuiting `NSApp.keyWindow`/responder inspection unless Utter itself is frontmost), rejects self-dictation outside a focused **Try Dictation** field (and never allows `NSSecureTextField`), connects the live buffer handler, starts capture, pre-warms transcription and context-aware cleanup (`cleanup.prewarm(context:)`), and schedules a 600-second automatic stop.
- **Stop (`stop()`):** Stops the recorder and drains its audio queue before transcription finalization. Empty text reports `"No speech was detected"`. `requiresEnglishTranslation(_:)` runs once per dictation using a pure-ASCII fast path, a single non-ASCII scalar scan, and a shared locked `NLLanguageRecognizer` (capped at 40 non-filler words); its result propagates via `DictationContext.needsEnglishTranslation` so cleanup does not re-evaluate it.
- **Cleanup Gating:** Short English space-delimited transcripts (≤ 3 words outside `.code` tone) or English transcripts with cleanup `Off` bypass AI cleanup and apply dictionary replacements. Non-English or mixed-language transcripts never skip as short transcripts and enter cleaning even when cleanup is `Off` so they translate to English when an engine is available. Empty, errored, timed-out, or missing-key cleanup falls back to raw text **with** dictionary replacements applied (`postprocess(raw)`), logging errors without transcript text.
- **Commit & Cancellation:** Prepared text becomes `lastTranscript` before insertion so it remains copyable on paste failure. Once `TextInserter` dispatches `Cmd+V` (`onPaste`), `committedGeneration` locks in the completion so a post-paste `Esc` does not drop `onCompleted` (history save, onboarding completion, and notices). Each recording carries a generation `UUID`: pre-paste cancellation invalidates late responses, cancels tasks and streams, stops capture, and returns to `.idle`. Temporary WAV files are deleted in `defer` (retaining `removeFile` independently of `self`).
- **Shutdown:** `UtterAppDelegate.applicationShouldTerminate` bounds `model.shutdown()` with a 2-second watchdog. `shutdown()` stops permission polling and hotkeys, cancels active pipeline work, awaits tracked tasks, awaits `inserter.waitForPendingRestore()`, and invalidates the dedicated `URLSession`.

## Hotkey Gesture Reducer and Permissions Polling

[`HotkeyGesture`](../Utter/Hotkey/HotkeyGesture.swift) is a pure clock-driven reducer:

- Hold ≥ **150 ms** starts recording; release stops.
- Double-tap within **350 ms** starts locked recording; a later press stops.
- Extra modifiers on any preset or any non-Esc `keyDown` before lock aborts armed/held gestures so shortcuts (`Right Option + Arrow`, `Fn + Up/Down`, `Ctrl + Option + Arrow`, `Modifier + Esc`) never trigger dictation.
- Unmodified, non-repeating **Esc** (`keyCode == 53`) cancels only active pre-paste work, preserving idle notices and error banners.
- After `reset()`, a physically held hotkey modifier requires full release before re-arming.

[`HotkeyMonitor`](../Utter/Hotkey/HotkeyMonitor.swift) installs a **listen-only** `.cgSessionEventTap` for `flagsChanged` and `keyDown`, scheduling a one-shot timer only while waiting for the hold threshold (zero idle timer wakeups). If macOS disables the tap (`.tapDisabledByTimeout` / `.tapDisabledByUserInput`), it re-enables the tap and cancels only if `.recording` is active.

[`PermissionManager`](../Utter/App/PermissionManager.swift) polls Microphone, Accessibility, Input Monitoring, and tap availability at **1 s** (`tolerance = 0.25 s`) while `!ready` and backs off to **60 s** (`tolerance = 15 s`) once `ready` is true, refreshing immediately on `NSApplication.didBecomeActiveNotification`. All four `@Observable` properties are diff-guarded so unchanged checks emit zero SwiftUI invalidations.

## Audio Capture and Temporary Files

[`AudioRecorder`](../Utter/Audio/AudioRecorder.swift) creates a fresh `AVAudioEngine` per recording, validates input/output bus formats, installs a **1,024-frame** tap, and observes `.AVAudioEngineConfigurationChange` to recover across Bluetooth HFP or device switches or terminate cleanly via `onInterruption` on microphone disconnect.

`AudioWriter` copies tap buffers with clamped byte counts onto a serial `.userInitiated` queue and computes microphone levels via Accelerate (`vDSP_rmsqv`), throttled to ~20 Hz (`50 ms` interval, `0.015` minimum delta) before updating `RecordingOverlay`:

- **Purely local on-device mode** (`sttEngine == .onDevice` without active cloud fallback): skips creating and writing a temporary WAV file on disk, and converts hardware audio once directly into `AppleSpeechTranscriptionEngine`'s cached preferred format when available.
- **Cloud STT or opt-in cloud fallback:** converts to mono 16 kHz Float32 for live consumers and writes 16-bit signed little-endian PCM WAV (~1.92 MB/min, up to ~19.2 MB at the 10-minute limit) to `utter-<UUID>.wav` in `FileManager.default.temporaryDirectory`.

`stop()` drains queued writes and flushes converter tails before returning; `cancel()` drains and unlinks asynchronously off `@MainActor`.

## Transcription Engines

[`TranscriptionEngine`](../Utter/Transcription/TranscriptionEngine.swift) defines `beginRecording(hints:)`, `transcribe(audioURL:hints:)`, `cancelRecording()`, `prewarm()`, and `preferredLiveAudioFormat`.

### Apple Live Speech (`SelectedTranscriptionEngine` + `AppleSpeechTranscriptionEngine`)

- [`SelectedTranscriptionEngine`](../Utter/Transcription/SelectedTranscriptionEngine.swift) defaults to Apple live speech using a per-recording bounded `RecordingAudioStream` (`1,024` buffers; overflow throws rather than silently dropping speech).
- [`AppleSpeechTranscriptionEngine`](../Utter/Transcription/AppleSpeechTranscriptionEngine.swift) caches locale availability and preferred audio formats (`bestAvailableAudioFormat(compatibleWith:considering:)`), proactively pre-prepares a standby `SpeechAnalyzer` (`prepareToAnalyze(in:)`, `.userInitiated` priority, `.processLifetime` model retention) at launch (when permissions are ready), on recording start, and immediately after each transcription, and runs live buffer conversion plus `transcriber.results` consumption off `@MainActor`.
- `SpeechAudioConverter` provides a zero-copy pass-through when formats match and a SIMD Accelerate (`vDSP_vclip`, `vDSP_vsmul`, `vDSP_vfixr16`) fast path for same-rate mono Float32 → Int16 conversion.
- When Apple speech is `.ready` and hears silence (`""`), Utter returns `""` locally (`"No speech was detected"`) and never uploads to OpenRouter. Cloud fallback (`AppSettings.cloudFallbackEnabled`) defaults to `false`; only when explicitly enabled with a saved key do missing assets, unsupported locales, or non-cancellation errors emit an overlay notice and upload the completed WAV to OpenRouter.
- [`SpeechLocaleReservations`](../Utter/Transcription/SpeechLocaleReservations.swift) serializes downloads, reclaims unused reserved locales when Apple's slot limit is reached, protects active recordings, and discards standby analyzers before downloads.

### Cloud Chunking and OpenRouter Transport

- [`ChunkedCloudTranscriptionEngine`](../Utter/Transcription/ChunkedCloudTranscriptionEngine.swift) snapshots `sttModel` and `sttLanguage` at recording start and streams 16 kHz mono buffers off `@MainActor` into [`CloudAudioChunker`](../Utter/Transcription/CloudAudioChunker.swift) without intermediate `[Float]` copies.
- `CloudAudioChunker` processes 10 ms (`160`-sample) RMS windows with Accelerate (`vDSP_vclip`, `vDSP_rmsqv`, `vDSP_vsmul`, `vDSP_vfixr16`), adapts its silence threshold between `-38.4 dBFS` and `-27 dBFS`, closes chunks on ≥ 350 ms quiet after ≥ 2 s of speech (or at 15 s max), drops pure-silence tails on `finish()`, and pads short speech tails to `0.15 s` (`2,400` samples) into pre-sized `PCMChunkWAV` buffers.
- At most **two** mid-stream uploads run concurrently; the final post-release tail chunk (`finished == true`) bypasses the mid-stream cap so release never stalls an extra round-trip behind earlier chunks. `ChunkTranscriptJoiner` joins chunks in recording order without inserting spaces between CJK/Thai characters and strips up to 8 overlapping boundary words. Transient chunk errors retry the complete WAV once; permanent HTTP 401/402/403 errors and cancellations abort immediately.
- [`OpenRouterTranscriptionEngine`](../Utter/Transcription/TranscriptionEngine.swift) reads files, streams raw base64 UTF-8 audio bytes directly into pre-sized JSON request bodies, posts to `/api/v1/audio/transcriptions` (120 s timeout) on the dedicated ephemeral HTTP/2 `URLSession`, and decodes responses in a single pass—all off `@MainActor`. For `openai/` and `groq/` models, `OpenRouterRequestBuilder.transcription` sends `englishPrompt` plus bounded dictionary vocabulary via `provider.options`.
- `OpenRouterConnectionWarmer` coalesces `HEAD /api/v1/models` pre-warms (25 s per-session cooldown, weak session tracking, 4 s timeout, no payload) across STT and cleanup engines, running only when a cloud STT/fallback or cloud cleanup path is enabled with a saved key.

## AI Cleanup, Prompting, and Tone

- [`CleanupSettings`](../Utter/Cleanup/AI/CleanupSettings.swift) short-circuits on warm launches when `cleanup.engine` is already saved. Fresh installs default to **On-device** when `SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)` is `.available` and supports the current locale, and **Off** otherwise.
- [`AppleFoundationModelsCleanupEngine`](../Utter/Cleanup/AI/AppleFoundationModelsCleanupEngine.swift) shares one `SystemLanguageModel`, retains a tone- and spellings-keyed `LanguageModelSession` pre-warmed via `prewarm(promptPrefix:)` during recording, consumes each warmed session once off `@MainActor` with greedy sampling (`GenerationOptions(samplingMode: .greedy, maximumResponseTokens:)`) to prevent cross-dictation leakage, immediately pre-warms a fresh replacement session, and rejects transcripts > `8,000` characters against the 4,096-token context window.
- [`OpenRouterCleanupEngine`](../Utter/Cleanup/AI/OpenRouterCleanupEngine.swift) runs request serialization, `/api/v1/chat/completions` POST (`stream: false`, `provider: {"sort":"latency"}`, `temperature: 0` and `reasoning: {"enabled":false}` on non-reasoning models), response decoding (`finish_reason == "stop"` required), and model catalog fetching/sorting off `@MainActor`.
- [`SelectedCleanupEngine`](../Utter/Cleanup/AI/SelectedCleanupEngine.swift) routes non-English transcripts (using `DictationContext.needsEnglishTranslation`) to OpenRouter whenever a key is saved—even under `On-device` or `Off`—and falls back to OpenRouter if `On-device` errors or leaves non-Latin script. [`TimedCleanupEngine`](../Utter/Cleanup/AI/TimedCleanupEngine.swift) enforces a **4-second** non-blocking deadline.
- [`CleanupPromptBuilder`](../Utter/Cleanup/AI/CleanupPromptBuilder.swift) instructs editing and English translation without summarization or executing dictated commands, delimits hints and transcripts with collision-free `<UTTER_DATA*_...>` markers, exposes `promptPrefix` for on-device KV-cache prewarming, and strips echoed wrapper tags. [`TonePreset`](../Utter/Cleanup/AI/TonePreset.swift) maps bundle IDs (with UserDefaults overrides) to `Casual`, `Formal`, `Code`, or `Neutral`.

## Dictionary Matching, Persistence, and UI State

- [`DictionaryHints`](../Utter/Dictionary/DictionaryHints.swift) bounds preferred output spellings (`replacement ?? term`) to **50 terms**, **64 chars/term**, and **1,024 chars total**.
- [`DictionaryReplacer`](../Utter/Dictionary/DictionaryReplacer.swift) compiles rules into a Unicode-aware case-insensitive Trie (`DictionaryReplacer.Compiled`, with a 128-entry ASCII root dispatch table and pure-ASCII / mixed-Unicode fast paths) cached in `PersonalDataStore`. It matches equivalently across NFC/NFD, curly/straight apostrophes, and whitespace; lazily skips URL (`://`) and email (`@`) regexes when absent; protects code tokens/paths/flags and supports CJK/Japanese/Thai script boundaries; prioritizes longest match then dictionary order via O(C log C) binary-searched non-overlapping intervals; and builds the output string in one forward pass.
- [`PersonalDataStore`](../Utter/History/PersonalDataStore.swift) owns the SwiftData container at `~/Library/Application Support/com.rajashekar.utter/PersonalData.store` (`0700` directory, `0600` store/`-wal`/`-shm`, `isExcludedFromBackup = true` via conditional checks in [`PersonalDataConfiguration`](../Utter/History/PersonalDataConfiguration.swift)). Writes update `entries`/`records` incrementally (`entriesVersion`/`recordsVersion`) and rebuild cached `hints` and `DictionaryReplacer.Compiled` only on dictionary edits. Retention checks run in O(1) against newest-first `records`. `clearHistory()`, retention `Off`, and explicit `prune()` execute synchronous `PRAGMA wal_checkpoint(TRUNCATE); VACUUM;`; single-record deletion and completion-time expiry compact asynchronously off `@MainActor`.
- [`FileAPIKeyStorage` / `APIKeyStore`](../Utter/Settings/APIKeyStore.swift) strips whitespace/newlines, writes `openrouter-key` atomically (`0600`, backup-excluded, `O_NOFOLLOW`), and caches successful reads in memory while retrying transient failures. See [SECURITY.md](../SECURITY.md).
- **UI Rendering:** [`RecordingOverlay`](../Utter/UI/RecordingOverlay.swift) lazily allocates its non-activating `NSPanel`, isolates `LevelMeterView` so 20 Hz metering never recomposes `.regularMaterial`, and guards `presentPanel()` when already visible. [`HistoryView`](../Utter/History/HistoryView.swift) (with cached-day-bound `DictationRecord.groupedByDay`), [`DictionaryView`](../Utter/Dictionary/DictionaryView.swift), [`SettingsView`](../Utter/Settings/SettingsView.swift), and [`CleanupSettingsView`](../Utter/Cleanup/AI/CleanupSettingsView.swift) cache derived filtered/partitioned state, and [`SpeechAssetsView`](../Utter/UI/SpeechAssetsView.swift) / `CleanupSettingsView` gate `didBecomeActiveNotification` refreshes on Settings visibility.

## Clipboard Insertion and Restoration

[`TextInserter`](../Utter/Insertion/TextInserter.swift) checks Accessibility permission and target process liveness. When `NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processID`, it skips activation and proceeds with **0 ms** delay; otherwise it activates the target and listens for `NSWorkspace.didActivateApplicationNotification` (bounded at 200 ms). Before pasting, it flushes any pending restoration from an earlier dictation so rapid re-dictations never snapshot a previous transcript, captures a `PasteboardSnapshot` (tolerating auxiliary `nil`-data promised UTIs alongside valid data), writes the transcript tagged with `org.nspasteboard.TransientType` and `org.nspasteboard.AutoGeneratedType`, resolves the `"v"` keycode from `PasteKeyCodeCache` (invalidated on `kTISNotifySelectedKeyboardInputSourceChanged`), and posts `Cmd+V`. `insert(...)` returns immediately after `onPaste()`, while the tracked `PendingPasteboardRestore` restores the snapshot 350 ms later only if `changeCount` is unchanged and is awaited by `shutdown()`.

## Build, Packaging, and Generated Artifacts

- **Source of truth:** [project.yml](../project.yml), [Config.xcconfig](../Config.xcconfig), [Utter/App/Info.plist](../Utter/App/Info.plist), [Utter/App/Utter.entitlements](../Utter/App/Utter.entitlements).
- **Generated / gitignored outputs:** `Utter.xcodeproj/`, `DerivedData/`, `dist/`, `*.dmg`, `signing.xcconfig`.
- **Installer & Release scripts:** [`install.sh`](../install.sh), [`scripts/make-dmg.sh`](../scripts/make-dmg.sh), [`scripts/test-dmg.sh`](../scripts/test-dmg.sh), [`scripts/test-install.sh`](../scripts/test-install.sh), [`scripts/select-ci-xcode.sh`](../scripts/select-ci-xcode.sh); documented in [scripts/README.md](../scripts/README.md).

## Verification Boundaries

**Automated coverage ([`UtterTests/`](../UtterTests)):** Swift Testing suites with injected clocks, engines, synthetic audio, isolated temp/in-memory stores, and private pasteboards cover hotkey gestures/chords/Esc, audio format conversion/hot-swap/zero-disk mode, pipeline lifetime and post-paste commit, Apple silence vs. opt-in fallback and locale reservations, cloud chunking/concurrency/tail bypass/retry/CJK joining, OpenRouter request encoding/error decoding/catalogs/warmer coalescing, cleanup deadlines/prompt security/tones/warm-launch migration, Unicode/CJK/code-safe Trie dictionary matching and hints, `0600` store hardening, synchronous WAL scrubbing, retention, key-file permissions/caching, adaptive permission polling, non-blocking paste restoration, and subsystem benchmarks (`PerformanceTests.swift`). Shell suites (`shellcheck`, `scripts/test-install.sh`, `scripts/test-dmg.sh`) cover installation and Release DMG signature/entitlement checks.

**Unverified without human / live-hardware testing:** Real microphone acoustic capture and Bluetooth HFP switching, macOS TCC prompt flows and ad-hoc signature permission renewal, live Apple `SpeechAnalyzer` asset downloads and end-to-end recognition latency, live Apple Intelligence (`FoundationModels`) KV-cache inference speed, live OpenRouter network calls, and synthetic `Cmd+V` pasting into third-party target applications.
