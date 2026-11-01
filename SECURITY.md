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

The file has owner-only **0600** permissions in a **0700** directory. Saves atomically replace it with an already-private file. The app reads it once at launch and caches it in memory; **Save Key** and **Remove Key** update the running cache. Remove Key deletes the file. Legacy Keychain items are not read or removed automatically.

File permissions limit access by other ordinary local users; they do not protect the key from another process running as your user or an administrator. Utter is unsandboxed. Do not share the application-support folder, include it in bug reports, or commit credentials. Rotate a compromised key in OpenRouter and save the replacement in Utter.

`PersonalData.store` in the same folder contains dictionary entries and raw/final text history (plus app details, status, and timings); it is not app-encrypted. History defaults to 30 days. Choosing **Keep history → Off** clears saved history and stops saving; dictionary entries remain. Deletion is not a secure-erasure guarantee and does not remove copies from your backups.

Audio is captured into a temporary WAV, deleted after normal success, error, or cancellation. A crash/force-quit can leave `utter-*.wav` files in the system temporary directory. History does not store audio. Cloud STT, including automatic Apple fallback, sends audio to OpenRouter; cloud cleanup sends transcript text and vocabulary. OpenRouter and its routed providers control handling of uploaded data under their policies. Local engines still make payload-free model discovery/pre-warm requests. Utter has no telemetry. See [README privacy](README.md#privacy) and [architecture](docs/ARCHITECTURE.md) for details.

## Distribution

Official distribution is a **free, unsigned DMG**, using an ad-hoc signature without Developer ID signing or notarization. Download from [this repository's Releases](https://github.com/RajashekarSudireddy/utter/releases). macOS requires **Privacy & Security → Open Anyway** at first open and Accessibility/Input Monitoring grants can need renewal after updates. These steps do not replace source review or macOS security checks; follow the [installation/update instructions](README.md#install-dmg).
