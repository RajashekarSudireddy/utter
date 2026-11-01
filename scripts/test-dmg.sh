#!/bin/bash
set -euo pipefail

[[ $# -eq 1 ]] || { echo "Usage: $0 <path/to/Utter-version.dmg>" >&2; exit 1; }
dmg=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
(cd "$(dirname "$dmg")" && shasum -a 256 -c "$(basename "$dmg").sha256")
mount_point=$(mktemp -d "${TMPDIR:-/tmp}/utter-dmg-test.XXXXXX")
attached=false
cleanup() {
  if "$attached"; then hdiutil detach "$mount_point"; fi
  rmdir "$mount_point"
}
trap cleanup EXIT
hdiutil attach -readonly -nobrowse -mountpoint "$mount_point" "$dmg"
attached=true
[[ -d "$mount_point/Utter.app/Contents" ]]
[[ -L "$mount_point/Applications" && "$(readlink "$mount_point/Applications")" == /Applications ]]
codesign --verify --deep --strict "$mount_point/Utter.app"
echo 'DMG checksum, mounted Utter.app signature, and Applications shortcut verified.'
