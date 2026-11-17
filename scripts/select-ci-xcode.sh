#!/bin/bash
set -euo pipefail

if [[ "$(uname -m)" != arm64 || "$(sw_vers -productVersion | cut -d. -f1)" -lt 26 ]]; then
  echo '::error::Utter requires an arm64 runner on macOS 26+ with the macOS 26 SDK or newer. Build and tests cannot be skipped.'
  exit 1
fi

# Dynamically discover the newest installed Xcode >= 26 carrying a macOS 26+ SDK.
# Prefer stable releases over beta/RC builds so runner image updates (e.g. Xcode 26.7+) never break CI.
candidates=""
shopt -s nullglob
for app in /Applications/Xcode*.app; do
  dev_dir="$app/Contents/Developer"
  plist="$app/Contents/Info.plist"
  [[ -d "$dev_dir" && -f "$plist" ]] || continue
  xcode_ver=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null || true)
  [[ -n "$xcode_ver" && "${xcode_ver%%.*}" =~ ^[0-9]+$ && "${xcode_ver%%.*}" -ge 26 ]] || continue
  sdk_ver=$(DEVELOPER_DIR="$dev_dir" xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)
  [[ -n "$sdk_ver" && "${sdk_ver%%.*}" =~ ^[0-9]+$ && "${sdk_ver%%.*}" -ge 26 ]] || continue
  app_name=$(basename "$app")
  if [[ "$app_name" == *[Bb]eta* || "$app_name" == *RC* || "$app_name" == *rc* ]]; then
    tier=0
  else
    tier=1
  fi
  candidates+="$(printf '%s\t%s\t%s\n' "$tier" "$xcode_ver" "$dev_dir")"$'\n'
done
shopt -u nullglob

selected=""
if [[ -n "$candidates" ]]; then
  selected=$(printf '%s' "$candidates" | awk 'NF' | sort -t$'\t' -k1,1n -k2,2V | tail -n 1 | cut -f3)
fi

if [[ -z "$selected" ]]; then
  echo '::error::No Xcode 26+ installation with the macOS 26+ SDK was found under /Applications.'
  exit 1
fi

current=$(xcode-select -p 2>/dev/null || true)
if [[ "$current" != "$selected" ]]; then
  sudo xcode-select --switch "$selected"
fi
xcodebuild -version
sdk_version=$(xcrun --sdk macosx --show-sdk-version)
if [[ "${sdk_version%%.*}" -lt 26 ]]; then
  echo '::error::Selected Xcode does not provide the macOS 26 SDK or newer.'
  exit 1
fi
printf 'Using %s (macOS SDK %s on arm64)\n' "$selected" "$sdk_version"
# Expose the selected compiler version so derived data never crosses toolchains.
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'xcode-build=%s\n' "$(xcodebuild -version | awk '/Build version/ {print $3}')" >> "$GITHUB_OUTPUT"
fi
