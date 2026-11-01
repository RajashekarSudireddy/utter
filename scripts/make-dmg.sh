#!/bin/bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
  printf 'Usage: %s <path/to/Utter.app> <version>\n' "$0" >&2
  exit 1
fi
app_path=$1
version=$2
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'Version must be x.y.z.' >&2; exit 1; }
[[ -d "$app_path/Contents" && -f "$app_path/Contents/Info.plist" ]] || { echo 'Expected a built Utter.app.' >&2; exit 1; }
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app_path/Contents/Info.plist")
app_version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app_path/Contents/Info.plist")
[[ "$bundle_id" == com.rajashekar.utter && "$app_version" == "$version" ]] || {
  echo 'App bundle ID or version does not match the requested Utter release.' >&2; exit 1;
}

repo_dir=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$repo_dir/dist"
stage=$(mktemp -d "${TMPDIR:-/tmp}/utter-dmg.XXXXXX")
trap 'rm -rf "$stage"' EXIT
# Clean the staged copy, preserving the caller's original build and signature.
ditto --norsrc --noextattr "$app_path" "$stage/Utter.app"
xattr -cr "$stage/Utter.app"
codesign --verify --deep --strict "$stage/Utter.app"
ln -s /Applications "$stage/Applications"
output="$repo_dir/dist/Utter-$version.dmg"
printf 'Creating %s…\n' "$output"
hdiutil create -volname "Utter $version" -srcfolder "$stage" -ov -format UDZO "$output"
cd "$repo_dir/dist"
shasum -a 256 "Utter-$version.dmg" > "Utter-$version.dmg.sha256"
printf 'Created %s and %s.sha256\n' "$output" "$output"
