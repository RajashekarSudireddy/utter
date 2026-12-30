# Utter Architecture

Utter is an unsandboxed native macOS 26+ (Apple Silicon) menu-bar hold-to-talk dictation application powered by a compiled **Blood (`blood 0.0.28`) static core (`libutter_core.a`)** and a thin native macOS Swift shell (SwiftUI, AppKit, AVFoundation, Speech, FoundationModels, NaturalLanguage, and SwiftData), with zero third-party runtime dependencies. [project.yml](../project.yml) is the XcodeGen source of truth (`SWIFT_STRICT_CONCURRENCY: complete`, `ARCHS: arm64`, `MACOSX_DEPLOYMENT_TARGET: 26.0`, linking `-lutter_core` via a pre-build script). `LSUIElement` hides the Dock icon while no regular window is open. Release builds enable Hardened Runtime with `com.apple.security.device.audio-input` and set `CODE_SIGN_INJECT_BASE_ENTITLEMENTS: NO` so `com.apple.security.get-task-allow` is never embedded in shipped binaries.

## Why a Thin Native macOS 26 Swift Shell Remains

All portable domain logic, DSP/WAV chunking, Unicode/CJK Trie dictionary replacement, cleanup prompting/classification, OpenRouter JSON protocol handling, and core state machines live in Blood ([`blood/`](../blood)). A thin native Swift shell remains around the Blood static library for three hard platform and security reasons:

- **Swift-only macOS 26 AI frameworks:** `Speech.SpeechAnalyzer` and `FoundationModels` expose zero C or Objective-C headers in the macOS 26 SDK and can only be called from Swift.
- **Native UI and persistence frameworks:** `SwiftUI` and `SwiftData` (`PersonalData.store`) require Swift, alongside macOS hardware/event/clipboard adapters (`AVAudioEngine`, `CGEventTap`, `NSPasteboard`, `NLLanguageRecognizer`, `SMAppService`).
- **Audited system TLS:** Apple `URLSession` is retained for all HTTPS transport to OpenRouter because Blood `0.0.28` marks its `tls` / `http.tls` packages as early pre-alpha and unaudited.

## Runtime Entrypoint and End-to-End Flow

Execution starts at [`UtterApp`](../Utter/App/UtterApp.swift) (`@main`), which attaches `UtterAppDelegate` (`NSApplicationDelegate`). `UtterAppDelegate` instantiates [`AppModel`](../Utter/App/AppModel.swift) and calls `model.start()` in `applicationDidFinishLaunching` (skipped when `AppModel.isRunningTests` is true).

```mermaid
flowchart LR
    subgraph Shell["Native macOS 26 Swift Shell (Utter/)"]
        HM["HotkeyMonitor (CGEventTap)"] -->|"start / stop / cancel"| DP["DictationPipeline"]
        DP -->|"onBuffer (live)"| AR["AudioRecorder / AudioWriter"]
        AR -->|"1024-frame buffers"| TE["SelectedTranscriptionEngine"]
        TE -->|"Apple live (default)"| AS["AppleSpeechTranscriptionEngine"]
        TE -->|"Cloud / opt-in fallback"| CC["ChunkedCloudTranscriptionEngine"]
        CC -->|"HTTPS TLS (URLSession)"| ORT["OpenRouterTranscriptionEngine"]
        TE -->|"raw transcript"| DP
        DP -->|"English / non-English check"| CE["SelectedCleanupEngine"]
        CE -->|"On-device"| AFM["AppleFoundationModelsCleanupEngine"]
        CE -->|"Cloud / non-English"| ORC["OpenRouterCleanupEngine"]
        CE -->|"cleaned text"| DR["DictionaryReplacer"]
        DR -->|"final text"| TI["TextInserter (Cmd+V)"]
        TI -->|"onPaste"| PDS["PersonalDataStore (SwiftData)"]
        DP -.->|"state & level"| OV["RecordingOverlay (NSPanel)"]
    end

    subgraph Core["Blood 0.0.28 Static Core (libutter_core.a via UtterCoreBridge)"]
        BC["utter_core C ABI (83 utter_* + 5 utter_rt_* symbols)"]
        PKGS["utter_hotkey · utter_dictionary · utter_audio · utter_cleanup · utter_openrouter · utter_state"]
        BC --- PKGS
    end

    HM -.->|"gesture reducer"| BC
    AR -.->|"meter / PCM16"| BC
    CC -.->|"chunker / WAV / joiner"| BC
    ORT -.->|"JSON & status"| BC
    CE -.->|"prompts / tone / JSON"| BC
    DR -.->|"Unicode Trie & hints"| BC
    DP -.->|"state & retention"| BC
```

## Blood Core (`blood/`) and C ABI Bridge

The Blood workspace ([`blood/workspace.blood`](../blood/workspace.blood), toolchain `0.0.28`) contains **7 packages**, **153/153 passing Blood tests** (`blood check`, `blood test --release`), and **zero `std.Unsafe`**:

| Package | Path | Responsibility |
| --- | --- | --- |
| `utter_hotkey` | [`blood/hotkey/`](../blood/hotkey) | Clock-driven `HotkeyGesture` reducer (150 ms hold, 350 ms double-tap lock, chord/modifier abort, Esc cancel) and preset titles |
| `utter_dictionary` | [`blood/dictionary/`](../blood/dictionary) | Bounded `DictionaryHints` (50 terms, 64 chars/term, 1,024 chars total) and Unicode-aware NFC/NFD case-insensitive Trie replacer with protected URL/email/code/CJK boundaries |
| `utter_audio` | [`blood/audio/`](../blood/audio) | Adaptive RMS `CloudAudioChunker`, `PCMChunkWAV` 16-bit LE WAV encoder, `ChunkTranscriptJoiner` (overlap dedup & CJK spacing), RMS metering, and Float32→Int16 PCM conversion |
| `utter_cleanup` | [`blood/cleanup/`](../blood/cleanup) | `TonePreset` resolution and instructions, `CleanupPromptBuilder` (system/user/prefix prompts & output tag sanitizer), non-Latin/short-transcript/language-probe classifiers, and slow/reasoning model classifiers |
| `utter_openrouter` | [`blood/openrouter/`](../blood/openrouter) | OpenRouter STT/cleanup/key JSON request builders (including base64 audio framing), response & model-catalog decoders, HTTP status validators, endpoint host/scheme validator, and API key normalization |
| `utter_state` | [`blood/state/`](../blood/state) | `DictationPipeline` core phase/generation/commit/shutdown state machine, latency formatter, `APIKeyStore` key normalization, `HistoryRetention` cutoff math, and `SpeechLocaleReservations` eviction/locking state |
| `utter_core` | [`blood/cabi/`](../blood/cabi) | Static library C ABI facade exporting **83 `utter_*` functions** and **5 `utter_rt_*` runtime symbols** (`--rt-prefix utter_rt`) |

- **Build & Caching:** [`scripts/build-blood-core.sh`](../scripts/build-blood-core.sh) compiles `utter_core` (`--release --emit staticlib --emit-header --rt-prefix utter_rt`) into `~/Library/Caches/utter-blood/release/libutter_core.a` (cached outside Desktop/iCloud and overrideable via `UTTER_BLOOD_OUT_DIR`) and syncs the generated header to [`Utter/Core/UtterCore.h`](../Utter/Core/UtterCore.h) only when contents change.
- **Bridge & Memory/Thread Safety ([`Utter/Core/UtterCoreBridge.swift`](../Utter/Core/UtterCoreBridge.swift)):**
  - Registers each calling OS thread lazily once via `pthread_key_t` → `utter_rt_thread_enter()`.
  - Uses an inline caller-allocated stack buffer (`withUnsafeTemporaryAllocation`) for fast returns, falling back automatically to shared overflow handles (`utter_buf_len`, `utter_buf_copy`, `utter_buf_free`) when a payload exceeds inline capacity.
  - All stateful Blood handles (compiled dictionary Trie, hotkey reducer, audio chunker, pipeline state, locale reservations, and overflow buffers) are backed by `std.hot.try_box_new_shared` for safe multi-threaded access and freed deterministically via Swift `deinit` wrappers.
  - Multi-value payloads cross the ABI with little-endian length-prefixed binary framing (`blood/cabi/src/buf.blood` ↔ `UtterCoreBridge`).

## Swift Shell Modules and Ownership

Paths below are relative to [`Utter/`](../Utter):

| Folder | Responsibility |
| --- | --- |
| [`Core/`](../Utter/Core) | Generated C header (`UtterCore.h`) and `UtterCoreBridge` (thread entry, inline/overflow buffer marshaling, binary framing, trap/status mapping) |
| [`App/`](../Utter/App) | `UtterApp` scenes/menu, `UtterAppDelegate` bounded shutdown, `AppModel` composition, `OnboardingState`, `PermissionManager` adaptive TCC polling, and `SettingsWindowPresenter` / `WindowActivationCoordinator` |
| [`Pipeline/`](../Utter/Pipeline) | `DictationPipeline` async orchestration over Blood `utter_state_pipeline_*`, `NLLanguageRecognizer` probe evaluation, latency logging, and shutdown coordination |
| [`Hotkey/`](../Utter/Hotkey) | `HotkeyGesture` Swift wrapper over `utter_hotkey_*` and `HotkeyMonitor` listen-only `CGEventTap` adapter |
| [`Audio/`](../Utter/Audio) | `AudioRecorder` per-session `AVAudioEngine` lifecycle, hot-swap observation, `AudioWriter` serial conversion, Blood RMS metering (`utter_audio_meter_level_f32`), zero-disk local path, and temporary WAV barrier |
| [`Transcription/`](../Utter/Transcription) | `TranscriptionEngine` protocol, `OpenRouterConnectionWarmer`, `OpenRouterNetwork` ephemeral TLS session, `AppleSpeechTranscriptionEngine` standby analyzer & `SpeechAudioConverter` (Blood `utter_audio_float32_to_int16`), `SelectedTranscriptionEngine`, `CloudAudioChunker` / `PCMChunkWAV` / `ChunkTranscriptJoiner` (Blood `utter_audio_*`), `ChunkedCloudTranscriptionEngine`, and `SpeechLocaleReservations` (Blood `utter_state_reservations_*`) |
| [`Cleanup/`](../Utter/Cleanup) | `CleanupEngine` protocol and `DictationContext`; [`AI/`](../Utter/Cleanup/AI) contains `AppleFoundationModelsCleanupEngine`, `OpenRouterCleanupEngine`, `SelectedCleanupEngine`, `TimedCleanupEngine`, Blood-backed `CleanupPromptBuilder` & `TonePreset`, `CleanupSettings`, and `CleanupSettingsView` |
| [`Dictionary/`](../Utter/Dictionary) | `DictionaryEntry` SwiftData model, Blood-backed `DictionaryHints` & `DictionaryReplacer.Compiled` (Trie handle), and `DictionaryView` |
| [`History/`](../Utter/History) | `PersonalDataStore` incremental SwiftData store, `PersonalDataConfiguration` (`0600` + backup exclusion), `DictationRecord`, Blood-backed `HistoryRetention` / `HistorySettings`, `HistoryView`, and `PersonalDataSettingsView` |
| [`Insertion/`](../Utter/Insertion) | `TextInserter` frontmost fast-path activation, cached layout-aware `Cmd+V` keycode, multi-item `PasteboardSnapshot`, and detached tracked clipboard restoration |
| [`Settings/`](../Utter/Settings) | `AppSettings` UserDefaults preferences, `FileAPIKeyStorage` / `APIKeyStore` (`0600` cached plaintext key + Blood normalization), Blood-backed `OpenRouterKeyTest` / `OpenRouterEndpoint`, `OpenRouterKeyView`, and unified `SettingsView` (`Utter Settings`, `⌘,`) |
| [`UI/`](../Utter/UI) | `PermissionsView`, `SpeechAssetsView`, `AboutView`, and lazy non-activating `RecordingOverlay` (`OverlayView` + isolated `LevelMeterView`) |

[`AppModel`](../Utter/App/AppModel.swift) wires all dependencies using a dedicated ephemeral HTTP/2 `URLSession` (`OpenRouterNetwork.makeSession()`), configures `AudioRecorder.shouldRecordToFile` and `preferredLiveFormat`, isolates `UserDefaults`, support directories, in-memory `ModelContainer` instances, window presentation, prewarm tasks, and global event taps under `AppModel.isRunningTests`, and opens `Utter Settings` automatically on first launch, after permission relaunches, or when required permissions are missing. Launch at login uses `SMAppService.mainApp`.

## Pipeline State, Concurrency, and Lifetime

[`DictationPipeline`](../Utter/Pipeline/DictationPipeline.swift) delegates phase transitions, generation tokens, post-paste commit tracking, error recovery, and shutdown lock state to Blood (`utter_state_pipeline_*`):

```text
idle → recording → transcribing → cleaning → inserting → idle
                                  (optional)
failure → error(message)
cancel  → idle
```

- **Start (`start(hints:)`):** Accepts `.idle` or `.error`, captures the frontmost app's bundle ID, name, process ID, and cached dictionary hints (short-circuiting `NSApp.keyWindow`/responder inspection unless Utter itself is frontmost), rejects self-dictation outside a focused **Try Dictation** field (and never allows `NSSecureTextField`), connects the live buffer handler, starts capture, allocates a monotonic Blood generation token, pre-warms transcription and context-aware cleanup (`cleanup.prewarm(context:)`), and schedules a 600-second automatic stop.
- **Stop (`stop()`):** Stops the recorder and drains its audio queue before transcription finalization. Empty text reports `"No speech was detected"`. `requiresEnglishTranslation(_:)` runs once per dictation: Blood `utter_cleanup` scans non-ASCII word scalars and extracts up to 40 punctuation-trimmed, non-filler probe words, and Swift evaluates ambiguous ASCII probes with a shared locked `NLLanguageRecognizer`. Its result propagates via `DictationContext.needsEnglishTranslation` so cleanup does not re-evaluate it.
- **Cleanup Gating:** Short English space-delimited transcripts (≤ 3 words outside `.code` tone, evaluated by `utter_cleanup_should_skip_short`) or English transcripts with cleanup `Off` bypass AI cleanup and apply dictionary replacements. Non-English or mixed-language transcripts never skip as short transcripts and enter cleaning even when cleanup is `Off` so they translate to English when an engine is available. Empty, errored, timed-out, or missing-key cleanup falls back to raw text **with** dictionary replacements applied (`postprocess(raw)`), logging errors without transcript text.
- **Commit & Cancellation:** Prepared text becomes `lastTranscript` before insertion so it remains copyable on paste failure. Once `TextInserter` dispatches `Cmd+V` (`onPaste`), `utter_state_pipeline_mark_committed` locks in the completion so a post-paste `Esc` does not drop `onCompleted` (history save, onboarding completion, and notices). Pre-paste cancellation advances the generation token, cancels tasks and streams, stops capture, and returns to `.idle`. Temporary WAV files are deleted in `defer` (retaining `removeFile` independently of `self`).
- **Shutdown:** `UtterAppDelegate.applicationShouldTerminate` bounds `model.shutdown()` with a 2-second watchdog. `shutdown()` stops permission polling and hotkeys, enters Blood shutdown lock, cancels active pipeline work, awaits tracked tasks, awaits `inserter.waitForPendingRestore()`, and invalidates the dedicated `URLSession`.

## Hotkey Gesture Reducer and Permissions Polling

[`HotkeyGesture`](../Utter/Hotkey/HotkeyGesture.swift) wraps Blood's pure clock-driven reducer (`utter_hotkey_*`):

- Hold ≥ **150 ms** starts recording; release stops.
- Double-tap within **350 ms** starts locked recording; a later press stops.
- Extra modifiers on any preset or any non-Esc `keyDown` before lock aborts armed/held gestures so shortcuts (`Right Option + Arrow`, `Fn + Up/Down`, `Ctrl + Option + Arrow`, `Modifier + Esc`) never trigger dictation.
- Unmodified, non-repeating **Esc** (`keyCode == 53`) cancels only active pre-paste work, preserving idle notices and error banners.
- After `reset()`, a physically held hotkey modifier requires full release before re-arming.

[`HotkeyMonitor`](../Utter/Hotkey/HotkeyMonitor.swift) installs a **listen-only** `.cgSessionEventTap` for `flagsChanged` and `keyDown`, scheduling a one-shot timer only while waiting for the hold threshold (zero idle timer wakeups). If macOS disables the tap (`.tapDisabledByTimeout` / `.tapDisabledByUserInput`), it re-enables the tap and cancels only if `.recording` is active.

[`PermissionManager`](../Utter/App/PermissionManager.swift) polls Microphone, Accessibility, Input Monitoring, and tap availability at **1 s** (`tolerance = 0.25 s`) while `!ready` and backs off to **60 s** (`tolerance = 15 s`) once `ready` is true, refreshing immediately on `NSApplication.didBecomeActiveNotification`. All four `@Observable` properties are diff-guarded so unchanged checks emit zero SwiftUI invalidations.

## Audio Capture and Temporary Files

[`AudioRecorder`](../Utter/Audio/AudioRecorder.swift) creates a fresh `AVAudioEngine` per recording, validates input/output bus formats, installs a **1,024-frame** tap, and observes `.AVAudioEngineConfigurationChange` to recover across Bluetooth HFP or device switches or terminate cleanly via `onInterruption` on microphone disconnect.

`AudioWriter` copies tap buffers with clamped byte counts onto a serial `.userInitiated` queue and computes microphone levels via Blood `utter_audio_meter_level_f32`, throttled to ~20 Hz (`50 ms` interval, `0.015` minimum delta) before updating `RecordingOverlay`:

- **Purely local on-device mode** (`sttEngine == .onDevice` without active cloud fallback): skips creating and writing a temporary WAV file on disk, and converts hardware audio once directly into `AppleSpeechTranscriptionEngine`'s cached preferred format when available.
- **Cloud STT or opt-in cloud fallback:** converts to mono 16 kHz Float32 for live consumers and writes 16-bit signed little-endian PCM WAV (~1.92 MB/min, up to ~19.2 MB at the 10-minute limit) to `utter-<UUID>.wav` in `FileManager.default.temporaryDirectory`.

`stop()` drains queued writes and flushes converter tails before returning; `cancel()` drains and unlinks asynchronously off `@MainActor`.

## Transcription Engines

[`TranscriptionEngine`](../Utter/Transcription/TranscriptionEngine.swift) defines `beginRecording(hints:)`, `transcribe(audioURL:hints:)`, `cancelRecording()`, `prewarm()`, and `preferredLiveAudioFormat`.

### Apple Live Speech (`SelectedTranscriptionEngine` + `AppleSpeechTranscriptionEngine`)

- [`SelectedTranscriptionEngine`](../Utter/Transcription/SelectedTranscriptionEngine.swift) defaults to Apple live speech using a per-recording bounded `RecordingAudioStream` (`1,024` buffers; overflow throws rather than silently dropping speech).
- [`AppleSpeechTranscriptionEngine`](../Utter/Transcription/AppleSpeechTranscriptionEngine.swift) caches locale availability and preferred audio formats (`bestAvailableAudioFormat(compatibleWith:considering:)`), proactively pre-prepares a standby `SpeechAnalyzer` (`prepareToAnalyze(in:)`, `.userInitiated` priority, `.processLifetime` model retention) at launch (when permissions are ready), on recording start, and immediately after each transcription, and runs live buffer conversion plus `transcriber.results` consumption off `@MainActor`.
- `SpeechAudioConverter` provides a zero-copy pass-through when formats match and a direct Blood `utter_audio_float32_to_int16` fast path for same-rate mono Float32 → Int16 conversion.
- When Apple speech is `.ready` and hears silence (`""`), Utter returns `""` locally (`"No speech was detected"`) and never uploads to OpenRouter. Cloud fallback (`AppSettings.cloudFallbackEnabled`) defaults to `false`; only when explicitly enabled with a saved key do missing assets, unsupported locales, or non-cancellation errors emit an overlay notice and upload the completed WAV to OpenRouter.
- [`SpeechLocaleReservations`](../Utter/Transcription/SpeechLocaleReservations.swift) delegates install serialization, active-recording protection, and eviction candidate selection to Blood (`utter_state_reservations_*`), and discards standby analyzers before downloads.

### Cloud Chunking and OpenRouter Transport

- [`ChunkedCloudTranscriptionEngine`](../Utter/Transcription/ChunkedCloudTranscriptionEngine.swift) snapshots `sttModel` and `sttLanguage` at recording start and streams 16 kHz mono buffers off `@MainActor` into [`CloudAudioChunker`](../Utter/Transcription/CloudAudioChunker.swift) without intermediate `[Float]` copies.
- `CloudAudioChunker` delegates to Blood `utter_audio_chunker_*`: it processes 10 ms (`160`-sample) RMS windows, adapts its silence threshold between `-38.4 dBFS` and `-27 dBFS`, closes chunks on ≥ 350 ms quiet after ≥ 2 s of speech (or at 15 s max), drops pure-silence tails on `finish()`, and pads short speech tails to `0.15 s` (`2,400` samples) into `PCMChunkWAV` buffers (`utter_audio_encode_pcm16_wav`).
- At most **two** mid-stream uploads run concurrently; the final post-release tail chunk (`finished == true`) bypasses the mid-stream cap so release never stalls an extra round-trip behind earlier chunks. `ChunkTranscriptJoiner` (`utter_audio_join_transcripts`) joins chunks in recording order without inserting spaces between CJK/Thai characters and strips up to 8 overlapping boundary words. Transient chunk errors retry the complete WAV once; permanent HTTP 401/402/403 errors and cancellations abort immediately.
- [`OpenRouterTranscriptionEngine`](../Utter/Transcription/TranscriptionEngine.swift) reads files off `@MainActor`, builds base64 JSON request bodies and decodes responses/catalogs in Blood (`utter_openrouter_*`), and executes HTTPS POST requests to `/api/v1/audio/transcriptions` (120 s timeout) on Apple's dedicated ephemeral HTTP/2 `URLSession`. For `openai/` and `groq/` models, `OpenRouterRequestBuilder.transcription` sends `englishPrompt` plus bounded dictionary vocabulary via `provider.options`.
- `OpenRouterConnectionWarmer` coalesces `HEAD /api/v1/models` pre-warms (25 s per-session cooldown, weak session tracking, 4 s timeout, no payload) across STT and cleanup engines, running only when a cloud STT/fallback or cloud cleanup path is enabled with a saved key.

## AI Cleanup, Prompting, and Tone

- [`CleanupSettings`](../Utter/Cleanup/AI/CleanupSettings.swift) short-circuits on warm launches when `cleanup.engine` is already saved. Fresh installs default to **On-device** when `SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)` is `.available` and supports the current locale, and **Off** otherwise.
- [`AppleFoundationModelsCleanupEngine`](../Utter/Cleanup/AI/AppleFoundationModelsCleanupEngine.swift) shares one `SystemLanguageModel`, retains a tone- and spellings-keyed `LanguageModelSession` pre-warmed via `prewarm(promptPrefix:)` during recording, consumes each warmed session once off `@MainActor` with greedy sampling (`GenerationOptions(samplingMode: .greedy, maximumResponseTokens:)`) to prevent cross-dictation leakage, immediately pre-warms a fresh replacement session, and rejects transcripts > `8,000` characters against the 4,096-token context window.
- [`OpenRouterCleanupEngine`](../Utter/Cleanup/AI/OpenRouterCleanupEngine.swift) delegates JSON request construction (`/api/v1/chat/completions`, `stream: false`, `provider: {"sort":"latency"}`, `temperature: 0` and `reasoning: {"enabled":false}` on non-reasoning models), response decoding (`finish_reason == "stop"` required), and model catalog filtering/classification to Blood (`utter_openrouter_*`, `utter_cleanup_*`), executing TLS transport off `@MainActor` on Apple's ephemeral `URLSession`.
- [`SelectedCleanupEngine`](../Utter/Cleanup/AI/SelectedCleanupEngine.swift) routes non-English transcripts (using `DictationContext.needsEnglishTranslation`) to OpenRouter whenever a key is saved—even under `On-device` or `Off`—and falls back to OpenRouter if `On-device` errors or leaves non-Latin script. [`TimedCleanupEngine`](../Utter/Cleanup/AI/TimedCleanupEngine.swift) enforces a **4-second** non-blocking deadline.
- [`CleanupPromptBuilder`](../Utter/Cleanup/AI/CleanupPromptBuilder.swift) and [`TonePreset`](../Utter/Cleanup/AI/TonePreset.swift) wrap Blood `utter_cleanup_*` to instruct editing and English translation without summarization or executing dictated commands, delimit hints and transcripts with collision-free `<UTTER_DATA*_...>` markers, expose `promptPrefix` for on-device KV-cache prewarming, strip echoed wrapper tags, and resolve per-app tone presets (`Casual`, `Formal`, `Code`, `Neutral`).

## Dictionary Matching, Persistence, and UI State

- [`DictionaryHints`](../Utter/Dictionary/DictionaryHints.swift) delegates to `utter_dictionary_bounded_hints` to bound preferred output spellings (`replacement ?? term`) to **50 terms**, **64 chars/term**, and **1,024 chars total**.
- [`DictionaryReplacer`](../Utter/Dictionary/DictionaryReplacer.swift) delegates to Blood `utter_dictionary` (`utter_dictionary_compile`, `utter_dictionary_replace`, `utter_dictionary_replace_oneshot`): rules compile into a shared-box Unicode-aware case-insensitive Trie cached in `PersonalDataStore`. It matches equivalently across NFC/NFD, curly/straight apostrophes, and whitespace; protects URLs, emails, code tokens/paths/flags, and CJK/Japanese/Thai script boundaries; prioritizes longest match then dictionary order; and builds output in one forward pass.
- [`PersonalDataStore`](../Utter/History/PersonalDataStore.swift) owns the SwiftData container at `~/Library/Application Support/com.rajashekar.utter/PersonalData.store` (`0700` directory, `0600` store/`-wal`/`-shm`, `isExcludedFromBackup = true` via conditional checks in [`PersonalDataConfiguration`](../Utter/History/PersonalDataConfiguration.swift)). Writes update `entries`/`records` incrementally (`entriesVersion`/`recordsVersion`) and rebuild cached `hints` and `DictionaryReplacer.Compiled` only on dictionary edits. Retention cutoffs (`utter_state_retention_cutoff`) run in O(1) against newest-first `records`. `clearHistory()`, retention `Off`, and explicit `prune()` execute synchronous `PRAGMA wal_checkpoint(TRUNCATE); VACUUM;`; single-record deletion and completion-time expiry compact asynchronously off `@MainActor`.
- [`FileAPIKeyStorage` / `APIKeyStore`](../Utter/Settings/APIKeyStore.swift) delegates whitespace/newline stripping to `utter_state_normalize_api_key`, writes `openrouter-key` atomically (`0600`, backup-excluded, `O_NOFOLLOW`), and caches successful reads in memory while retrying transient failures. See [SECURITY.md](../SECURITY.md).
- **UI Rendering:** [`RecordingOverlay`](../Utter/UI/RecordingOverlay.swift) lazily allocates its non-activating `NSPanel`, isolates `LevelMeterView` so 20 Hz metering never recomposes `.regularMaterial`, and guards `presentPanel()` when already visible. [`HistoryView`](../Utter/History/HistoryView.swift) (with cached-day-bound `DictationRecord.groupedByDay`), [`DictionaryView`](../Utter/Dictionary/DictionaryView.swift), [`SettingsView`](../Utter/Settings/SettingsView.swift), and [`CleanupSettingsView`](../Utter/Cleanup/AI/CleanupSettingsView.swift) cache derived filtered/partitioned state, and [`SpeechAssetsView`](../Utter/UI/SpeechAssetsView.swift) / `CleanupSettingsView` gate `didBecomeActiveNotification` refreshes on Settings visibility.

## Clipboard Insertion and Restoration

[`TextInserter`](../Utter/Insertion/TextInserter.swift) checks Accessibility permission and target process liveness. When `NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processID`, it skips activation and proceeds with **0 ms** delay; otherwise it activates the target and listens for `NSWorkspace.didActivateApplicationNotification` (bounded at 200 ms). Before pasting, it flushes any pending restoration from an earlier dictation so rapid re-dictations never snapshot a previous transcript, captures a `PasteboardSnapshot` (tolerating auxiliary `nil`-data promised UTIs alongside valid data), writes the transcript tagged with `org.nspasteboard.TransientType` and `org.nspasteboard.AutoGeneratedType`, resolves the `"v"` keycode from `PasteKeyCodeCache` (invalidated on `kTISNotifySelectedKeyboardInputSourceChanged`), and posts `Cmd+V`. `insert(...)` returns immediately after `onPaste()`, while the tracked `PendingPasteboardRestore` restores the snapshot 350 ms later only if `changeCount` is unchanged and is awaited by `shutdown()`.

## Build, Packaging, and Generated Artifacts

- **Source of truth:** [`blood/workspace.blood`](../blood/workspace.blood), [`project.yml`](../project.yml), [`Config.xcconfig`](../Config.xcconfig), [`Utter/App/Info.plist`](../Utter/App/Info.plist), [`Utter/App/Utter.entitlements`](../Utter/App/Utter.entitlements).
- **Blood static core build:** [`scripts/build-blood-core.sh`](../scripts/build-blood-core.sh) outputs `libutter_core.a`, `UtterCore.h`, and `blood-db` to `~/Library/Caches/utter-blood/release` (outside Desktop/iCloud) and syncs [`Utter/Core/UtterCore.h`](../Utter/Core/UtterCore.h).
- **Generated / gitignored outputs:** `Utter.xcodeproj/`, `DerivedData/`, `dist/`, `*.dmg`, `signing.xcconfig`, `.blood/`, `blood/.blood/`.
- **Installer & Release scripts:** [`install.sh`](../install.sh), [`scripts/build-blood-core.sh`](../scripts/build-blood-core.sh), [`scripts/test-blood-build.sh`](../scripts/test-blood-build.sh), [`scripts/make-dmg.sh`](../scripts/make-dmg.sh), [`scripts/test-dmg.sh`](../scripts/test-dmg.sh), [`scripts/test-install.sh`](../scripts/test-install.sh), [`scripts/select-ci-xcode.sh`](../scripts/select-ci-xcode.sh); documented in [scripts/README.md](../scripts/README.md).

## Verification Boundaries

**Automated coverage:**
- **Blood Core (`blood/`):** `blood check` and `blood test --release` run **153/153** tests across all 7 packages (`utter_hotkey`, `utter_dictionary`, `utter_audio`, `utter_cleanup`, `utter_openrouter`, `utter_state`, `utter_core` C ABI).
- **Swift Shell & FFI Integration ([`UtterTests/`](../UtterTests)):** Hosted Swift Testing suites with injected clocks, engines, synthetic audio, isolated temp/in-memory stores, and private pasteboards cover Swift↔Blood FFI integration, inline/overflow buffer handles, and concurrent multi-threaded shared-box access (`BloodCoreBridgeTests.swift`), hotkey gestures/chords/Esc, audio format conversion/hot-swap/zero-disk mode, pipeline lifetime and post-paste commit, Apple silence vs. opt-in fallback and locale reservations, cloud chunking/concurrency/tail bypass/retry/CJK joining, OpenRouter request encoding/error decoding/catalogs/warmer coalescing, cleanup deadlines/prompt security/tones/warm-launch migration, Unicode/CJK/code-safe Trie dictionary matching and hints, `0600` store hardening, synchronous WAL scrubbing, retention, key-file permissions/caching, adaptive permission polling, non-blocking paste restoration, and subsystem benchmarks (`PerformanceTests.swift`).
- **Build & Packaging Shell Suites:** `bash scripts/test-blood-build.sh`, `shellcheck install.sh scripts/*.sh`, `scripts/test-install.sh`, and `scripts/test-dmg.sh` cover Blood staticlib caching/header syncing, installation, and Release DMG signature/entitlement checks.

**Unverified without human / live-hardware testing:** Real microphone acoustic capture and Bluetooth HFP switching, macOS TCC prompt flows and ad-hoc signature permission renewal, live Apple `SpeechAnalyzer` asset downloads and end-to-end recognition latency, live Apple Intelligence (`FoundationModels`) KV-cache inference speed, live OpenRouter network calls, and synthetic `Cmd+V` pasting into third-party target applications.
