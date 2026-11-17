#!/bin/bash
set -euo pipefail

[[ $# -eq 1 && -f "$1" ]] || { echo "Usage: $0 <path/to/Utter-version.dmg>" >&2; exit 1; }
dmg=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
(cd "$(dirname "$dmg")" && shasum -a 256 -c "$(basename "$dmg").sha256")
mount_point=$(mktemp -d "${TMPDIR:-/tmp}/utter-dmg-test.XXXXXX")
attached=false
cleanup() {
  if "$attached"; then
    diskutil eject "$mount_point" >/dev/null 2>&1 || diskutil eject force "$mount_point" >/dev/null 2>&1 || hdiutil detach -force "$mount_point"
  fi
  if [[ -d "$mount_point" ]]; then rmdir "$mount_point"; fi
}
trap cleanup EXIT
diskutil image attach --readOnly --nobrowse --mountPoint "$mount_point" "$dmg" >/dev/null
attached=true
[[ -d "$mount_point/Utter.app/Contents" ]]
[[ -L "$mount_point/Applications" && "$(readlink "$mount_point/Applications")" == /Applications ]]
codesign --verify --deep --strict "$mount_point/Utter.app"
entitlements_raw=$(codesign -d --entitlements - "$mount_point/Utter.app" 2>&1)
grep -q 'com\.apple\.security\.device\.audio-input' <<< "$entitlements_raw" || {
  echo 'Mounted Utter.app is missing com.apple.security.device.audio-input.' >&2
  exit 1
}
if grep -q 'get-task-allow' <<< "$entitlements_raw"; then
  echo 'Mounted Release Utter.app must not contain get-task-allow.' >&2
  exit 1
fi
entitlements_xml=$(codesign -d --entitlements - --xml "$mount_point/Utter.app" 2>/dev/null)
[[ "$(printf '%s\n' "$entitlements_xml" | /usr/libexec/PlistBuddy -c 'Print :com.apple.security.device.audio-input' /dev/stdin 2>/dev/null)" == true ]] || {
  echo 'Mounted Utter.app com.apple.security.device.audio-input is not true.' >&2
  exit 1
}
echo 'DMG checksum, mounted Utter.app signature, Release entitlements, and Applications shortcut verified.'
