#!/bin/bash
# Mock functions are invoked by sourced sections of install.sh.
# shellcheck disable=SC2329,SC1090,SC1091
set -euo pipefail

root_dir=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/utter-install-test.XXXXXX")
work=$(cd "$work" && pwd -P)
trap 'chmod -R u+w "$work" 2>/dev/null || true; rm -rf "$work"' EXIT

# 1. Verify CLI flag parsing (--help, unknown option, default reset, --no-reset).
help_out=$("$root_dir/install.sh" --help)
grep -q 'Usage: ./install.sh \[--no-reset\] \[--help\]' <<< "$help_out"

set +e
bad_out=$("$root_dir/install.sh" --unknown-flag 2>&1)
bad_rc=$?
set -e
[[ "$bad_rc" -eq 1 ]]
grep -q 'Unknown option: --unknown-flag' <<< "$bad_out"

flags_section=$(awk '
  /^usage\(\) \{/ {copy=1}
  /^fail\(\) \{/ {exit}
  copy {print}
' "$root_dir/install.sh")
[[ -n "$flags_section" ]]
printf '%s\n' "$flags_section" > "$work/flags.sh"
cat >> "$work/flags.sh" <<'EOF'
printf 'reset=%s\n' "$reset_permissions"
EOF
[[ "$(bash "$work/flags.sh")" == "reset=true" ]]
[[ "$(bash "$work/flags.sh" --no-reset)" == "reset=false" ]]
echo 'PASS: flag parsing (--help, invalid option, default, --no-reset)'

# 2. Verify user-scoped pgrep, guarded osascript, and kill -TERM fallback.
quit_section=$(awk '
  /^# Quit any running Utter/ {copy=1}
  /^# Stage on the destination volume/ {exit}
  copy {print}
' "$root_dir/install.sh")
[[ -n "$quit_section" ]]
printf '%s\n' "$quit_section" > "$work/quit.sh"
quit_log="$work/quit.log"
: > "$quit_log"
(
  set -euo pipefail
  alive_file="$work/utter.alive"
  printf '4242\n' > "$alive_file"
  fail() { echo "$*" >&2; exit 1; }
  sleep() { :; }
  osascript() {
    echo "osascript $*" >> "$quit_log"
    return 1
  }
  pgrep() {
    echo "pgrep $*" >> "$quit_log"
    [[ "$1" == "-u" && "$2" == "$(id -u)" && "$3" == "-x" && "$4" == "Utter" ]] || exit 1
    if [[ -f "$alive_file" ]]; then
      cat "$alive_file"
      return 0
    fi
    return 1
  }
  kill() {
    echo "kill $*" >> "$quit_log"
    if [[ "$1" == "-TERM" && "$2" == "4242" ]]; then
      /bin/rm -f "$alive_file"
    fi
  }
  source "$work/quit.sh"
)
grep -q "^pgrep -u $(id -u) -x Utter$" "$quit_log"
grep -q '^osascript -e ' "$quit_log"
grep -q '^kill -TERM 4242$' "$quit_log"
echo 'PASS: user-scoped quit with guarded osascript and SIGTERM fallback'

# 3. Exercise the replacement section with a temporary Applications directory.
# sudo is simulated: each staging command rejects missing elevation when required.
section=$(awk '
  /^# Stage on the destination volume/ {copy=1}
  /^# Post-install LaunchServices cleanup/ {exit}
  copy {print}
' "$root_dir/install.sh")
[[ -n "$section" ]]

for needs_admin in true false; do
  for scenario in success rollback preserve-backup; do
    case_dir="$work/$needs_admin-$scenario"
    apps_dir="$case_dir/Applications"
    mkdir -p "$apps_dir/Utter.app" "$case_dir/product.app"
    printf 'old\n' > "$apps_dir/Utter.app/version"
    printf 'new\n' > "$case_dir/product.app/version"
    if "$needs_admin"; then chmod a-w "$apps_dir/Utter.app"; fi
    printf '%s\n' "${section//\/Applications/$apps_dir}" > "$case_dir/install.sh"
    log="$case_dir/commands.log"
    : > "$log"
    set +e
    (
      set -euo pipefail
      product="$case_dir/product.app"
      fail() { echo "$*" >&2; exit 1; }
      require_privilege() {
        printf '%s %s\n' "${privileged:-false}" "$1" >> "$log"
        if "$needs_admin" && [[ "${privileged:-false}" != true ]]; then
          echo "Missing installation privilege for $1" >&2
          return 1
        fi
      }
      sudo() { privileged=true "$@"; }
      mktemp() { require_privilege mktemp || exit 1; /usr/bin/mktemp "$@"; }
      ditto() { require_privilege ditto || exit 1; /bin/cp -R "$product" "${@: -1}"; }
      codesign() { require_privilege codesign; }
      test() { require_privilege test || exit 1; builtin test "$@"; }
      mv() {
        require_privilege mv || exit 1
        if [[ "$scenario" != success && "$1" == */.utter-install.*/Utter.app ]]; then
          return 1
        fi
        if [[ "$scenario" == preserve-backup && "$1" == */previous.app ]]; then
          return 1
        fi
        if [[ "${privileged:-false}" == true ]]; then /bin/chmod u+w "$1"; fi
        /bin/mv "$@"
      }
      rm() {
        require_privilege rm || exit 1
        # Simulate root's ability to remove a protected previous app.
        /bin/chmod -R u+w "${@: -1}"
        /bin/rm "$@"
      }
      source "$case_dir/install.sh"
    ) > "$case_dir/output.log" 2>&1
    result=$?
    set -e
    if grep -q 'Missing installation privilege' "$case_dir/output.log"; then
      cat "$case_dir/output.log" >&2
      exit 1
    fi
    case "$scenario" in
      success)
        [[ "$result" -eq 0 && "$(cat "$apps_dir/Utter.app/version")" == new ]] || { cat "$case_dir/output.log"; exit 1; }
        ;;
      rollback)
        [[ "$result" -ne 0 && "$(cat "$apps_dir/Utter.app/version")" == old ]] || exit 1
        # Checking a backup inside a root-only stage must also use the prefix.
        grep -q "^$needs_admin test$" "$log"
        ;;
      preserve-backup)
        [[ "$result" -ne 0 && ! -e "$apps_dir/Utter.app" ]] || exit 1
        backups=("$apps_dir"/.utter-install.*/previous.app/version)
        [[ "$(cat "${backups[0]}")" == old ]] || exit 1
        if grep -q ' rm$' "$log"; then echo 'Backup was incorrectly cleaned up.' >&2; exit 1; fi
        printf 'PASS: admin=%s, %s\n' "$needs_admin" "$scenario"
        continue
        ;;
    esac
    stages=("$apps_dir"/.utter-install.*)
    [[ ! -e "${stages[0]}" ]] || exit 1
    grep -q "^$needs_admin rm$" "$log"
    printf 'PASS: admin=%s, %s\n' "$needs_admin" "$scenario"
  done
done

# 4. Verify LaunchServices unregister, TCC reset, and UserDefaults request-flag reset.
post_section=$(awk '
  /^# Post-install LaunchServices cleanup/ {copy=1}
  copy {print}
' "$root_dir/install.sh")
[[ -n "$post_section" ]]
printf '%s\n' "$post_section" > "$work/post.sh"

mock_lsregister="$work/mock-lsregister"
cat > "$mock_lsregister" <<'EOF'
#!/bin/bash
printf 'lsregister %s\n' "$*" >> "$POST_LOG"
EOF
chmod +x "$mock_lsregister"

for reset_mode in true false; do
  post_log="$work/post-$reset_mode.log"
  : > "$post_log"
  (
    set -euo pipefail
    export POST_LOG="$post_log"
    lsregister="$mock_lsregister"
    product="$work/Staging/Utter.app"
    reset_permissions="$reset_mode"
    tccutil() {
      printf 'tccutil %s\n' "$*" >> "$post_log"
      # Simulate non-zero on ListenEvent to confirm set -e does not abort before defaults/open.
      [[ "$2" != "ListenEvent" ]]
    }
    defaults() {
      printf 'defaults %s\n' "$*" >> "$post_log"
      # Simulate key-not-found exit code 1 to confirm || true protects install.sh.
      return 1
    }
    open() {
      printf 'open %s\n' "$*" >> "$post_log"
    }
    source "$work/post.sh"
  ) >/dev/null 2>&1

  grep -q "^lsregister -u $work/Staging/Utter.app$" "$post_log"
  grep -q '^open /Applications/Utter.app$' "$post_log"
  if [[ "$reset_mode" == true ]]; then
    grep -q '^tccutil reset Accessibility com.rajashekar.utter$' "$post_log"
    grep -q '^tccutil reset ListenEvent com.rajashekar.utter$' "$post_log"
    grep -q '^defaults delete com.rajashekar.utter permissions.accessibilityRequested$' "$post_log"
    grep -q '^defaults delete com.rajashekar.utter permissions.inputMonitoringRequested$' "$post_log"
  else
    if grep -q '^tccutil ' "$post_log"; then exit 1; fi
    if grep -q '^defaults ' "$post_log"; then exit 1; fi
  fi
  printf 'PASS: post-install reset_permissions=%s\n' "$reset_mode"
done

# 5. Verify Blood toolchain preflight and pre-Xcode build-blood-core.sh invocation
#    using a stubbed toolchain environment.
build_section=$(awk '
  /^fail\(\) \{/ {copy=1}
  /^# Quit any running Utter/ {exit}
  copy {print}
' "$root_dir/install.sh")
[[ -n "$build_section" ]]

stub_bin="$work/stub-bin"
fake_repo="$work/fake-repo"
mkdir -p "$stub_bin" "$fake_repo/scripts" "$fake_repo/Utter/Core"

cat > "$stub_bin/uname" <<'EOF'
#!/bin/bash
case "${1:-}" in
  -s) printf 'Darwin\n' ;;
  -m) printf 'arm64\n' ;;
  *) printf 'Darwin\n' ;;
esac
EOF
cat > "$stub_bin/sw_vers" <<'EOF'
#!/bin/bash
printf '26.0\n'
EOF
cat > "$stub_bin/xcrun" <<'EOF'
#!/bin/bash
printf '26.0\n'
EOF
cat > "$stub_bin/xcodegen" <<'EOF'
#!/bin/bash
printf 'xcodegen\n' >> "$STUB_LOG"
EOF
cat > "$stub_bin/xcodebuild" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == "-version" ]]; then
  printf 'Xcode 26.0\nBuild version 17A000\n'
  exit 0
fi
printf 'xcodebuild %s\n' "$*" >> "$STUB_LOG"
mkdir -p "$HOME/Library/Caches/utter-build/Build/Products/Release/Utter.app"
EOF
cat > "$stub_bin/xattr" <<'EOF'
#!/bin/bash
printf 'xattr %s\n' "$*" >> "$STUB_LOG"
EOF
cat > "$stub_bin/codesign" <<'EOF'
#!/bin/bash
printf 'codesign %s\n' "$*" >> "$STUB_LOG"
EOF
cat > "$stub_bin/lsregister" <<'EOF'
#!/bin/bash
printf 'lsregister %s\n' "$*" >> "$STUB_LOG"
EOF
cat > "$fake_repo/scripts/build-blood-core.sh" <<'EOF'
#!/bin/bash
printf 'build-blood-core.sh %s\n' "$*" >> "$STUB_LOG"
if [[ -n "${STUB_PATH_LOG:-}" ]]; then
  printf '%s\n' "$PATH" > "$STUB_PATH_LOG"
fi
if [[ "${STUB_BLOOD_FAIL:-false}" == true ]]; then
  printf 'Utter Blood build: simulated compilation failure\n' >&2
  exit 1
fi
EOF
chmod +x "$stub_bin"/* "$fake_repo/scripts/build-blood-core.sh"

lsreg_path='/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister'
{
  printf '#!/bin/bash\nset -euo pipefail\n'
  printf '%s\n' "${build_section//$lsreg_path/$stub_bin/lsregister}"
} > "$fake_repo/install-build.sh"
chmod +x "$fake_repo/install-build.sh"

# 5a. Missing blood compiler fails cleanly with actionable install hint before building.
missing_home="$work/build-missing-blood/home"
missing_log="$work/build-missing-blood/cmd.log"
mkdir -p "$missing_home"
: > "$missing_log"
set +e
missing_out=$(env -i PATH="$stub_bin:/usr/bin:/bin" HOME="$missing_home" STUB_LOG="$missing_log" \
  /bin/bash "$fake_repo/install-build.sh" 2>&1)
missing_rc=$?
set -e
[[ "$missing_rc" -ne 0 ]]
grep -q 'curl -fsSL https://blood-lang.org/install.sh | sh' <<< "$missing_out"
[[ ! -s "$missing_log" ]]
echo 'PASS: missing blood compiler fails clearly before build'

# 5b. Invalid UTTER_BLOOD_BIN fails cleanly even if ~/.blood/bin/blood exists.
invalid_home="$work/build-invalid-bin/home"
invalid_log="$work/build-invalid-bin/cmd.log"
mkdir -p "$invalid_home/.blood/bin"
printf '#!/bin/bash\nexit 0\n' > "$invalid_home/.blood/bin/blood"
chmod +x "$invalid_home/.blood/bin/blood"
: > "$invalid_log"
set +e
invalid_out=$(env -i PATH="$stub_bin:/usr/bin:/bin" HOME="$invalid_home" \
  UTTER_BLOOD_BIN="$work/no-such-blood" STUB_LOG="$invalid_log" \
  /bin/bash "$fake_repo/install-build.sh" 2>&1)
invalid_rc=$?
set -e
[[ "$invalid_rc" -ne 0 ]]
grep -q 'curl -fsSL https://blood-lang.org/install.sh | sh' <<< "$invalid_out"
[[ ! -s "$invalid_log" ]]
echo 'PASS: invalid UTTER_BLOOD_BIN fails clearly before build'

# 5c. ~/.blood/bin is added to PATH and build-blood-core.sh runs before xcodegen and xcodebuild.
home_blood="$work/build-home-blood/home"
home_log="$work/build-home-blood/cmd.log"
home_path_log="$work/build-home-blood/path.log"
mkdir -p "$home_blood/.blood/bin"
printf '#!/bin/bash\nexit 0\n' > "$home_blood/.blood/bin/blood"
chmod +x "$home_blood/.blood/bin/blood"
: > "$home_log"
env -i PATH="$stub_bin:/usr/bin:/bin" HOME="$home_blood" \
  STUB_LOG="$home_log" STUB_PATH_LOG="$home_path_log" \
  /bin/bash "$fake_repo/install-build.sh" >/dev/null

grep -q "$home_blood/.blood/bin" "$home_path_log"
[[ "$(sed -n '1p' "$home_log")" == "build-blood-core.sh --release --out-dir $home_blood/Library/Caches/utter-blood/release --header-out $fake_repo/Utter/Core/UtterCore.h" ]]
[[ "$(sed -n '2p' "$home_log")" == "xcodegen" ]]
grep -q '^xcodebuild -project Utter.xcodeproj -scheme Utter -configuration Release .* build$' <<< "$(sed -n '3p' "$home_log")"
[[ "$(sed -n '4p' "$home_log")" == "xattr -cr $home_blood/Library/Caches/utter-build/Build/Products/Release/Utter.app" ]]
[[ "$(sed -n '5p' "$home_log")" == "codesign --verify --deep --strict $home_blood/Library/Caches/utter-build/Build/Products/Release/Utter.app" ]]
[[ "$(sed -n '6p' "$home_log")" == "lsregister -u $home_blood/Library/Caches/utter-build/Build/Products/Release/Utter.app" ]]
echo 'PASS: ~/.blood/bin PATH discovery and build-blood-core.sh pre-Xcode ordering'

# 5d. UTTER_BLOOD_BIN and UTTER_BLOOD_OUT_DIR overrides work without blood on PATH.
override_home="$work/build-overrides/home"
override_log="$work/build-overrides/cmd.log"
custom_blood="$work/build-overrides/custom-blood"
custom_out="$work/build-overrides/custom-blood-out"
mkdir -p "$override_home"
printf '#!/bin/bash\nexit 0\n' > "$custom_blood"
chmod +x "$custom_blood"
: > "$override_log"
env -i PATH="$stub_bin:/usr/bin:/bin" HOME="$override_home" \
  UTTER_BLOOD_BIN="$custom_blood" UTTER_BLOOD_OUT_DIR="$custom_out" \
  STUB_LOG="$override_log" \
  /bin/bash "$fake_repo/install-build.sh" >/dev/null

[[ "$(sed -n '1p' "$override_log")" == "build-blood-core.sh --release --out-dir $custom_out --header-out $fake_repo/Utter/Core/UtterCore.h" ]]
[[ "$(sed -n '2p' "$override_log")" == "xcodegen" ]]
grep -q "LIBRARY_SEARCH_PATHS=$custom_out" <<< "$(sed -n '3p' "$override_log")"
echo 'PASS: UTTER_BLOOD_BIN and UTTER_BLOOD_OUT_DIR overrides'

# 5e. Blood core build failure stops immediately before xcodegen and xcodebuild.
fail_home="$work/build-blood-fail/home"
fail_log="$work/build-blood-fail/cmd.log"
mkdir -p "$fail_home/.blood/bin"
printf '#!/bin/bash\nexit 0\n' > "$fail_home/.blood/bin/blood"
chmod +x "$fail_home/.blood/bin/blood"
: > "$fail_log"
set +e
env -i PATH="$stub_bin:/usr/bin:/bin" HOME="$fail_home" \
  STUB_BLOOD_FAIL=true STUB_LOG="$fail_log" \
  /bin/bash "$fake_repo/install-build.sh" >/dev/null 2>&1
blood_fail_rc=$?
set -e
[[ "$blood_fail_rc" -ne 0 ]]
grep -q '^build-blood-core.sh ' "$fail_log"
if grep -q '^xcodegen$' "$fail_log"; then exit 1; fi
if grep -q '^xcodebuild ' "$fail_log"; then exit 1; fi
echo 'PASS: build-blood-core.sh failure stops before xcodegen and xcodebuild'
