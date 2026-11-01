# Utter

A personal, native menu-bar dictation app for Apple Silicon, macOS 26 or later. Hold a modifier, speak, and release to transcribe through OpenRouter and paste into the app you started in. Text appears after recording stops.

## Build and run

Requires Xcode 27.1 (tested on macOS 27), Homebrew, and XcodeGen:

```sh
brew install xcodegen
xcodegen && open Utter.xcodeproj
```

Select the Utter scheme and run. The generated `.xcodeproj` is ignored; `project.yml` is the source of truth. To verify from Terminal:

```sh
xcodegen
xcodebuild -scheme Utter build
xcodebuild -scheme Utter -destination 'platform=macOS,arch=arm64' test
```

The app is unsandboxed, has Hardened Runtime enabled, requests audio input entitlement, and has no Dock icon (`LSUIElement`). No third-party runtime dependencies.

### Signing and stable permissions

Automatic signing is configured. Check your machine for a development identity:

```sh
security find-identity -v -p codesigning
```

Add your Apple account in Xcode → Settings → Accounts. Create a **local**, ignored `signing.xcconfig` at the repository root:

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
CODE_SIGN_IDENTITY = Apple Development
```

`Config.xcconfig` optionally includes this file in both configurations, so the team survives project regeneration and applies to Xcode UI and command-line builds. Automatic signing stays enabled. You can also select your team in the generated project's Signing & Capabilities for a one-off build. Do not commit the generated project or local signing file.

No valid signing identity was present on the implementation machine. Xcode can build/test with an ad-hoc signature; it reports that Hardened Runtime is disabled for that signature. **For normal use, select an Apple Development team and keep the app in a stable path.** Ad-hoc rebuilds can reset macOS Accessibility permission. If permissions stop working after a rebuild, remove the old Utter entry from System Settings, add the current app, then quit and reopen it. Full Hardened Runtime verification requires a real signing identity.

## First launch

Utter opens a permission checklist and checks status every second. Use **Request Access** and the matching **Open System Settings** button for:

- **Microphone** to capture dictation.
- **Accessibility** to paste with Cmd+V.
- **Input Monitoring** for the listen-only global event tap.

System Settings → Privacy & Security contains all three. macOS may require a restart of Utter after a grant. The listener retries automatically while the app runs; the checklist reports when it is unavailable. The menu’s **Permissions…** opens this window again.

Open **Utter → Settings…**, enter an OpenRouter API key, and click **Save Key**. It is stored at `~/Library/Application Support/com.rajashekar.utter/openrouter-key` as plaintext, protected by owner-only file permissions (`0600`) in a private directory (`0700`), alongside `PersonalData.store`. It is read once at launch and cached in memory; Save Key and Remove Key update the running app immediately. Remove Key deletes the file, or quit Utter and delete that file manually. It is never stored in UserDefaults or source files. The STT model defaults to `openai/gpt-4o-mini-transcribe`; the picker fetches choices from `GET /api/v1/models?output_modalities=transcription`. If discovery fails, your saved model remains selected. Launch at login uses `SMAppService`; use a stable copy of the app in Applications for normal use and approve it in Login Items if macOS asks.

Existing installations must enter the key once again: Utter never reads or deletes the old Keychain item automatically, so launch, Settings, and dictation cannot trigger API-key Keychain password dialogs, including after ad-hoc rebuilds. To remove the unused old item manually, open **Keychain Access**, search the login keychain for `com.rajashekar.utter.openrouter` (account `api-key`), and delete that item.

## Dictation

1. Focus a text field in another app.
2. Hold **Right Option** for at least 150 ms, then speak.
3. Release to stop. A floating pill shows recording level, then transcription progress. It never becomes a key window.
4. Utter reactivates the app captured when recording started and sends Cmd+V. The original clipboard items and types are restored about 350 ms later, unless something else copied new content in the meantime.

A single short tap does nothing. Two short taps within 350 ms lock recording on; another tap stops it. **Esc cancels**, including a pending transcription. Recordings automatically stop and transcribe at 10 minutes. Settings also offers Right Command, Fn, and Control+Option. Modifier events are observed, not swallowed, so system/app shortcuts still apply. For Fn, set System Settings → Keyboard → “Press 🌐 key to” → “Do Nothing”. The first 150 ms of a hold are intentionally not recorded.

**Quit Utter** cancels dictation and waits for pending audio deletion and clipboard restoration before exiting. This also applies to cancelled requests that are still finishing cleanup. A paste already sent to the target app cannot be undone by cancellation or quitting.

The target app/window should remain open with the desired insertion point. M1 remembers the application process, not a specific document or text selection. Very slow apps may read the clipboard later than the restore delay; if pasting fails, use **Copy: [last transcript]** in the menu. Secure fields and apps that reject synthetic paste may not accept insertion. Error messages stay visible until dismissed or the next recording starts.

## Choosing models

For fast dictation, use `openai/gpt-4o-mini-transcribe` for STT and `google/gemini-2.5-flash-lite` for cleanup (the defaults for new model selections). Existing saved selections are preserved. Enable OpenRouter cleanup in Settings → AI cleanup; the engine is Off until enabled. Both IDs were verified in the [OpenRouter chat catalog](https://openrouter.ai/api/v1/models) and [transcription catalog](https://openrouter.ai/api/v1/models?output_modalities=transcription).

These are measured wall-clock times from real OpenRouter API calls using **8 seconds of audio** and its transcript for cleanup. They are individual observations, not guaranteed latency:

| Stage | Model | Measured time |
| --- | --- | ---: |
| STT | `openai/gpt-4o-mini-transcribe` | **1.0 s** |
| STT | `openai/whisper-large-v3-turbo` | 2.2 s |
| STT | `microsoft/mai-transcribe-2` | 2.6 s |
| Cleanup | `google/gemini-2.5-flash-lite` | **1.0 s** |
| Cleanup | `openai/gpt-4.1-nano` | 1.4 s |
| Cleanup | `anthropic/claude-haiku-4.5` | 1.7 s |
| Cleanup | `openrouter/free` | **6.0 s** |

The cleanup picker puts those three fast cleanup choices first. `openrouter/free` routes to varying free models (the measurement routed to Nemotron-3-Ultra 550B); free variants and reasoning/thinking models can be slow and are marked as not recommended for dictation. You can still enter any model ID. Optional reasoning is disabled with OpenRouter's documented [`reasoning.enabled: false`](https://openrouter.ai/docs/guides/best-practices/reasoning-tokens); mandatory reasoning models may ignore or reject this setting. Cleanup requests use temperature 0 and a bounded output budget of roughly twice the input token estimate plus headroom. STT, cleanup, discovery, and the recording-start HEAD pre-warm reuse `URLSession.shared` for connection pooling.

Transcripts of three whitespace-separated words or fewer skip AI cleanup and paste immediately after local dictionary replacements. Longer cleanup has a **4-second deadline**. On error or timeout, Utter pastes the raw transcript unchanged and shows “Cleanup skipped (timed out/error). Pasted raw text.” for two seconds. History marks whether cleanup completed, was disabled, was skipped for a short transcript, timed out, or failed.

History details show **STT**, **Cleanup**, and **Total** timings. STT runs from recording stop through transcription completion; Cleanup measures the cleanup stage including fallback; Total runs from release/automatic stop to dispatching the paste shortcut, excluding clipboard restoration. Timings and cleanup status are also logged with `os.Logger` under subsystem `com.rajashekar.utter`, category `latency`; transcript content is not logged. Older history entries have no status or timings.

## Audio and privacy

`AVAudioEngine` captures microphone input, converts it to **mono 16 kHz**, and writes **16-bit signed little-endian PCM (LEI16) in a WAV container** in the system temporary directory. On stop, the complete file is sent as base64 JSON to `https://openrouter.ai/api/v1/audio/transcriptions`; no live streaming occurs. The temporary recording is deleted after success, error, or cancellation (a cancelled request deletes it when its asynchronous task unwinds). Force-quitting or a crash can leave `utter-*.wav` files in the system temp directory. Completed dictations persist raw and final text locally in SwiftData, with 30-day retention by default. Settings → Keep history offers Forever, 30 days, 7 days, or Off. Launch, new completions, and retention changes prune expired text. Off clears saved history and stops saving; the last prepared transcript stays in memory for manual copy. History never stores audio.

Audio uses about **1.92 MB per minute** (16,000 samples/second × 2 bytes/sample). At the **10-minute automatic stop**, the WAV file is about **19.2 MB**, or **25.6 MB after base64 encoding**, plus JSON overhead. OpenRouter documents a 25 MB audio-file cap on some provider routes; the WAV file stays below that cap, but providers with stricter request-body limits may require shorter recordings. Long recordings may also exceed the upstream processing timeout. If a provider rejects a recording or it times out, retry with a shorter recording. HTTP failures include the provider’s error message when available; API-key, credit, and timeout errors retain their specific guidance.

OpenRouter and its routed provider process your audio under their policies. See the [OpenRouter STT schema](https://openrouter.ai/docs/guides/overview/multimodal/stt). Requests use `input_audio.data` (raw base64), `input_audio.format: "wav"`, `model`, and `response_format: json`.

The optional hints seam uses documented `provider.options` prompts for OpenAI/Groq model families; unsupported families omit hints rather than sending an ignored top-level `prompt`. Settings → Dictionary… manages searchable vocabulary and optional “heard as → write as” replacements. Hints preserve creation order, remove duplicates, and are limited to 50 terms, 64 characters each, and 1,024 characters total. Replacements run after cleanup using case-insensitive whole-word matching; longer matching phrases win, and replacements do not cascade.

## Code map and M2 seams

- `Hotkey/`: pure `HotkeyGesture` timing reducer, with `HotkeyMonitor` adapting CGEventTap events and a monotonic timer.
- `Audio/`: `AudioRecording` and `AudioRecorder`; capture writes on a serial queue with a stop barrier before upload.
- `Transcription/`: `TranscriptionEngine`, request builder/decoder, OpenRouter transport and model discovery. API keys use the shared launch cache in `Settings/APIKeyStore` and private `FileAPIKeyStorage`.
- `Cleanup/`: `CleanupEngine.clean(_:context:)` with app bundle ID, name, process ID, and hints. M1 uses `PassthroughCleanupEngine`.
- `Insertion/`: multi-item/type `PasteboardSnapshot` and `TextInserter`.
- `Pipeline/`: injected dependencies, explicit idle → recording → transcribing → cleaning → inserting → idle/error states. Cancellation invalidates stale responses. `start(hints:)` supplies optional vocabulary to both engines. `onCompleted(DictationCompleted)` exposes raw/cleaned text, app context, and timestamp after successful insertion for M2 history.
- `Settings/AppSettings`: the single settings store for model and hotkey. The private API-key file and the system login service own key persistence and login registration respectively.
- `App/`, `UI/`: composition, menu, permission onboarding, non-activating overlay.

Open **History…** from the menu to search raw and cleaned text, browse dictations grouped by day, compare both texts, copy, delete, or clear all with confirmation. Only successful insertions are saved. The menu’s **Copy: [last transcript]** remains available even when insertion fails or history is Off.

- `Dictionary/`: SwiftData dictionary model, bounded hints, pure replacements, and dictionary editor.
- `History/`: shared personal-data store, text-only history model, retention settings, and history window.

LLM cleanup and per-app tone are owned by the separate M2a milestone.

## Verification

Swift Testing also verifies synthetic 48 kHz stereo audio converts to a readable mono 16 kHz, 16-bit little-endian PCM WAV file with the expected byte size and `wav` request format. It covers the pipeline state sequence, duplicate input, captured app/hints, cancellation and late responses, shutdown during transcription and clipboard restoration (including previously cancelled work), error recovery, recording timeout, failed insertion, hotkey timing/locking, OpenRouter JSON and errors, and pasteboard item/type preservation and concurrent-copy protection. Tests use mocks and private pasteboards; they do not record audio or paste into your apps.

API-key tests cover trimmed file round-trips, atomic replacement, `0600` file / `0700` directory permissions, empty-key deletion, cached read errors, failed saves, and exactly one persistence read across repeated transcription and cleanup requests, including live Save/Remove updates and unchanged missing-key errors.

The dictionary/history tests additionally cover replacement boundaries, case, punctuation, overlapping terms, non-cascading rules, hint limits and order, in-memory SwiftData CRUD/reload, successful-completion persistence, raw/cleaned search, and all retention modes.

Manual checklist (requires a person, real microphone, API key, and permissions):

- [ ] Add/edit/delete/search dictionary entries; confirm names reach live transcription and optional replacements appear in pasted text.
- [ ] Open History from the menu, select entries across days, search raw and cleaned text, copy, delete, and cancel/confirm Clear All.
- [ ] Relaunch to verify persistence; change retention to 7 days/30 days/Forever/Off and confirm pruning, with dictionary entries preserved.
- [ ] Confirm History stays closed at launch and the menu’s last-transcript copy still works with history Off.
- [ ] Development-signed app retains Accessibility permission across rebuilds; no Dock icon.
- [ ] First launch shows the checklist; all grants update live; denied/revoked permissions recover after restart.
- [ ] Save/replace/remove the API key; refresh models; change models; toggle launch at login. After an ad-hoc rebuild, launch, open Settings, and dictate repeatedly: no API-key password or Keychain dialogs.
- [ ] In TextEdit, hold Right Option and release: meter responds, pill keeps focus in TextEdit, transcript pastes.
- [ ] A short tap does nothing; double-tap locks; another tap stops; all four presets work.
- [ ] Esc cancels recording and in-flight transcription; no delayed text appears.
- [ ] Quit during transcription, after cancelling a request, and just after paste: Utter waits for audio deletion and restores the original clipboard (or preserves a new copy) before exiting.
- [ ] Switch apps while recording; insertion returns to the original app. Close that app; transcript remains copyable.
- [ ] Copy rich text/files before dictation; clipboard items/types return after paste. Copy something new during the delay; that new copy remains.
- [ ] Missing/invalid key, insufficient credits, offline/timeout, unavailable microphone, and no speech show clear errors.
- [ ] Full-screen/multiple displays preserve focus; 10-minute guard stops; temporary audio is removed.

Real microphone conversion, live event-tap behavior, TCC prompts, third-party app paste timing, paid OpenRouter transcription, login launch, and development-signed permission persistence need this manual pass.
