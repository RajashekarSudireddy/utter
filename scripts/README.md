# Releasing

Utter ships as a free, ad-hoc signed DMG, without Developer ID signing or notarization. No paid Apple Developer account or signing secrets are needed.

1. Update `MARKETING_VERSION` (starting at `0.1.0`) and increment `CURRENT_PROJECT_VERSION` (starting at `1`) in `project.yml`. Info.plist expands these values; do not edit versions there.
2. Merge the version change after CI passes. CI uses the newest stable `macos-*` runner, `macos-26` (Apple Silicon), and `scripts/select-ci-xcode.sh` dynamically selects the newest stable Xcode 26+ installation carrying the macOS 26+ SDK. See the [runner image inventory](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md). If no compatible Xcode/SDK is present, the job fails with an actionable error.
3. Tag the merged commit and push it: `git tag v0.1.0 && git push origin v0.1.0` (use the new version). Pre-release suffixes are ignored by the workflow trigger, and the release workflow rejects tags that do not match `^v[0-9]+\.[0-9]+\.[0-9]+$` and `MARKETING_VERSION`.
4. The workflow runs `shellcheck`, `scripts/test-install.sh`, and `UtterTests`, builds Release with `CODE_SIGN_IDENTITY=-`, verifies the ad-hoc signature, Hardened Runtime, and Release entitlements (`com.apple.security.device.audio-input` without `get-task-allow`), packages and tests `Utter-<version>.dmg`, then publishes the DMG, its `.sha256`, generated release notes, and first-launch instructions. A human should download the DMG on another Mac and check Gatekeeper's Open Anyway flow and permissions.

## Local verification

```sh
./install.sh --help
shellcheck install.sh scripts/*.sh
bash scripts/test-install.sh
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

Always build outside the checkout: iCloud-synced folders can add Finder metadata that causes CodeSign's “resource fork, Finder information, or similar detritus not allowed” error. The packager clears extended attributes on a temporary copy and verifies Release entitlements before creating a compressed UDZO image with `diskutil image`. It uses built-in macOS tools and skips Finder positioning/AppleScript so it also works without a desktop session in CI.

`./install.sh` builds Release, quits any current-user Utter instance (falling back to `SIGTERM` if AppleEvents cannot reach it), replaces `/Applications/Utter.app`, unregisters the DerivedData staging bundle from LaunchServices, resets Accessibility and Input Monitoring TCC grants plus `permissions.*Requested` flags in UserDefaults, then launches Utter. Use `--no-reset` to skip resets. Do not run it fully just to test a PR: it replaces the installed app. If XcodeGen is missing it installs it with Homebrew; if Homebrew itself is missing it prints instructions without installing it.

For downloaded builds, drag Utter into Applications, eject the DMG, try opening Utter, then choose **System Settings → Privacy & Security → Open Anyway**. Grant Accessibility, Input Monitoring, and Microphone access when asked. After each update, quit Utter, reset stale permissions and request flags:

```sh
tccutil reset Accessibility com.rajashekar.utter
tccutil reset ListenEvent com.rajashekar.utter
defaults delete com.rajashekar.utter permissions.accessibilityRequested 2>/dev/null || true
defaults delete com.rajashekar.utter permissions.inputMonitoringRequested 2>/dev/null || true
```

Then reopen Utter (or choose **Settings…** from its menu bar icon) and grant access again. These permissions track signatures, which change with ad-hoc builds.
