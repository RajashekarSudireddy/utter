#!/bin/bash
set -euo pipefail

usage() {
  cat <<'EOF'
Build and install Utter from source (macOS 26+, Apple Silicon, full Xcode).

Usage: ./install.sh [--no-reset] [--help]
  --no-reset  Keep existing Accessibility and Input Monitoring permissions.
  --help      Show this help without building or installing anything.

Builds Release in ~/Library/Caches/utter-build, replaces /Applications/Utter.app,
and opens Utter. By default, resets stale privacy permissions because each
ad-hoc signed update can change the signature macOS uses to identify Utter.
EOF
}

reset_permissions=true
for arg in "$@"; do
  case "$arg" in
    --help) usage; exit 0 ;;
    --no-reset) reset_permissions=false ;;
    *) printf 'Unknown option: %s\n' "$arg" >&2; usage >&2; exit 1 ;;
  esac
done

fail() { printf 'Utter: %s\n' "$*" >&2; exit 1; }
[[ "$(uname -s)" == Darwin ]] || fail 'macOS is required.'
[[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 26 ]] || fail 'macOS 26 or newer is required.'
[[ "$(uname -m)" == arm64 ]] || fail 'Apple Silicon is required. Run from a native arm64 terminal (not Rosetta).'
xcodebuild -version || fail 'Install full Xcode 26 or newer, open it once, then select it with sudo xcode-select -s /Applications/Xcode.app/Contents/Developer.'
sdk_version=$(xcrun --sdk macosx --show-sdk-version)
[[ "${sdk_version%%.*}" -ge 26 ]] || fail 'The selected Xcode must include the macOS 26 SDK or newer.'

if ! command -v xcodegen >/dev/null 2>&1; then
  if ! command -v brew >/dev/null 2>&1; then
    fail 'XcodeGen is missing. Install Homebrew yourself from https://brew.sh, then run brew install xcodegen and rerun ./install.sh.'
  fi
  printf 'Installing XcodeGen with Homebrew…\n'
  HOMEBREW_NO_AUTO_UPDATE=1 brew install xcodegen
fi

repo_dir=$(cd "$(dirname "$0")" && pwd)
derived_data="$HOME/Library/Caches/utter-build"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
cd "$repo_dir"
printf 'Generating the Xcode project…\n'
xcodegen
printf 'Building Utter Release (ad-hoc signed) in %s…\n' "$derived_data"
xcodebuild -project Utter.xcodeproj -scheme Utter -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived_data" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
product="$derived_data/Build/Products/Release/Utter.app"
xattr -cr "$product"
codesign --verify --deep --strict "$product"
if [[ -x "$lsregister" ]]; then
  "$lsregister" -u "$product" >/dev/null 2>&1 || true
fi

# Quit any running Utter owned by the current user before replacing it.
uid=$(id -u)
if pgrep -u "$uid" -x Utter >/dev/null; then
  printf 'Quitting Utter before replacing it…\n'
  osascript -e 'tell application id "com.rajashekar.utter" to quit' >/dev/null 2>&1 || true
  for ((attempt = 0; attempt < 10; attempt++)); do
    if ! pgrep -u "$uid" -x Utter >/dev/null; then break; fi
    sleep 0.5
  done
  if pgrep -u "$uid" -x Utter >/dev/null; then
    while IFS= read -r pid; do
      kill -TERM "$pid" 2>/dev/null || true
    done < <(pgrep -u "$uid" -x Utter || true)
    for ((attempt = 0; attempt < 10; attempt++)); do
      if ! pgrep -u "$uid" -x Utter >/dev/null; then break; fi
      sleep 0.5
    done
  fi
  if pgrep -u "$uid" -x Utter >/dev/null; then fail 'Utter is still running. Quit it and rerun this script.'; fi
fi

# Stage on the destination volume so a failed copy leaves the installed app intact.
install_with_sudo=false
if [[ ! -w /Applications || ( -e /Applications/Utter.app && ( ! -w /Applications/Utter.app || ! -O /Applications/Utter.app ) ) ]]; then
  install_with_sudo=true
fi
# Keep this choice after moving the old app: the stage still has its original owner.
as_admin() {
  if "$install_with_sudo"; then
    sudo "$@"
  else
    "$@"
  fi
}
printf 'Installing /Applications/Utter.app (macOS may ask for your password)…\n'
stage=$(as_admin mktemp -d /Applications/.utter-install.XXXXXX)
cleanup() { as_admin rm -rf "$stage"; }
trap cleanup EXIT
as_admin ditto --norsrc --noextattr "$product" "$stage/Utter.app"
as_admin codesign --verify --deep --strict "$stage/Utter.app"
if [[ -e /Applications/Utter.app ]]; then
  as_admin mv /Applications/Utter.app "$stage/previous.app"
fi
if ! as_admin mv "$stage/Utter.app" /Applications/Utter.app; then
  if as_admin test -e "$stage/previous.app"; then
    if ! as_admin mv "$stage/previous.app" /Applications/Utter.app; then
      trap - EXIT
      fail "Could not restore the previous app; it is safe at $stage/previous.app."
    fi
  fi
  fail 'Could not install Utter.'
fi

# Post-install LaunchServices cleanup and permission reset.
if [[ -x "$lsregister" ]]; then
  "$lsregister" -u "$product" >/dev/null 2>&1 || true
fi
if "$reset_permissions"; then
  printf 'Resetting stale privacy permissions: ad-hoc signatures change after updates.\n'
  for service in Accessibility ListenEvent; do
    if ! tccutil reset "$service" com.rajashekar.utter; then
      printf 'Could not reset %s. Remove Utter manually in System Settings → Privacy & Security, then grant access again.\n' "$service" >&2
    fi
  done
  defaults delete com.rajashekar.utter permissions.accessibilityRequested >/dev/null 2>&1 || true
  defaults delete com.rajashekar.utter permissions.inputMonitoringRequested >/dev/null 2>&1 || true
fi
open /Applications/Utter.app
printf '\nUtter is installed. Grant Accessibility + Input Monitoring when asked\n'
