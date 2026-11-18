# Utter architecture

Utter is an unsandboxed Swift/SwiftUI menu-bar app for Apple Silicon and macOS 26+. `project.yml` is the XcodeGen source of truth (`SWIFT_STRICT_CONCURRENCY = complete`); the generated Xcode project is ignored. There are no third-party runtime dependencies. `LSUIElement` hides the Dock icon. The project enables Hardened Runtime and the `com.apple.security.device.audio-input` entitlement, and sets `CODE_SIGN_INJECT_BASE_ENTITLEMENTS = NO` in Release so `get-task-allow` is never embedded in shipped binaries; ad-hoc signing does not provide Developer ID distribution or notarization.

## Modules and composition

Paths below are relative to [`Utter/`](../Utter):

| Folder | Responsibility |
| --- | --- |
| `App/` | `UtterApp` scenes/menu, `AppModel` dependency composition and `Utter Settings` presentation, onboarding state, permission polling and shutdown |
| `Hotkey/` | Pure `HotkeyGesture` reducer and the `CGEventTap` adapter |
| `Audio/` | Microphone capture, device-change observation, conversion, metering, temporary WAV, stop barrier |
| `Transcription/` | Engine protocol, Apple live analysis/assets, selection/opt-in fallback, cloud chunking and OpenRouter transport/catalog |
| `Cleanup/` | Cleanup protocol and context; `AI/` contains engines, deadline, prompt, tone and settings |
| `Dictionary/` | SwiftData vocabulary, bounded preferred-spelling hints, Unicode/CJK/code-safe replacements, editor |
| `History/` | Shared `0600` backup-excluded personal-data store, WAL checkpointing, retention, records, search and history UI |
| `Insertion/` | App activation, layout-aware paste shortcut, multi-item/type clipboard snapshot and serialized restoration |
| `Settings/` | UserDefaults preferences, whitespace-stripped `0600` backup-excluded API key, unified `SettingsView` (`Utter Settings`, with collapsible **Permissions** and **Try Dictation** sections alongside all settings), and login registration |
| `UI/` | `PermissionsView` checklist, `SpeechAssetsView`, `AboutView`, and non-activating `RecordingOverlay` |

[`AppModel.swift`](../Utter/App/AppModel.swift) injects recorder, selected transcription/cleanup engines, dictionary postprocessing, inserter, and frontmost-app lookup into the pipeline (and isolates defaults, storage, window presentation, and global event taps automatically when hosted under XCTest), and presents the unified `Utter Settings` window (`SettingsView`) — opening it automatically on first launch, after permission relaunches, or whenever required permissions are missing, and expanding/scrolling to **Permissions** (`PermissionsView`) when the hotkey is pressed without permissions. Both OpenRouter engines share `APIKeyStore` and `URLSession.shared`. Settings changes apply to subsequent engine calls without rebuilding the pipeline. Launch at login uses `SMAppService.mainApp`.

## Pipeline state and lifetime

[`DictationPipeline.swift`](../Utter/Pipeline/DictationPipeline.swift) owns:

```text
idle → recording → transcribing → cleaning → inserting → idle
                                  (optional)
failure → error(message)
cancel  → idle
```

`start(hints:)` accepts idle or error state, captures the frontmost app's bundle ID, name, process ID and current dictionary hints, connects the live buffer handler, starts capture, and pre-warms transcription (only when cloud STT or opt-in cloud STT fallback is enabled with a saved key) and on-device cleanup (`LanguageModelSession`). It schedules a 600-second automatic stop. It rejects starting without a target app or with Utter itself focused (except when the `Utter Settings` window's **Try Dictation** field is focused).

`stop()` closes the recorder before transcription finalization. Empty transcription reports `"No speech was detected"`. Short space-delimited transcripts (at most three whitespace-separated words, unless Code tone is active or the text contains longer CJK/Kana/Hangul/Thai content) or cleanup Off bypass AI cleanup and run dictionary replacements. Otherwise the pipeline enters cleaning, validates the prepared result, and applies dictionary replacements. Empty/error/timeout/missing-key cleanup falls back to raw text **with** dictionary replacements applied (`postprocess(raw)`), logging cleanup errors without transcript text.

The prepared text becomes `lastTranscript` before insertion, so it remains copyable if insertion fails. Once `TextInserter` dispatches `Cmd+V` (`onPaste`), the paste is treated as committed so a subsequent `Esc` during the 350 ms clipboard restoration delay does not drop `onCompleted(DictationCompleted)` (history persistence, onboarding completion, and notices). This indicates the paste shortcut was dispatched, not that the receiving app acknowledged insertion.

Each recording has a generation UUID. Pre-paste cancellation invalidates old responses, cancels pending tasks and engine streams, stops capture, and returns to idle. Temporary files are deleted in the processing task's `defer` (retaining `removeFile` independently of `self`); cancelled asynchronous work may take time to unwind. A new recording cannot consume an old session's result. Normal shutdown stops permission polling/hotkeys, cancels the pipeline and awaits all tracked work, bounded by a termination timeout in `UtterAppDelegate`. Cancellation cannot undo an already-dispatched paste or recall uploaded audio.

## Hotkey gesture reducer

[`HotkeyGesture.swift`](../Utter/Hotkey/HotkeyGesture.swift) is a pure clock-driven reducer of down/up/tick/abort events:

- A hold starts after **150 ms**; release stops. That initial delay is not recorded.
- A single short tap does nothing. A second press within **350 ms** of a short tap starts locked recording; its release does not stop capture. A later press stops it.
- Extra modifiers on any preset or any non-Esc `keyDown` before lock aborts armed/held gestures so keyboard shortcuts and chords (`Right Option + Arrow`, `Fn + Up/Down`, `Ctrl + Option + Arrow`, etc.) never start dictation.
- Unmodified, non-repeating **Esc** (`keyCode == 53`) cancels only when Utter has active pre-paste work, preserving idle overlay notices and error banners.
- After `reset()`, if the hotkey modifier is still physically held, full key release is required before arming a new press.

`HotkeyMonitor` installs a **listen-only** session event tap for modifier changes and key-downs, scheduling an on-demand one-shot timer only while waiting for the hold threshold (zero idle timer wakeups). It distinguishes right-side Option/Command via device flags; other presets are Fn and Control + Option. Events are observed, not swallowed. If macOS disables the event tap (`.tapDisabledByTimeout` / `.tapDisabledByUserInput`), it re-enables the tap and cancels only if `.recording` is active (preserving in-flight `.transcribing`/`.cleaning`/`.inserting`). Permission polling retries starting the listener. Fn requires the system's globe-key action to be set to Do Nothing.

## Audio capture and temporary files

[`AudioRecorder.swift`](../Utter/Audio/AudioRecorder.swift) creates a fresh `AVAudioEngine` per recording, validates the input bus format before installing a 2,048-frame tap, and observes `.AVAudioEngineConfigurationChange` so device hot-swaps, Bluetooth HFP transitions, or microphone disconnects fail cleanly instead of trapping or freezing `.recording`. Tap buffers are copied with clamped byte counts because the engine reuses its memory. A serial `AudioWriter` queue converts to **mono, 16 kHz float buffers** for live consumers and writes **16-bit signed little-endian PCM WAV** to `utter-<UUID>.wav` in `FileManager.default.temporaryDirectory`.

The stop barrier drains queued writes and flushes the converter's tail before returning the URL, preventing upload/finalization from missing the final syllable. Metering derives from RMS and resets to zero when leaving `.recording`. Both transcription paths retain the complete WAV for potential opt-in fallback or whole-file retry. Cloud chunks are encoded in memory, without extra chunk files.

Audio occupies about **1.92 MB/minute**: at the 10-minute limit, roughly **19.2 MB WAV** or **25.6 MB base64**, plus JSON overhead. Provider request/processing limits can still reject long recordings; use shorter dictations when that happens. Normal completion, cancellation and errors remove the file; crashes/force-quits can leave temporary audio behind. History never contains audio.

## Transcription engines

[`TranscriptionEngine`](../Utter/Transcription/TranscriptionEngine.swift) supports `beginRecording(hints:)`, a live buffer callback, `transcribe(audioURL:hints:)`, `cancelRecording()` and `prewarm()`. A default implementation can ignore the live lifecycle and work from the completed file.

### Apple live speech and selection

`SelectedTranscriptionEngine` defaults to Apple live speech. Its per-recording `AsyncThrowingStream` buffers up to 1,024 microphone buffers; overflow fails rather than silently discarding speech. `AppleSpeechTranscriptionEngine` resolves an equivalent supported locale, checks installed assets, creates a `SpeechTranscriber` and high-priority `SpeechAnalyzer` with process-lifetime model retention, converts buffers into the analyzer's preferred format, and gathers final results. Release finishes the stream, drains conversion, calls `finalizeAndFinishThroughEndOfInput()`, and verifies task non-cancellation before returning text.

Auto language uses `Locale.current` here. When Apple speech is `.ready` and succeeds with empty text (silence), `SelectedTranscriptionEngine` returns `""` directly (surfacing `"No speech was detected"`) and **never** falls back to cloud STT. OpenRouter cloud STT fallback (`AppSettings.cloudFallbackEnabled`) defaults to **`false`** (explicit opt-in in **Settings → Transcription**). Only when `cloudFallbackEnabled` is enabled and a valid OpenRouter key is saved do missing assets, unsupported locales, or non-cancellation analyzer errors emit an overlay notice and upload the completed WAV to OpenRouter after release; otherwise Utter throws the specific local availability/download/analyzer guidance. Selecting cloud explicitly bypasses Apple and persists that preference. Apple speech uses Microphone permission, not the older `SFSpeechRecognizer` authorization.

`SpeechAssetSettings` clears stale error banners on refresh, exposes download progress/errors, and updates availability as language or app activation changes. `SpeechLocaleReservations` releases unused language reservations when Apple's limit is full, protects active locales, serializes installs, and asks the user to stop dictation/retry if no slot can be released. Downloading assets requires network access; installed speech analysis is local. Dictionary hints are not passed to Apple `SpeechTranscriber`; corrections rely on cleanup and replacements.

### Cloud chunking

[`ChunkedCloudTranscriptionEngine.swift`](../Utter/Transcription/ChunkedCloudTranscriptionEngine.swift) wraps the transport. With cloud selected and **Transcribe while speaking (cloud)** enabled (default), it snapshots `sttModel` and `sttLanguage` at recording start and consumes mono 16 kHz buffers through a bounded 1,024-buffer stream. `CloudAudioChunker` uses **10 ms RMS windows** to detect speech and pauses: after speech is heard, at least **350 ms quiet** closes a chunk once it has **2 s** of audio, and any chunk closes at **15 s**. On release (`finish()`), pure-silence tails (`!heardSpeech`) are dropped and short speech tails (`< 0.15 s`) are padded with trailing silence to `0.15 s` so providers never reject sub-100 ms tails with HTTP 400 `audio_too_short`.

At most **two uploads** run concurrently. Results join in recording order without inserting spaces between CJK characters, removing up to eight overlapping boundary words (ignoring case and surrounding punctuation/symbols). Intentional repeats at a boundary can be removed by this heuristic.

Transient chunk, format or queue-overflow errors invalidate the partial result and retry the complete WAV **once** after release; permanent authentication/billing errors (HTTP 401/402/403) and cancellations abort immediately without re-uploading the full WAV. With the toggle off (or during opt-in Apple fallback), the engine sends one completed recording.

### OpenRouter transport and discovery

`OpenRouterTranscriptionEngine` posts base64 JSON to `/api/v1/audio/transcriptions` with trimmed `model`, `input_audio.data`, `input_audio.format: "wav"`, `response_format: "json"`, and `language` only when explicitly selected. It uses sanitized bearer authentication, a 120-second request timeout and `URLSession.shared`, and surfaces both HTTP error statuses and HTTP 200 JSON `{"error": ...}` payloads. A recording-start `HEAD /api/v1/models` pre-warm (four-second timeout, no dictation payload) runs **only** when `(sttEngine == .openRouter || cloudFallbackEnabled)` and a cloud key is saved.

The catalog queries `/api/v1/models?output_modalities=transcription` in Settings **only** when OpenRouter STT or cloud STT fallback is enabled; purely local mode makes zero OpenRouter requests. Failed discovery leaves the saved selection usable. The default is `openai/gpt-4o-mini-transcribe`; the picker also recommends `deepgram/nova-3`. Vocabulary is sent through `provider.options` prompts only for `openai/` and `groq/` model families; other families omit it. See the [OpenRouter STT schema](https://openrouter.ai/docs/guides/overview/multimodal/stt).

401 and 402 map to key/credit guidance; 408/504 and transport timeout ask for shorter recordings. Other HTTP errors preserve the provider's message when available.

## Cleanup, prompt and tone

[`SelectedCleanupEngine`](../Utter/Cleanup/AI/SelectedCleanupEngine.swift) supports **On-device**, **Off**, or **OpenRouter**. On fresh installs (no prior preferences or saved data), `CleanupSettings` defaults to **On-device** when `SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)` is `.available` **and** `supportsLocale` is true for the current locale, and defaults to **Off** otherwise. On-device cleanup pre-warms `LanguageModelSession` when recording starts, uses temperature 0.1, checks both availability and locale support on the permissive-transformation model instance, and guards overly long transcripts (> ~8,000 characters) against the 4,096-token context window.

[`CleanupPromptBuilder`](../Utter/Cleanup/AI/CleanupPromptBuilder.swift) instructs both AI engines to preserve meaning, wording, language, facts and intent; remove actual fillers, correct grammar/spelling/punctuation/repetition, and retain the final intended alternative in explicit self-corrections. It forbids translation, summarization, invented content, answering dictated questions or executing dictated requests. Preferred spellings and transcript are delimited as untrusted data, using a marker absent from both inputs. Output must contain only edited text. These are model instructions, not a guarantee of perfect editing.

`TonePreset.resolve` uses a bundle-ID override first, then built-in mappings: supported messaging apps → Casual; Apple Mail/Outlook → Formal; supported editors/terminals and JetBrains apps → Code; others → Neutral. Code tone preserves identifiers, case, paths, flags and syntax, avoids adding a period to a single-line command, and runs even on 1–3 word commands. Overrides persist in UserDefaults and can be edited for running apps in Settings.

OpenRouter cleanup sends the system/user prompts to `/api/v1/chat/completions` with a trimmed model ID (default `google/gemini-2.5-flash-lite`), `stream: false`, `provider: {"sort":"latency"}`, temperature 0 and `reasoning: {"enabled":false}` on non-reasoning models, and bounded `max_tokens` with generous headroom for reasoning models. The decoder surfaces HTTP 200 error payloads and requires nonempty content and `finish_reason == "stop"`; partial output is rejected.

`TimedCleanupEngine` races the operation against a **four-second deadline** without waiting for an uncooperative provider to stop. On timeout/error/empty output/missing key, the pipeline applies `DictionaryReplacer` to raw text and pastes it: a missing OpenRouter key records `.missingKey` and shows a one-time six-second notice, while other cleanup failures show a two-second fallback notice. Cleanup status distinguishes completed, disabled, short transcript, missing key, timed out and failed. Discovery lists text-output models when OpenRouter cleanup is selected; saved IDs remain available when discovery fails, and free/reasoning models are marked slow.

## Dictionary hints and replacements

`PersonalDataStore.hints` passes each entry's desired output spelling (`entry.replacement ?? entry.term`, never the misrecognized `"heard as"` typo) into [`DictionaryHints`](../Utter/Dictionary/DictionaryHints.swift), which trims entries cleanly (including on truncation), preserves creation order, removes case-insensitive duplicates, and bounds vocabulary to **50 terms**, **64 characters per term**, **1,024 characters total** (including separators). Hints enter supported cloud STT prompts and both cleanup prompts; preferred spellings must not become instructions or unsolicited content.

[`DictionaryReplacer`](../Utter/Dictionary/DictionaryReplacer.swift) performs local, case-insensitive replacement matching equivalently across Unicode NFC/NFD and straight (`'`) vs curly (`’`) apostrophes, supporting CJK/Japanese/Thai script boundaries while protecting URLs, emails, file paths/extensions, CLI flags, and hyphen/dot/slash-joined code tokens unless the dictionary term itself contains those characters. Longer terms win; ties follow dictionary order. Matches are selected against the original input and applied right-to-left, so replacements do not cascade. It runs on every successful, Off, short, and fallback dictation path.

## Persistence, history and API key

`PersonalDataStore` owns a shared SwiftData container for `DictionaryEntry` and `DictationRecord`, with explicit saves/rollback and automatic error-banner clearing on subsequent success. The database is at:

```text
~/Library/Application Support/com.rajashekar.utter/PersonalData.store
```

`PersonalDataConfiguration` enforces **0700** permissions on the directory, **0600** owner-only permissions on `PersonalData.store` (and its `-wal`/`-shm` sidecars), and sets `URLResourceValues.isExcludedFromBackup = true` on both directory and store files. Records contain raw/final text, timestamp, app name/bundle ID, optional cleanup status and optional STT/cleanup/release-to-paste timings. History supports raw/final search, day grouping, copy, per-entry deletion and confirmed clear-all. Only committed paste completions save records.

Retention defaults to 30 days, with Forever, 7 days and Off alternatives. Launch, new completions, retention changes, and opening `HistoryView` prune expired history. Clearing history (`clearHistory()` or setting retention to **Off**) saves the deletion and executes SQLite `PRAGMA wal_checkpoint(TRUNCATE); VACUUM;` on file-backed stores so deleted plaintext does not remain in `PersonalData.store-wal`, while preserving dictionary entries and the in-memory last transcript. UserDefaults stores engine/model/language/hotkey, `cloudFallbackEnabled`, tone overrides and retention preferences.

`FileAPIKeyStorage` strips all whitespace and embedded `\r`/`\n` newlines and writes plaintext at `openrouter-key` in the same **0700** backup-excluded directory, creating a **0600** temporary file via POSIX `open` before writing and atomically renaming it into place with `isExcludedFromBackup = true`. `APIKeyStore` caches successful reads in memory (retrying transient file-read failures rather than locking in errors) and updates the cache immediately on **Save Key** and **Remove Key**. It never uses UserDefaults or Keychain. See [SECURITY.md](../SECURITY.md).

## Timings and logging

- **STT:** recording stop through transcription completion, including final audio drain, Apple finalization, cloud tail/pending chunks and opt-in fallback; work before release is excluded.
- **Cleanup:** the cleanup/postprocessing stage when AI cleanup runs, including fallback handling; zero for Off/short transcripts.
- **Total:** release/automatic stop through dispatch of the paste shortcut, including app activation; excludes clipboard restoration.

Timings use a monotonic uptime clock. They persist in history and are logged with cleanup status under `os.Logger` subsystem **`com.rajashekar.utter`**, category **`latency`**, without transcript text. Utter has no telemetry, and purely local configurations make zero OpenRouter network requests.

## Clipboard insertion and restoration

[`TextInserter`](../Utter/Insertion/TextInserter.swift) checks Accessibility permission, finds the captured process, activates it, waits **200 ms**, then confirms focus. If a previous dictation's 350 ms clipboard restoration is still pending, it flushes that restoration first so rapid re-dictation never snapshots a previous transcript. It snapshots all restorable pasteboard item data (tolerating auxiliary `nil`-data promised/dynamic UTIs alongside valid representations, and failing safely only if a non-empty item has zero restorable data), writes the prepared text tagged with `org.nspasteboard.TransientType` and `org.nspasteboard.AutoGeneratedType`, resolves the active keyboard layout's virtual keycode for `"v"` via Carbon `UCKeyTranslate` (supporting Dvorak, Colemak, and QWERTY), and posts `Cmd+V`.

After **350 ms**, it restores the snapshot only if `changeCount` is unchanged; a user's intervening copy wins. Restoration completes even if cancellation occurs during the delay, and normal shutdown waits for it. The target is an app process, not a document/window/selection. Slow apps may read the clipboard after restoration; secure fields or synthetic-paste restrictions can prevent insertion. The menu's last-transcript copy is the recovery path.

## Verification boundaries

[`UtterTests/`](../UtterTests) uses Swift Testing with injected engines/clocks, synthetic audio, isolated temp/in-memory SwiftData and UserDefaults suites, and private pasteboards. Coverage includes gestures/chords/Esc, audio format/tails, pipeline lifetime and post-paste commit, Apple silence vs opt-in fallback/assets, chunk boundaries/short-tail padding/concurrency/retry/CJK joining, OpenRouter bodies/errors/catalogs, cleanup deadline/locale/prompt/tone, Unicode/CJK/code-safe dictionary matching and hints, `0600` store permissions, WAL scrubbing, retention, and key-file whitespace/permissions/cache. Shell tests (`scripts/test-install.sh`, `scripts/test-dmg.sh`, `shellcheck`) cover installer flags/quit/staging/rollback/TCC+defaults reset and Release DMG signature/entitlements. Tests do not download speech models, record a microphone, call paid APIs or paste into other apps. See [CONTRIBUTING.md](../CONTRIBUTING.md) for commands and required manual checks.
