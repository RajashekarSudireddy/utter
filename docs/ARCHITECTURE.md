# Utter architecture

Utter is an unsandboxed Swift/SwiftUI menu-bar app for Apple Silicon and macOS 26+. `project.yml` is the XcodeGen source of truth; the generated Xcode project is ignored. There are no third-party runtime dependencies. `LSUIElement` hides the Dock icon. The project enables Hardened Runtime and the audio-input entitlement; ad-hoc signing does not provide Developer ID distribution or notarization.

## Modules and composition

Paths below are relative to [`Utter/`](../Utter):

| Folder | Responsibility |
| --- | --- |
| `App/` | `UtterApp` scenes/menu, `AppModel` dependency composition, permission polling and shutdown |
| `Hotkey/` | Pure `HotkeyGesture` reducer and the `CGEventTap` adapter |
| `Audio/` | Microphone capture, conversion, metering, temporary WAV, stop barrier |
| `Transcription/` | Engine protocol, Apple live analysis/assets, selection/fallback, cloud chunking and OpenRouter transport/catalog |
| `Cleanup/` | Cleanup protocol and context; `AI/` contains engines, deadline, prompt, tone and settings |
| `Dictionary/` | SwiftData vocabulary, bounded hints, deterministic replacements, editor |
| `History/` | Shared personal-data store, retention, records, search and history UI |
| `Insertion/` | App activation, paste shortcut, multi-item/type clipboard snapshot and restoration |
| `Settings/` | UserDefaults preferences, cached file-backed API key, settings UI and login registration |
| `UI/` | Permission checklist and non-activating recording overlay |

[`AppModel.swift`](../Utter/App/AppModel.swift) injects recorder, selected transcription/cleanup engines, dictionary postprocessing, inserter, and frontmost-app lookup into the pipeline. Both OpenRouter engines share `APIKeyStore` and `URLSession.shared`. Settings changes apply to subsequent engine calls without rebuilding the pipeline. Launch at login uses `SMAppService.mainApp`.

## Pipeline state and lifetime

[`DictationPipeline.swift`](../Utter/Pipeline/DictationPipeline.swift) owns:

```text
idle → recording → transcribing → cleaning → inserting → idle
                                  (optional)
failure → error(message)
cancel  → idle
```

`start(hints:)` accepts idle or error state, captures the frontmost app's bundle ID, name, process ID and current dictionary hints, connects the live buffer handler, starts capture, and pre-warms the cloud connection. It schedules a 600-second automatic stop. It rejects starting with Utter itself focused or without a target app.

`stop()` closes the recorder before transcription finalization. Empty transcription is an error. Transcripts of at most three whitespace-separated words, or cleanup Off, bypass AI cleanup and run dictionary replacements. Otherwise the pipeline enters cleaning, validates the prepared result, then applies replacements. Empty/error/timeout cleanup falls back to the **original raw text**, without replacements on that failure path.

The prepared text becomes `lastTranscript` before insertion, so it remains copyable if insertion fails. `onCompleted(DictationCompleted)` fires only after the inserter returns successfully; history persists that event. This means the paste shortcut was dispatched and clipboard restoration finished, not that the receiving app acknowledged insertion.

Each recording has a generation UUID. Cancellation invalidates old responses, cancels pending tasks and engine streams, stops capture, and returns to idle. Temporary files are deleted in the processing task's `defer`; cancelled asynchronous work may take time to unwind. A new recording cannot consume an old session's result. Normal shutdown stops permission polling/hotkeys, cancels the pipeline and awaits all tracked work, including earlier cancelled tasks and clipboard restoration. Cancellation cannot undo an already-dispatched paste or recall uploaded audio.

## Hotkey gesture reducer

[`HotkeyGesture.swift`](../Utter/Hotkey/HotkeyGesture.swift) is a pure clock-driven reducer of down/up/tick/Escape events:

- A hold starts after **150 ms**; release stops. That initial delay is not recorded.
- A single short tap does nothing. A second press within **350 ms** of a short tap starts locked recording; its release does not stop capture. A later press stops it.
- Escape resets the gesture; the monitor also sends cancellation during processing.
- A stalled timer cannot turn a long hold into a double-tap candidate.

`HotkeyMonitor` installs a **listen-only** session event tap for modifier changes and key-downs, with a 10 ms timer using system uptime. It distinguishes right-side Option/Command via device flags; other presets are Fn and Control + Option. Events are observed, not swallowed. A disabled event tap cancels/reset gestures and is re-enabled. Permission polling retries starting the listener. Fn requires the system's globe-key action to be set to Do Nothing.

## Audio capture and temporary files

[`AudioRecorder.swift`](../Utter/Audio/AudioRecorder.swift) uses `AVAudioEngine` with a 2,048-frame input tap. Tap buffers are copied because the engine reuses its memory. A serial `AudioWriter` queue converts to **mono, 16 kHz float buffers** for live consumers and writes **16-bit signed little-endian PCM WAV** to `utter-<UUID>.wav` in `FileManager.default.temporaryDirectory`.

The stop barrier drains queued writes and flushes the converter's tail before returning the URL, preventing upload/finalization from missing the final syllable. Metering derives from RMS. Both transcription paths retain the complete WAV for fallback. Cloud chunks are encoded in memory, without extra chunk files.

Audio occupies about **1.92 MB/minute**: at the 10-minute limit, roughly **19.2 MB WAV** or **25.6 MB base64**, plus JSON overhead. Provider request/processing limits can still reject long recordings; use shorter dictations when that happens. Normal completion, cancellation and errors remove the file; crashes/force-quits can leave temporary audio behind. History never contains audio.

## Transcription engines

[`TranscriptionEngine`](../Utter/Transcription/TranscriptionEngine.swift) supports `beginRecording(hints:)`, a live buffer callback, `transcribe(audioURL:hints:)`, `cancelRecording()` and `prewarm()`. A default implementation can ignore the live lifecycle and work from the completed file.

### Apple live speech and selection

`SelectedTranscriptionEngine` defaults to Apple live speech. Its per-recording `AsyncThrowingStream` buffers up to 256 microphone buffers; overflow fails rather than silently discarding speech. `AppleSpeechTranscriptionEngine` resolves an equivalent supported locale, checks installed assets, creates a `SpeechTranscriber` and high-priority `SpeechAnalyzer` with process-lifetime model retention, converts buffers into the analyzer's preferred format, and gathers final results. Release finishes the stream, drains conversion and calls `finalizeAndFinishThroughEndOfInput()` before reading text.

Auto language uses `Locale.current` here. Missing assets, unsupported locale, empty output or analyzer failure produces an overlay notice and sends the **complete WAV to OpenRouter after release**. Cancellation does not trigger fallback. Selecting cloud explicitly bypasses Apple and persists that preference. Apple speech uses Microphone permission, not the older `SFSpeechRecognizer` authorization.

`SpeechAssetSettings` exposes download progress/errors and refreshes availability as language or app activation changes. `SpeechLocaleReservations` releases unused language reservations when Apple's limit is full, protects active locales, serializes installs, and asks the user to stop dictation/retry if no slot can be released. Downloading assets requires network access; installed speech analysis is local. Dictionary hints are not passed to Apple `SpeechTranscriber`; corrections rely on cleanup and replacements.

### Cloud chunking

[`ChunkedCloudTranscriptionEngine.swift`](../Utter/Transcription/ChunkedCloudTranscriptionEngine.swift) wraps the transport. With cloud selected and **Transcribe while speaking (cloud)** enabled (default), it consumes mono 16 kHz buffers through a bounded 256-buffer stream. `CloudAudioChunker` uses **10 ms RMS windows at −40 dBFS**. After speech is detected, at least **350 ms quiet** closes a chunk once it has **2 s** of audio. Any chunk closes at **15 s**. It retains all samples, including pauses and quiet speech; the detector chooses boundaries rather than trimming.

At most **two uploads** run concurrently. On release the remaining tail is submitted and pending uploads finish. Results join in recording order, with single spaces and up to eight overlapping boundary words removed, ignoring case and surrounding punctuation/symbols. Intentional repeats at a boundary can be removed by this heuristic.

Any chunk, format or queue-overflow error invalidates the partial result and retries the complete WAV **once** after release. Cancellation stops work without a retry. With the toggle off, the engine sends one completed recording. Apple fallback also takes that whole-file path because no cloud chunk session was started. Chunking/retries can increase request costs; short recordings or long uninterrupted speech can leave substantial work after release.

### OpenRouter transport and discovery

`OpenRouterTranscriptionEngine` posts base64 JSON to `/api/v1/audio/transcriptions` with `model`, `input_audio.data`, `input_audio.format: "wav"`, `response_format: "json"`, and `language` only when explicitly selected. It uses bearer authentication, a 120-second request timeout and `URLSession.shared`. A recording-start HEAD request to `/api/v1/models` has a four-second timeout and no dictation payload. This pre-warm runs even when Apple transcription is selected.

The catalog queries `/api/v1/models?output_modalities=transcription`; failed discovery leaves the saved selection usable. The default is `openai/gpt-4o-mini-transcribe`; the picker also recommends `deepgram/nova-3`. There is no server streaming protocol, STT latency-sort parameter, or top-level prompt in Utter's requests. Vocabulary is sent through `provider.options` prompts only for `openai/` and `groq/` model families; other families omit it. See the [OpenRouter STT schema](https://openrouter.ai/docs/guides/overview/multimodal/stt).

401 and 402 map to key/credit guidance; 408/504 and transport timeout ask for shorter recordings. Other HTTP errors preserve the provider's message when available.

## Cleanup, prompt and tone

[`SelectedCleanupEngine`](../Utter/Cleanup/AI/SelectedCleanupEngine.swift) supports **Off** (the default), **OpenRouter**, or **On-device**. The latter uses Foundation Models' `SystemLanguageModel` with permissive content-transformation guardrails, a fresh `LanguageModelSession` and temperature 0.1. It requires an eligible Mac, enabled Apple Intelligence and a ready model; unavailability is an error and the pipeline uses raw text.

[`CleanupPromptBuilder`](../Utter/Cleanup/AI/CleanupPromptBuilder.swift) instructs both AI engines to preserve meaning, wording, language, facts and intent; remove actual fillers, correct grammar/spelling/punctuation/repetition, and retain the final intended alternative in explicit self-corrections. It forbids translation, summarization, invented content, answering dictated questions or executing dictated requests. Preferred spellings and transcript are delimited as untrusted data, using a marker absent from both inputs. Output must contain only edited text. These are model instructions, not a guarantee of perfect editing.

`TonePreset.resolve` uses a bundle-ID override first, then built-in mappings: supported messaging apps → Casual; Apple Mail/Outlook → Formal; supported editors/terminals and JetBrains apps → Code; others → Neutral. Code tone preserves identifiers, case, paths, flags and syntax and avoids adding a period to a single-line command. Overrides persist in UserDefaults and can be edited for running apps in Settings.

OpenRouter cleanup sends the system/user prompts to `/api/v1/chat/completions`. The default model is `google/gemini-2.5-flash-lite`. Requests use temperature 0, `stream: false`, `provider: {"sort":"latency"}`, `reasoning: {"enabled":false}`, and a bounded output budget `min(16384, 2 × ceil(UTF8 bytes / 3) + 128)`. Models with mandatory reasoning may reject/ignore the reasoning option. The decoder requires nonempty content and `finish_reason == "stop"`; partial output is rejected.

`TimedCleanupEngine` races the operation against a **four-second deadline** without waiting for an uncooperative provider to stop. On timeout/error/empty output, the pipeline pastes raw text and shows a two-second fallback notice. Cleanup status distinguishes completed, disabled, short transcript, timed out and failed. At most three words skip AI cleanup altogether. Discovery lists text-output models; saved IDs remain available when discovery fails, and free/reasoning models are marked slow.

## Dictionary hints and replacements

[`DictionaryHints`](../Utter/Dictionary/DictionaryHints.swift) trims entries, preserves creation order, removes case-insensitive duplicates and bounds vocabulary to **50 terms**, **64 characters per term**, **1,024 characters total** (including separators). Hints enter supported cloud STT prompts and both cleanup prompts; preferred spellings must not become instructions or unsolicited content.

[`DictionaryReplacer`](../Utter/Dictionary/DictionaryReplacer.swift) performs local, case-insensitive whole-word/phrase replacement with Unicode letter/mark/number/underscore boundaries. Longer terms win; ties follow dictionary order. Matches are selected against the original input and applied right-to-left, so replacements do not cascade. It runs after successful cleanup, or directly when cleanup is Off/short; cleanup failure preserves raw text without replacements.

## Persistence, history and API key

`PersonalDataStore` owns a shared SwiftData container for `DictionaryEntry` and `DictationRecord`, with explicit saves/rollback. The database is at:

```text
~/Library/Application Support/com.rajashekar.utter/PersonalData.store
```

SwiftData can create database sidecars. Records contain raw/final text, timestamp, app name/bundle ID, optional cleanup status and optional STT/cleanup/release-to-paste timings. The optional duration field exists but the current pipeline does not populate recording duration. Older records can lack status/timings. History supports raw/final search, day grouping, copy, per-entry deletion and confirmed clear-all. Only successful insertion completion events save records.

Retention defaults to 30 days, with Forever, 7 days and Off alternatives. Launch, new completions and retention changes prune history. Off clears history and disables saving; it preserves dictionary entries and the in-memory last transcript. UserDefaults stores engine/model/language/hotkey, tone overrides and retention preferences.

`FileAPIKeyStorage` stores trimmed plaintext at `openrouter-key` in the same application-support directory, with **0600 file / 0700 directory** permissions. A private temporary file is atomically renamed over the key on save. `APIKeyStore` reads persistence once at launch, caches success/error and updates the cache immediately on Save/Remove. It never uses UserDefaults or Keychain. Legacy Keychain items are neither read nor deleted automatically. This avoids Keychain prompts across ad-hoc rebuilds, but does not encrypt the key; same-user processes can read it. See [SECURITY.md](../SECURITY.md).

## Timings and logging

- **STT:** recording stop through transcription completion, including final audio drain, Apple finalization, cloud tail/pending chunks and fallback; work before release is excluded.
- **Cleanup:** the cleanup/postprocessing stage when AI cleanup runs, including fallback handling; zero for Off/short transcripts.
- **Total:** release/automatic stop through dispatch of the paste shortcut, including app activation; excludes clipboard restoration.

Timings use a monotonic uptime clock. They persist in history and are logged with cleanup status under `os.Logger` subsystem **`com.rajashekar.utter`**, category **`latency`**, without transcript text. Utter has no telemetry. Model discovery/pre-warm still makes network requests without dictation content.

## Clipboard insertion and restoration

[`TextInserter`](../Utter/Insertion/TextInserter.swift) checks Accessibility permission, finds the captured process, activates it, waits **200 ms**, then confirms focus. It snapshots every pasteboard item/type as raw data, writes the prepared text and posts Cmd+V. An unreadable snapshot fails safely rather than discarding clipboard data.

After **350 ms**, it restores the snapshot only if `changeCount` is unchanged; a user's intervening copy wins. Restoration completes even if cancellation occurs during the delay, and normal shutdown waits for it. The target is an app process, not a document/window/selection. Slow apps may read the clipboard after restoration; secure fields or synthetic-paste restrictions can prevent insertion. The menu's last-transcript copy is the recovery path.

## Verification boundaries

[`UtterTests/`](../UtterTests) uses Swift Testing with injected engines/clocks, synthetic audio, in-memory SwiftData and private pasteboards. Coverage includes gestures, audio format/tails, pipeline lifetime and cancellation, Apple fallback/assets, chunk boundaries/concurrency/retry/joining, OpenRouter bodies/errors/catalogs, cleanup deadline/prompt/tone, dictionary matching, retention and key-file permissions/cache. Tests do not download speech models, record a microphone, call paid APIs or paste into other apps. See [CONTRIBUTING.md](../CONTRIBUTING.md) for commands and required manual checks.
