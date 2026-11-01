# Utter

Hold a key, speak, and paste polished text into any Mac app.

<!-- TODO: Add screenshots of the unified Home and Setup screens and a demo recording. -->

## Features

- **One main window:** Home, History, Dictionary, Settings, and About in a sidebar, with setup built in.
- **Home dashboard:** readiness, a dictation trial, and history-based usage and time-saved estimates.

- **Hold-to-talk anywhere:** dictate into the app you're already using.
- **Live on-device transcription:** Apple speech processes audio while you speak.
- **AI cleanup:** remove fillers, fix grammar, and resolve spoken self-corrections.
- **Per-app tone:** casual messages, formal email, and code-aware editing, with overrides.
- **Personal dictionary:** preferred spellings and “heard as → write as” replacements.
- **History with timings:** search raw and final text and inspect release-to-paste latency.
- **Private by design:** local transcription and optional local cleanup; no telemetry.

## Requirements

- macOS **26 or later** on **Apple Silicon**.
- Microphone, Accessibility, and Input Monitoring permissions.
- An **OpenRouter API key** for cloud cleanup or cloud speech-to-text (STT), including fallback. On-device STT works without a key once speech assets are installed. Cleanup can be **Off** or **On-device** using Apple Intelligence; the latter requires Apple Intelligence to be enabled and its model ready.

## Install (DMG)

1. Download **`Utter-x.y.z.dmg`** from [Releases](https://github.com/RajashekarSudireddy/utter/releases).
2. Open the DMG and drag **Utter** to **Applications**. Launch it from there.
3. If macOS blocks the first open, go to **System Settings → Privacy & Security → Open Anyway**, then confirm **Open**. Utter is a free app distributed without an Apple Developer ID signature or notarization, so macOS cannot verify its developer. This approval is a one-time step for that installation; an update may prompt again.
4. In Utter's permission checklist, grant **Microphone**, **Accessibility**, and **Input Monitoring** under **System Settings → Privacy & Security**. Quit and reopen Utter if requested.

Utter opens its main window at launch, including when launched at login. Its Dock icon appears while the window is open; closing the window keeps Utter running in the menu bar. See [Updating](#updating) for permission steps after replacing the app.

## Install from source

Requires **Xcode 26 or later (with the macOS 26 SDK)** and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). Tested on **Xcode 26.6 in CI** and **Xcode 27.1 locally**.

```sh
git clone https://github.com/RajashekarSudireddy/utter.git && cd utter && ./install.sh
```

Follow the installer output, then grant the same permissions as the DMG build. For development builds, tests, and optional local signing, see [CONTRIBUTING.md](CONTRIBUTING.md).

## Get an OpenRouter key

1. Sign in at [openrouter.ai](https://openrouter.ai/).
2. Open **[Keys](https://openrouter.ai/keys)** and create an API key.
3. In Utter's menu bar, open **Settings…**, paste it into **OpenRouter → API key**, and click **Save Key**.
4. Select **OpenRouter** under **AI cleanup** to enable cloud cleanup, or **OpenRouter (cloud)** under **Transcription → STT engine** for cloud speech recognition.

Text cleanup with an economical model can cost a few cents per hour of dictation; this is an estimate, not a fixed rate. Cloud STT adds audio charges, and model choice, usage, and retries affect the total. Check [current model prices](https://openrouter.ai/models) and [Choosing models / speed](#choosing-models--speed). Use **Remove Key** in Settings to delete the saved key.

## Using Utter

Utter opens Home at launch, or Setup when onboarding or permissions need attention. Close the window to keep dictating from the menu bar; choose **Open Utter** to reopen it.

1. Focus a text field in another app.
2. Hold **Right Option**, wait for the recording pill (about 150 ms), then speak.
3. Release to finish. Utter transcribes, optionally cleans up, and pastes into the app where you started.

**Double-tap Right Option** to lock recording; tap again to stop. **Esc** cancels recording or pending processing. Recordings stop automatically after **10 minutes**. Settings also offers Right Command, Fn, and Control + Option. Modifier shortcuts can still affect the focused app.

The menu bar shows the current status and offers:

- **Copy: [last transcript]** — recover the latest prepared text, including after a failed paste.
- **Cancel Dictation** — available while work is active.
- **Open Utter** — open the Home dashboard.
- **History…** — search, compare, copy, delete, or clear saved dictations.
- **Settings…** — engines, models, language, hotkey, app tones, history retention, and launch at login.
- **Setup…** — reopen the setup and permission checklist.
- **Quit Utter** — cancel work and finish temporary-file deletion and clipboard restoration before exiting.

Keep the original app and insertion point open. Utter remembers the app, not a particular document or selection. Your clipboard is restored about 350 ms after paste unless you copied something new. Secure fields and apps that reject synthetic paste may require manual copy from the menu.

## Updating

Utter uses free, unsigned DMG distribution with ad-hoc code signing. The signature changes between builds, so **re-grant Accessibility and Input Monitoring after each update**.

1. Choose **Quit Utter** from its menu.
2. Download the new DMG from [Releases](https://github.com/RajashekarSudireddy/utter/releases) and replace **`/Applications/Utter.app`**. Open it and repeat **Open Anyway** if macOS asks.
3. Open **System Settings → Privacy & Security → Accessibility**. Turn Utter's access off, then on.
4. Do the same under **Privacy & Security → Input Monitoring**.
5. If either toggle does not stick, select the stale **Utter** entry, click **−** to remove it, then **+** and select the new **`/Applications/Utter.app`**. Enable its toggle. Repeat for the other permission if needed.
6. Quit and reopen Utter. Check **Setup…**, including Microphone if macOS requests it again.

## Choosing models / speed

For low delay after release, start with **On-device (Apple, live)** in Settings → Transcription and click **Download Speech Assets** for your language. **Auto** uses the Mac's current locale for Apple speech; cloud STT detects the language. Choose a language explicitly when needed.

For cloud STT, start with **`openai/gpt-4o-mini-transcribe`** or **`deepgram/nova-3`**. **Transcribe while speaking (cloud)** is on by default: it uploads chunks during recording, leaving a smaller tail after release. Turn it off to upload a complete recording only after stopping. Failed chunks cause a full-recording retry and may increase cost.

Cleanup defaults to **Off**. For cloud cleanup, start with **`google/gemini-2.5-flash-lite`**. **On-device** uses Apple Intelligence. App tones apply when cleanup is enabled; override them in **Settings → App tone overrides**.

These are individual historical OpenRouter wall-clock measurements carried forward from this project's earlier README, not benchmarks or guarantees:

| Stage / model | Observed time |
| --- | --- |
| STT: `openai/gpt-4o-mini-transcribe` | 1.1–1.5 s for 8.5 s audio; 0.8 s for 1.6 s audio |
| STT: `deepgram/nova-3` | 1.6–1.8 s for 8.5 s audio; 1.0–1.3 s for 1.6 s audio |
| STT: `microsoft/mai-transcribe-2` | 2.2–2.4 s for 8.5 s audio; 0.75–1.7 s for 1.6 s audio |
| STT: `meta/muse-voice-transcribe-1.0` | 3.3–5.0 s for 8.5 s audio |
| Cleanup: `google/gemini-2.5-flash-lite` | 1.8 s default routing; 0.96 s latency routing (used by Utter) |

One measured dictation took **3.9 s release→paste** (2.7 s STT + 1.0 s cleanup, plus insertion). Apple live and chunked cloud release-to-paste latency still need real-microphone measurements. Free and reasoning models can be slower. Cleanup skips transcripts of three words or fewer and falls back to raw text after an error or a four-second deadline. **History…** shows your own STT, Cleanup, and Total timings.

## Privacy

- **Audio leaves your Mac only for cloud STT**, including automatic OpenRouter fallback if Apple speech assets are missing, the locale is unsupported, or Apple transcription fails/returns no text. Utter shows a fallback notice; without a key, that fallback fails. Installed, successful Apple transcription runs locally.
- **Transcript text leaves your Mac only for OpenRouter cleanup.** Cloud requests also include bounded dictionary vocabulary when applicable. Choose **On-device** or **Off** cleanup to keep cleanup local. OpenRouter and its routed providers handle submitted data under their own policies; see [OpenRouter's data policy](https://openrouter.ai/docs/guides/privacy/data-collection).
- **Local data:** `~/Library/Application Support/com.rajashekar.utter/` contains `openrouter-key` (plaintext, owner-only `0600` permissions, in a `0700` directory) and `PersonalData.store` (SwiftData dictionary and text history, with possible database sidecars). The key is not encrypted or stored in Keychain. Preferences live in macOS UserDefaults.
- **History:** raw and final text, app details, cleanup status, and timings are saved after successful insertion. Retention defaults to **30 days**; Settings → Keep history offers **Forever**, **30 days**, **7 days**, or **Off**. Off clears saved history and stops saving, preserving the dictionary. The latest prepared text remains in memory for manual copy.
- **No telemetry. No audio saved in history.** Capture uses a temporary WAV that is deleted after success, error, or cancellation. A crash or force-quit can leave `utter-*.wav` files in the system temporary directory. Model-list requests and a recording-start connection pre-warm contact OpenRouter even with local engines; they contain no dictation audio or text. Apple asset downloads also need a network connection.

See [SECURITY.md](SECURITY.md) for the key-storage model and private vulnerability reporting.

## Troubleshooting

**The hotkey doesn't respond.** Check **System Settings → Privacy & Security → Input Monitoring**, enable Utter, then quit and reopen it. Check Microphone and the selected hotkey in Settings too. After an update, follow [Updating](#updating), including removing the stale entry if necessary.

**Text isn't pasted.** Enable **Accessibility** for the current Utter app and restart it. Keep the original app open and a text field focused. Use **Copy: [last transcript]** if an app rejects paste; after updates, remove and re-add the Accessibility entry as described above.

**OpenRouter returns HTTP 401 or 402.** 401 means the key was rejected: create or copy a valid key and **Save Key** again. 402 means insufficient credits: add credits in OpenRouter. Cleanup errors fall back to raw text, so check your key and credits if cleanup repeatedly skips.

**Cleanup was skipped.** It is Off by default, and transcripts of three words or fewer always skip AI cleanup. Longer requests use raw text on errors or after four seconds. Choose a faster model, check your key/credits/network, or check Apple Intelligence availability for On-device cleanup. History records the reason.

**How do I use Fn?** Select **Fn** in Utter Settings, then set **System Settings → Keyboard → Press 🌐 key to → Do Nothing** so the system action does not interfere.

**On-device speech asks for a download or uses the cloud.** In Settings → Transcription, choose your language and **Download Speech Assets**. Wait for **Ready** before dictating. Retry with a network connection if the download fails. If language reservations are full, stop dictation and retry; Utter can release an unused reservation. Unsupported languages use cloud fallback. Apple Intelligence cleanup has a separate model download controlled by macOS.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for setup, tests, and bug reports, and [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the implementation. Participation follows our [Code of Conduct](CODE_OF_CONDUCT.md). Changes are recorded in [CHANGELOG.md](CHANGELOG.md).

## License

[MIT](LICENSE) © 2026 Rajashekar Sudireddy.

## Acknowledgements

Built with Apple's SwiftUI, AVFoundation, Speech, Foundation Models, and SwiftData; [OpenRouter](https://openrouter.ai/) for optional cloud models; and [XcodeGen](https://github.com/yonaskolb/XcodeGen) for project generation.
