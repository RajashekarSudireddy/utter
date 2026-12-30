# Utter

Hold a key, speak in any language, and paste polished English text into any Mac app.

Utter is a native macOS 26+ (Apple Silicon) menu-bar hold-to-talk dictation application built with a compiled **Blood (`0.0.28`) static core** and a thin native Swift/SwiftUI macOS shell, with zero third-party runtime dependencies.

## Features

- **Hold-to-talk anywhere:** dictate directly into the app you are already using.
- **Always outputs English:** speak in any language or mix languages (such as Telugu + English) and receive fluent English text.
- **Low-latency on-device speech:** prewarmed Apple `SpeechAnalyzer` processes audio live in memory with zero temporary audio files on disk in purely local mode.
- **AI cleanup:** prewarmed Apple Intelligence or OpenRouter models translate non-English speech to English, remove fillers, fix grammar, and resolve spoken self-corrections.
- **Per-app tone:** casual messages, formal email, and code-aware editing, with per-app overrides.
- **Personal dictionary:** preferred vocabulary hints and single-pass Unicode/CJK/code-safe “heard as → write as” replacements powered by a compiled Blood Trie.
- **Instant paste & safe clipboard restore:** zero activation delay when the target app is already focused, with non-blocking clipboard restoration after paste.
- **History with timings:** search raw and final text and inspect release-to-paste latency.
- **Private by design:** local transcription and local cleanup make zero cloud calls unless you opt in; no telemetry.

## Requirements

- macOS **26 or later** on **Apple Silicon** (`arm64`).
- Microphone, Accessibility, and Input Monitoring permissions.
- An **OpenRouter API key** only if you use cloud cleanup, cloud speech-to-text (STT), or opt-in cloud STT fallback. On-device STT works without a key once Apple speech assets are installed. Fresh installs default AI cleanup to **On-device** (Apple Intelligence) when Apple Intelligence is enabled, ready, and supports your current locale, and to **Off** otherwise.

## Install (DMG)

1. Download **`Utter-x.y.z.dmg`** from [Releases](https://github.com/RajashekarSudireddy/utter/releases).
2. Open the DMG and drag **Utter** to **Applications**. Launch it from there.
3. If macOS blocks the first open, go to **System Settings → Privacy & Security → Open Anyway**, then confirm **Open**. Utter is a free app distributed without an Apple Developer ID signature or notarization, so macOS cannot verify its developer. This approval is a one-time step for that installation; an update may prompt again.
4. In **Settings…** (**Permissions**, opened automatically on first launch), grant **Microphone**, **Accessibility**, and **Input Monitoring** under **System Settings → Privacy & Security**. Quit and reopen Utter if requested.

Utter lives in the menu bar and has no Dock icon when no window is open. See [Updating](#updating) for permission steps after replacing the app.

## Install from source

Requires:

- **Xcode 26 or later** (with the macOS 26 SDK) — tested on **Xcode 26+ in CI** and **Xcode 27 locally**.
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen)** (`brew install xcodegen`).
- **[Blood](https://blood-lang.org/) `0.0.28`** (`curl -fsSL https://blood-lang.org/install.sh | sh`, installed in `~/.blood/bin`).

```sh
git clone https://github.com/RajashekarSudireddy/utter.git && cd utter && ./install.sh
```

Use `./install.sh --no-reset` to replace `/Applications/Utter.app` without resetting Accessibility/Input Monitoring TCC entries. Follow the installer output, then grant permissions as needed.

## Development and Verification

Verify the Blood core (`blood/`), then build and test the macOS app outside the checkout directory so Desktop/iCloud Finder metadata cannot break `codesign` (`scripts/build-blood-core.sh` caches `libutter_core.a` outside the checkout at `~/Library/Caches/utter-blood/release`):

```sh
(cd blood && blood check && blood test --release)
bash scripts/test-blood-build.sh
xcodegen
xcodebuild -project Utter.xcodeproj -scheme Utter -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/utter-derived \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= test
xcodebuild -project Utter.xcodeproj -scheme Utter -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/utter-derived \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
```

When modifying installer or packaging scripts, also run:

```sh
shellcheck install.sh scripts/*.sh
bash scripts/test-install.sh
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for optional local signing (`signing.xcconfig`) and [scripts/README.md](scripts/README.md) for Release DMG packaging and verification.

## Get an OpenRouter key

1. Sign in at [openrouter.ai](https://openrouter.ai/).
2. Open **[Keys](https://openrouter.ai/keys)** and create an API key.
3. In Utter's menu bar, open **Settings…**, paste it into **OpenRouter → API key**, and click **Save Key** (whitespace and pasted line wraps are stripped automatically).
4. Select **OpenRouter** under **AI cleanup** to enable cloud cleanup, or **OpenRouter (cloud)** under **Transcription → STT engine** for cloud speech recognition. Saving a key for AI cleanup alone never uploads audio: **Fall back to OpenRouter if on-device speech is unavailable** under **Transcription** is **Off by default**.

Text cleanup with an economical model costs roughly a few cents per hour of dictation (an estimate, not a fixed rate). Cloud STT adds audio charges, and model choice, usage, and retries affect the total. Check [current model prices](https://openrouter.ai/models) and [Choosing models / speed](#choosing-models--speed). Use **Remove Key** in Settings to delete the saved key.

## Using Utter

1. Focus a text field in another app.
2. Hold **Right Option**, wait for the recording pill (about 150 ms), then speak in any language.
3. Release to finish. Utter transcribes and translates into English, optionally cleans up fillers and tone, and pastes into the app where you started.

**Double-tap Right Option** to lock recording; tap again to stop. **Esc** cancels active recording or pending pre-paste processing. Pressing other keys or extra modifiers aborts an armed/held gesture so normal keyboard shortcuts do not start dictation. Recordings stop automatically after **10 minutes**. Settings also offers Right Command, Fn, and Control + Option.

The menu bar shows the current status and offers:

- **Copy: [last transcript]** — recover the latest prepared text, including after a failed paste.
- **Cancel Dictation** — available while work is active.
- **History…** — search, compare, copy, delete, or clear saved dictations.
- **Settings…** (`⌘,`) — **Permissions** checklist, **Try Dictation** test box, speech asset downloads, engines, models, language, hotkey, OpenRouter key, dictionary, app tones, history retention, and launch at login (opens automatically on first launch or whenever required permissions are missing).
- **About Utter** — inspect version and build details.
- **Quit Utter** — cancel work and finish temporary-file deletion and clipboard restoration before exiting.

Keep the original app and insertion point open. Utter remembers the app, not a particular document or selection. Your clipboard restores about 350 ms after paste in the background unless you copy something new. Secure fields and apps that reject synthetic paste may require manual copy from the menu.

## Updating

Utter uses free, unsigned DMG distribution with ad-hoc code signing. The signature changes between builds, so **re-grant Accessibility and Input Monitoring after each update**.

1. Choose **Quit Utter** from its menu.
2. Download the new DMG from [Releases](https://github.com/RajashekarSudireddy/utter/releases) and replace **`/Applications/Utter.app`**. Open it and repeat **Open Anyway** if macOS asks.
3. Open **System Settings → Privacy & Security → Accessibility**. Turn Utter's access off, then on.
4. Do the same under **Privacy & Security → Input Monitoring**.
5. If either toggle does not stick, select the stale **Utter** entry, click **−** to remove it, then **+** and select the new **`/Applications/Utter.app`** (or click **Request Again** in **Settings…**). Enable its toggle. Repeat for the other permission if needed.
6. Quit and reopen Utter. Check **Settings…**, including Microphone if macOS requests it again.

## Choosing models / speed

For lowest release-to-paste latency, start with **On-device (Apple, live)** in **Settings → Transcription** and click **Download Speech Assets** for your language. Utter pre-prepares Apple's `SpeechAnalyzer` in the background, avoids temporary WAV disk writes when cloud fallback is off, skips activation waits when the target app is already focused, and detaches clipboard restoration so you can immediately dictate again. **Auto** uses the Mac's current locale for Apple speech; cloud STT detects the spoken language automatically (including multilingual or code-switched speech such as Telugu + English) and transcribes/translates into English. Choose a spoken language explicitly when needed. When a ready on-device recognizer hears no words, Utter reports `"No speech was detected"` locally without uploading audio. **Fall back to OpenRouter if on-device speech is unavailable** is **Off by default**.

For cloud STT, start with **`openai/gpt-4o-mini-transcribe`** or **`deepgram/nova-3`**. **Transcribe while speaking (cloud)** is on by default: it uploads speech chunks during recording, drops silent tails, bypasses mid-stream concurrency limits for the final tail chunk on release, and uses a dedicated HTTP/2 keep-alive session with coalesced connection prewarming. Turn it off to upload a complete recording only after stopping. Transient chunk errors cause a full-recording retry and may increase cost.

Fresh installs default AI cleanup to **On-device** (Apple Intelligence) when ready and supported for the current locale, and **Off** otherwise. On-device cleanup retains a prewarmed `LanguageModelSession` matching the active app tone and preferred spellings. For cloud cleanup, start with **`google/gemini-2.5-flash-lite`**. When non-English speech is detected in a transcript, Utter automatically translates it into fluent English using OpenRouter (when an API key is saved) or on-device Apple Intelligence (when available), even if AI cleanup is set to **On-device** or **Off**. App tones apply when cleanup runs; override them in **Settings → App tone overrides**.

Historical single-run OpenRouter provider reference timings (not guarantees):

| Stage / model | Observed time |
| --- | --- |
| STT: `openai/gpt-4o-mini-transcribe` | 1.1–1.5 s for 8.5 s audio; 0.8 s for 1.6 s audio |
| STT: `deepgram/nova-3` | 1.6–1.8 s for 8.5 s audio; 1.0–1.3 s for 1.6 s audio |
| STT: `microsoft/mai-transcribe-2` | 2.2–2.4 s for 8.5 s audio; 0.75–1.7 s for 1.6 s audio |
| STT: `meta/muse-voice-transcribe-1.0` | 3.3–5.0 s for 8.5 s audio |
| Cleanup: `google/gemini-2.5-flash-lite` | 1.8 s default routing; 0.96 s latency routing (used by Utter) |

Free and reasoning models can be slower. Short English space-delimited transcripts (three words or fewer, outside Code tone) skip AI cleanup, whereas non-English or mixed-language transcripts of any length always run translation/cleanup so the output is in English. Cleanup falls back to raw text after an error or a four-second deadline; personal dictionary replacements still apply on all paths. **History…** shows your own STT, Cleanup, and Total timings.

## Privacy

- **Audio leaves your Mac only for OpenRouter cloud STT or opt-in cloud STT fallback.** Cloud STT fallback (**Settings → Transcription → Fall back to OpenRouter if on-device speech is unavailable**) is **Off by default**, so saving an OpenRouter key solely for AI cleanup never uploads microphone audio. In purely local on-device mode, audio is processed in memory without writing a temporary WAV file to disk. When on-device speech is ready and detects no words, Utter reports `"No speech was detected"` locally without cloud upload.
- **Transcript text leaves your Mac only for OpenRouter cleanup or non-English translation with a saved key.** When OpenRouter cleanup is selected—or when a transcript requires English translation and an OpenRouter key is saved—Utter sends the transcript text and bounded preferred-spelling dictionary hints to OpenRouter. Dictating in English with **On-device** or **Off** cleanup (or without a saved OpenRouter key) keeps text processing local. All OpenRouter network requests use Apple's audited system TLS (`URLSession`). OpenRouter and its routed providers handle submitted data under their own policies; see [OpenRouter's data policy](https://openrouter.ai/docs/guides/privacy/data-collection).
- **Local data:** `~/Library/Application Support/com.rajashekar.utter/` (`0700` directory permissions, excluded from Time Machine/backups via `isExcludedFromBackup`) contains `openrouter-key` (plaintext with all whitespace and embedded newlines stripped, owner-only `0600` permissions, backup-excluded) and `PersonalData.store` (SwiftData dictionary and text history, plus `-wal`/`-shm` sidecars, owner-only `0600` permissions, backup-excluded). The key is not encrypted or stored in Keychain. Preferences live in macOS UserDefaults.
- **History:** raw and final text, app details, cleanup status, and timings are saved after successful insertion. Retention defaults to **30 days**; Settings → Keep history offers **Forever**, **30 days**, **7 days**, or **Off**. Clearing history (**Clear All** or **Keep history → Off**) deletes saved records and runs SQLite `PRAGMA wal_checkpoint(TRUNCATE); VACUUM;` synchronously so deleted transcripts do not linger in `PersonalData.store-wal`, while preserving the dictionary. The latest prepared text remains in memory for manual copy.
- **No telemetry. No audio saved in history. No OpenRouter calls in local mode.** When cloud STT or opt-in cloud fallback is active, capture uses a temporary WAV deleted after success, error, or cancellation (a crash or force-quit can leave `utter-*.wav` files in the system temporary directory). Recording-start OpenRouter pre-warm (`HEAD /api/v1/models`) and model-catalog requests run only when OpenRouter (or cloud STT fallback) is enabled; local mode makes zero OpenRouter network calls. Apple speech asset downloads use Apple's system asset service.

See [SECURITY.md](SECURITY.md) for the key-storage model and private vulnerability reporting.

## Troubleshooting

**The hotkey doesn't respond.** Check **System Settings → Privacy & Security → Input Monitoring**, enable Utter, then quit and reopen it. Check Microphone and the selected hotkey in **Settings…** too. After an update, follow [Updating](#updating) or open **Settings…** and click **Request Again** if Utter is missing from Privacy & Security.

**Text isn't pasted.** Enable **Accessibility** for the current Utter app and restart it. Keep the original app open and a text field focused. Use **Copy: [last transcript]** if an app rejects paste; after updates, remove and re-add the Accessibility entry (or use **Settings…**) as described above.

**OpenRouter returns HTTP 401 or 402.** 401 means the key was rejected: create or copy a valid key and click **Save Key** again (Utter automatically strips spaces and line breaks). 402 means insufficient credits: add credits in OpenRouter. Cleanup errors fall back to raw text with dictionary replacements, so check your key and credits if cleanup repeatedly skips.

**Cleanup was skipped.** Fresh installs default to **On-device** when Apple Intelligence is ready and supports the current locale, and **Off** otherwise. Short English non-Code transcripts of three words or fewer skip AI cleanup (non-English transcripts always run translation/cleanup). Longer requests fall back to raw text (still applying your personal dictionary) on errors, context limits, or after four seconds. Choose a faster model, check your key/credits/network, or verify Apple Intelligence availability and locale support for On-device cleanup. History records the reason.

**How do I use Fn?** Select **Fn** in Utter Settings, then set **System Settings → Keyboard → Press 🌐 key to → Do Nothing** so the system action does not interfere.

**On-device speech asks for a download or reports an error.** In Settings → Transcription, choose your language and **Download Speech Assets**. Wait for **Ready** before dictating. Retry with a network connection if the download fails. If a ready recognizer hears silence, Utter reports `"No speech was detected"` without using the cloud. If language reservations are full, stop dictation and retry; Utter can release an unused reservation. Unsupported languages or missing assets only fall back to OpenRouter if you enable **Fall back to OpenRouter if on-device speech is unavailable** in Settings → Transcription and save an API key. Apple Intelligence cleanup has a separate model download controlled by macOS.

## Repository Structure and Docs

- [`blood/`](blood) — Blood `0.0.28` static core workspace (`utter_hotkey`, `utter_dictionary`, `utter_audio`, `utter_cleanup`, `utter_openrouter`, `utter_state`, and `utter_core` C ABI).
- [`Utter/`](Utter) — Thin native macOS 26 Swift/SwiftUI shell (`Core` FFI bridge, `App`, `Pipeline`, `Hotkey`, `Audio`, `Transcription`, `Cleanup`, `Dictionary`, `History`, `Insertion`, `Settings`, `UI`).
- [`UtterTests/`](UtterTests) — Swift Testing unit, Swift↔Blood FFI bridge/concurrency, and performance benchmark suites.
- [`project.yml`](project.yml) & [`Config.xcconfig`](Config.xcconfig) — XcodeGen manifest and build configuration (generated `Utter.xcodeproj/`, `DerivedData/`, `dist/`, `.blood/`, and local `signing.xcconfig` are gitignored).
- [`install.sh`](install.sh) & [`scripts/`](scripts) — Source installer, Blood staticlib builder/tests, DMG packaging, and shell verification scripts.
- **Documentation:** [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) (system design & contracts), [AGENTS.md](AGENTS.md) (agent working rules & validation gates), [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), [scripts/README.md](scripts/README.md), and [CHANGELOG.md](CHANGELOG.md).

## License

[MIT](LICENSE) © 2026 Rajashekar Sudireddy.

## Acknowledgements

Built with [Blood](https://blood-lang.org/) (`0.0.28`) for the static core; Apple's SwiftUI, AVFoundation, Speech, Foundation Models, NaturalLanguage, and SwiftData for the native macOS shell; [OpenRouter](https://openrouter.ai/) for optional cloud models; and [XcodeGen](https://github.com/yonaskolb/XcodeGen) for project generation.
