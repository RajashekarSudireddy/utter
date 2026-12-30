# Security policy

## Report a vulnerability privately

Use [GitHub Security Advisories for Utter](https://github.com/RajashekarSudireddy/utter/security/advisories): choose **Report a vulnerability** to open a private report to the maintainer. Do not disclose vulnerabilities, credentials, or personal dictation in public issues or pull requests.

If that button is unavailable, [open an issue](https://github.com/RajashekarSudireddy/utter/issues/new) requesting that the maintainer enable private vulnerability reporting, without including vulnerability details. That request is public; wait for a private reporting channel before sending details.

Include the affected version/commit, macOS version, impact, and minimal reproduction using synthetic data. Please allow time for investigation and a fix before public disclosure. Security fixes target the latest version; there is no commitment to backport fixes to older releases.

## API key and local data model

Utter stores your OpenRouter key as **plaintext**, not Keychain or encrypted storage, at:

```text
~/Library/Application Support/com.rajashekar.utter/openrouter-key
```

All whitespace and embedded `\r`/`\n` newlines are stripped when saving or reading the key so line-wrapped pastes cannot corrupt HTTP `Authorization` headers. The directory is enforced at **0700** permissions (including pre-existing directories), and `openrouter-key` is created via an owner-only **0600** temporary file and atomically renamed into place. Both the directory and `openrouter-key` set `URLResourceValues.isExcludedFromBackup = true` so Time Machine and standard backup daemons skip them. The app caches a successfully read key in memory (retrying if a transient file-read error occurred); **Save Key** and **Remove Key** update the running cache immediately, and **Remove Key** deletes the file. Legacy Keychain items are not read or removed automatically.

File permissions limit access by other ordinary local users; they do not protect the key from another process running as your user or an administrator. Utter is unsandboxed. Do not share the application-support folder, include it in bug reports, or commit credentials. Rotate a compromised key in OpenRouter and save the replacement in Utter.

`PersonalData.store` (along with any `-wal`/`-shm` SQLite sidecars) in the same **0700** folder contains dictionary entries and raw/final text history (plus app details, status, and timings); it is not app-encrypted, is enforced at owner-only **0600** permissions, and sets `isExcludedFromBackup = true`. History defaults to 30 days. Choosing **Clear All** or **Keep history → Off** deletes saved history records and runs SQLite `PRAGMA wal_checkpoint(TRUNCATE); VACUUM;` so deleted transcripts do not linger in `PersonalData.store-wal` (dictionary entries remain). Standard filesystem/SSD deletion and SQLite truncation are not hardware secure erasure and do not remove external copies made before backup exclusion or outside Time Machine.

Audio is captured into a temporary WAV in the user-private temporary directory, deleted after normal success, error, or cancellation. A crash/force-quit can leave `utter-*.wav` files in the system temporary directory. History does not store audio. When on-device speech is ready and detects silence, Utter reports `"No speech was detected"` locally without cloud upload. OpenRouter cloud STT fallback is **Off by default** (explicit opt-in under **Settings → Transcription**), so saving an OpenRouter key solely for AI cleanup never uploads microphone audio; audio is uploaded only when OpenRouter cloud STT or opt-in cloud STT fallback is enabled. Cloud cleanup (or non-English transcript translation when an OpenRouter key is saved) sends transcript text and bounded preferred-spelling vocabulary. OpenRouter and its routed providers control handling of uploaded data under their policies. Local mode makes no OpenRouter pre-warm or model-catalog requests. Utter has no telemetry. See [README privacy](README.md#privacy) and [architecture](docs/ARCHITECTURE.md) for details.

## Distribution

Official distribution is a **free, unsigned DMG**, using an ad-hoc signature without Developer ID signing or notarization. Release builds enable Hardened Runtime with `com.apple.security.device.audio-input` and disable base entitlement injection (`CODE_SIGN_INJECT_BASE_ENTITLEMENTS = NO`) so `com.apple.security.get-task-allow` is never embedded in shipped binaries (preventing unprivileged same-UID attachment from inheriting TCC grants). Download from [this repository's Releases](https://github.com/RajashekarSudireddy/utter/releases). macOS requires **Privacy & Security → Open Anyway** at first open and Accessibility/Input Monitoring grants can need renewal after updates. These steps do not replace source review or macOS security checks; follow the [installation/update instructions](README.md#install-dmg).
