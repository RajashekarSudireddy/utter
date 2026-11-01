#!/bin/bash
set -euo pipefail

# macos-26 is the newest stable macos-* image; its arm64 image includes Xcode 26.6.
# https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md
xcode=/Applications/Xcode_26.6.app/Contents/Developer
if [[ ! -d "$xcode" ]]; then
  echo '::error::Expected Xcode 26.6 on macos-26. Update the runner/Xcode selection; macOS 26 SDK support is required.'
  exit 1
fi
sudo xcode-select --switch "$xcode"
xcodebuild -version
sdk_version=$(xcrun --sdk macosx --show-sdk-version)
if [[ "$(uname -m)" != arm64 || "${sdk_version%%.*}" -lt 26 || "$(sw_vers -productVersion | cut -d. -f1)" -lt 26 ]]; then
  echo '::error::Utter requires an arm64 runner on macOS 26+ with the macOS 26 SDK or newer. Build and tests cannot be skipped.'
  exit 1
fi
printf 'Using macOS SDK %s on arm64\n' "$sdk_version"
# Expose the selected compiler version so derived data never crosses toolchains.
printf 'xcode-build=%s\n' "$(xcodebuild -version | awk '/Build version/ {print $3}')" >> "$GITHUB_OUTPUT"
