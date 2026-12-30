# Packaging, Build Scripts, and Releasing

Utter ships as a free, ad-hoc signed DMG, without Developer ID signing or notarization. No paid Apple Developer account or signing secrets are needed.

## Scripts

| Script | Purpose |
| --- | --- |
| `install.sh` (repo root) | Source installer: verifies macOS 26+, Apple Silicon, Xcode 26+ SDK, and Blood (`0.0.28`), builds the Blood core static library, runs `xcodegen` + Release `xcodebuild`, atomically replaces `/Applications/Utter.app`, and optionally resets stale TCC grants (`--no-reset` keeps them). |
| `scripts/build-blood-core.sh` | Compiles `blood/` (`utter_core`) into `libutter_core.a` and generates `UtterCore.h` via `blood build utter_core --emit staticlib --emit-header ... --rt-prefix utter_rt`. Uses an external cache (`~/Library/Caches/utter-blood/<config>` with its own `blood-db` so `blood/.blood/` is never created and Desktop/iCloud xattrs do not pollute outputs). Invoked by `install.sh` and Xcode's pre-build script. |
| `scripts/test-blood-build.sh` | End-to-end shell test suite for `scripts/build-blood-core.sh`: validates flag parsing, missing/invalid compiler diagnostics, `--release` and `--debug` builds, exported `utter_core_version` symbols (`nm -gU`), `--header-out` sync and unchanged-mtime preservation, incremental rebuild skipping, `--force`, stale/mode-switch rebuilds, `~/.blood/bin/blood` fallback discovery, and clean `blood/.blood` state. |
| `scripts/test-install.sh` | Stubbed shell test suite for `install.sh`: validates CLI flags, Blood toolchain preflight and pre-Xcode build ordering, user-scoped quit/SIGTERM fallback, atomic staging/rollback, and post-install LaunchServices/TCC resets. |
| `scripts/select-ci-xcode.sh` | Selects the newest stable Xcode 26+ installation with a macOS 26+ SDK on GitHub Actions `macos-26` arm64 runners. |
| `scripts/make-dmg.sh` | Strips extended attributes on a staged copy of `Utter.app`, verifies ad-hoc signature and Release entitlements, and builds compressed `dist/Utter-<version>.dmg` + `.sha256` with `diskutil image`. |
| `scripts/test-dmg.sh` | Verifies `.sha256`, mounts the DMG read-only, and checks the `/Applications` symlink, signature, and Release entitlements. |

### `scripts/build-blood-core.sh` options

```sh
scripts/build-blood-core.sh [--debug | --release] [--out-dir DIR] [--header-out PATH] [--force] [--help]
```

- `--release` (default) builds with Blood `--release` into `${UTTER_BLOOD_OUT_DIR:-$HOME/Library/Caches/utter-blood/release}`.
- `--debug` builds with Blood `--dev` into `${UTTER_BLOOD_OUT_DIR:-$HOME/Library/Caches/utter-blood/debug}`.
- `--out-dir DIR` overrides the output directory for `libutter_core.a`, `UtterCore.h`, and `blood-db`.
- `--header-out PATH` syncs the generated `UtterCore.h` to `PATH` only when contents change (preserving mtime to avoid unnecessary Swift recompiles).
- `--force` rebuilds even when outputs and the `.utter-blood-stamp` manifest match all `blood/**/*.blood` sources.
- Environment overrides: `UTTER_BLOOD_BIN` (explicit compiler path) and `UTTER_BLOOD_OUT_DIR` (default `--out-dir`). When unset, the script checks `blood` on `PATH`, then `$HOME/.blood/bin/blood`.

## Releasing

1. Update `MARKETING_VERSION` (starting at `0.1.0`) and increment `CURRENT_PROJECT_VERSION` (starting at `1`) in `project.yml`. Info.plist expands these values; do not edit versions there.
2. Merge the version change after CI passes. CI uses the newest stable `macos-*` runner, `macos-26` (Apple Silicon), installs Blood `0.0.28` (matching `blood/workspace.blood`), and runs `scripts/select-ci-xcode.sh` to dynamically select the newest stable Xcode 26+ installation carrying the macOS 26+ SDK. See the [runner image inventory](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md). If no compatible Xcode/SDK is present, the job fails with an actionable error.
3. Tag the merged commit and push it: `git tag v0.1.0 && git push origin v0.1.0` (use the new version). Pre-release suffixes are ignored by the workflow trigger, and the release workflow rejects tags that do not match `^v[0-9]+\.[0-9]+\.[0-9]+$` and `MARKETING_VERSION`.
4. The workflow runs `shellcheck`, `scripts/test-install.sh`, installs Blood `0.0.28`, runs `blood check && blood test --release`, builds `libutter_core.a` via `scripts/build-blood-core.sh --release`, runs `UtterTests`, builds Release with `CODE_SIGN_IDENTITY=-`, verifies the ad-hoc signature, Hardened Runtime, and Release entitlements (`com.apple.security.device.audio-input` without `get-task-allow`), packages and tests `Utter-<version>.dmg`, then publishes the DMG, its `.sha256`, generated release notes, and first-launch instructions. A human should download the DMG on another Mac and check Gatekeeper's Open Anyway flow and permissions.

## Local verification

Install the Blood toolchain (`0.0.28`, matching `blood/workspace.blood`) if not already present:

```sh
curl -fsSL https://blood-lang.org/install.sh | BLOOD_VERSION=0.0.28 sh
export PATH="$HOME/.blood/bin:$PATH"
```

Run the full script, Blood, app, and DMG verification checks:

```sh
./install.sh --help
shellcheck install.sh scripts/*.sh
bash scripts/test-install.sh
(cd blood && blood check && blood test --release && blood lint)
bash scripts/test-blood-build.sh
scripts/build-blood-core.sh --release --header-out Utter/Core/UtterCore.h
xcodegen
xcodebuild -project Utter.xcodeproj -scheme Utter -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$HOME/Library/Caches/utter-build" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
xcodebuild -project Utter.xcodeproj -scheme Utter \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$HOME/Library/Caches/utter-build" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= test
scripts/make-dmg.sh "$HOME/Library/Caches/utter-build/Build/Products/Release/Utter.app" 0.1.0
scripts/test-dmg.sh dist/Utter-0.1.0.dmg
```

Always build outside the checkout: iCloud-synced folders can add Finder metadata that causes CodeSign's “resource fork, Finder information, or similar detritus not allowed” error. Both `scripts/build-blood-core.sh` and the Xcode commands write build artifacts under `~/Library/Caches/`. The packager clears extended attributes on a temporary copy and verifies Release entitlements before creating a compressed UDZO image with `diskutil image`. It uses built-in macOS tools and skips Finder positioning/AppleScript so it also works without a desktop session in CI.

`./install.sh` checks `$HOME/.blood/bin` and `blood` (or `UTTER_BLOOD_BIN`), compiles the Blood core via `scripts/build-blood-core.sh --release` before `xcodegen`/`xcodebuild`, builds Release, quits any current-user Utter instance (falling back to `SIGTERM` if AppleEvents cannot reach it), replaces `/Applications/Utter.app`, unregisters the DerivedData staging bundle from LaunchServices, resets Accessibility and Input Monitoring TCC grants plus `permissions.*Requested` flags in UserDefaults, then launches Utter. Use `--no-reset` to skip resets. Do not run it fully just to test a PR: it replaces the installed app. If Blood is missing it fails with installation instructions (`curl -fsSL https://blood-lang.org/install.sh | sh`). If XcodeGen is missing it installs it with Homebrew; if Homebrew itself is missing it prints instructions without installing it.

For downloaded builds, drag Utter into Applications, eject the DMG, try opening Utter, then choose **System Settings → Privacy & Security → Open Anyway**. Grant Accessibility, Input Monitoring, and Microphone access when asked. After each update, quit Utter, reset stale permissions and request flags:

```sh
tccutil reset Accessibility com.rajashekar.utter
tccutil reset ListenEvent com.rajashekar.utter
defaults delete com.rajashekar.utter permissions.accessibilityRequested 2>/dev/null || true
defaults delete com.rajashekar.utter permissions.inputMonitoringRequested 2>/dev/null || true
```

Then reopen Utter (or choose **Settings…** from its menu bar icon) and grant access again. These permissions track signatures, which change with ad-hoc builds.
