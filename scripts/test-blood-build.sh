#!/bin/bash
set -euo pipefail

root_dir=$(cd "$(dirname "$0")/.." && pwd -P)
build_script="$root_dir/scripts/build-blood-core.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/utter-blood-build-test.XXXXXX")
work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT

[[ -x "$build_script" ]] || { echo "Expected executable $build_script" >&2; exit 1; }

had_repo_blood_db=false
if [[ -e "$root_dir/blood/.blood" ]]; then
  had_repo_blood_db=true
fi

# 1. Verify CLI flag parsing (--help, unknown option, missing flag argument).
help_out=$("$build_script" --help)
grep -q 'Usage: scripts/build-blood-core.sh' <<< "$help_out"

set +e
bad_out=$("$build_script" --unknown-flag 2>&1)
bad_rc=$?
set -e
[[ "$bad_rc" -eq 1 ]]
grep -q 'Unknown option: --unknown-flag' <<< "$bad_out"

set +e
missing_val_out=$("$build_script" --out-dir 2>&1)
missing_val_rc=$?
set -e
[[ "$missing_val_rc" -eq 1 ]]
grep -q -- '--out-dir requires a non-empty directory path' <<< "$missing_val_out"
echo 'PASS: flag parsing (--help, unknown option, missing option value)'

# 2. Verify actionable error when Blood compiler is missing or UTTER_BLOOD_BIN is invalid.
mkdir -p "$work/empty-home"
set +e
missing_blood_out=$(env -i PATH="/usr/bin:/bin" HOME="$work/empty-home" "$build_script" --out-dir "$work/missing" 2>&1)
missing_blood_rc=$?
set -e
[[ "$missing_blood_rc" -ne 0 ]]
grep -q 'https://blood-lang.org/install.sh' <<< "$missing_blood_out"

set +e
invalid_bin_out=$(UTTER_BLOOD_BIN="$work/no-such-blood" "$build_script" --out-dir "$work/missing" 2>&1)
invalid_bin_rc=$?
set -e
[[ "$invalid_bin_rc" -ne 0 ]]
grep -q 'https://blood-lang.org/install.sh' <<< "$invalid_bin_out"
echo 'PASS: missing/invalid blood compiler error messages'

# 3. Locate real blood binary and wrap it with a spy to verify invocations and incremental skips.
real_blood=""
if [[ -n "${UTTER_BLOOD_BIN:-}" && -x "$UTTER_BLOOD_BIN" ]]; then
  real_blood="$UTTER_BLOOD_BIN"
elif command -v blood >/dev/null 2>&1; then
  real_blood=$(command -v blood)
elif [[ -x "$HOME/.blood/bin/blood" ]]; then
  real_blood="$HOME/.blood/bin/blood"
else
  echo 'Blood compiler not found; install it from https://blood-lang.org/install.sh to run build tests.' >&2
  exit 1
fi

spy_log="$work/blood-invocations.log"
: > "$spy_log"
spy_bin="$work/blood-spy"
cat > "$spy_bin" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$spy_log"
exec "$real_blood" "\$@"
EOF
chmod +x "$spy_bin"

spy_count() {
  awk 'END { print NR + 0 }' "$spy_log"
}

# 4. Verify --release build, --header-out sync, external blood-db, and exported symbol.
release_dir="$work/release-out"
synced_header="$work/exported-headers/UtterCore.h"
UTTER_BLOOD_BIN="$spy_bin" "$build_script" --release --out-dir "$release_dir" --header-out "$synced_header"

[[ "$(spy_count)" -eq 1 ]]
last_cmd=$(tail -n 1 "$spy_log")
grep -q -- '--release' <<< "$last_cmd"
grep -q -- '--emit staticlib' <<< "$last_cmd"
grep -q -- '--rt-prefix utter_rt' <<< "$last_cmd"
grep -q -- "--db $release_dir/blood-db" <<< "$last_cmd"

[[ -s "$release_dir/libutter_core.a" ]]
[[ -s "$release_dir/UtterCore.h" ]]
[[ -d "$release_dir/blood-db" ]]
[[ -s "$synced_header" ]]
cmp -s "$release_dir/UtterCore.h" "$synced_header"
grep -q 'utter_core_version' "$synced_header"

release_nm=$(nm -gU "$release_dir/libutter_core.a")
grep -Eq ' T _?utter_core_version$' <<< "$release_nm"
echo 'PASS: --release build, external blood-db, --header-out sync, and utter_core_version symbol'

# 5. Verify incremental skip does not invoke blood and preserves --header-out mtime when unchanged.
touch -t 202001010000 "$synced_header"
pinned_mtime=$(stat -f '%m' "$synced_header")
UTTER_BLOOD_BIN="$spy_bin" "$build_script" --release --out-dir "$release_dir" --header-out "$synced_header"

[[ "$(spy_count)" -eq 1 ]]
[[ "$(stat -f '%m' "$synced_header")" == "$pinned_mtime" ]]
echo 'PASS: incremental skip avoids rebuild and preserves unchanged --header-out mtime'

# 6. Verify --header-out still repairs stale header contents during an incremental skip.
printf '/* stale header */\n' > "$synced_header"
UTTER_BLOOD_BIN="$spy_bin" "$build_script" --release --out-dir "$release_dir" --header-out "$synced_header"

[[ "$(spy_count)" -eq 1 ]]
cmp -s "$release_dir/UtterCore.h" "$synced_header"
echo 'PASS: --header-out updates stale header even when build is skipped'

# 7. Verify --force rebuilds even when up to date, without touching identical --header-out mtime.
touch -t 202001010000 "$synced_header"
pinned_mtime=$(stat -f '%m' "$synced_header")
UTTER_BLOOD_BIN="$spy_bin" "$build_script" --release --force --out-dir "$release_dir" --header-out "$synced_header"

[[ "$(spy_count)" -eq 2 ]]
[[ "$(stat -f '%m' "$synced_header")" == "$pinned_mtime" ]]
echo 'PASS: --force triggers rebuild while preserving identical --header-out mtime'

# 8. Verify --debug build (--dev) via UTTER_BLOOD_OUT_DIR and nm check.
debug_dir="$work/debug-out"
UTTER_BLOOD_BIN="$spy_bin" UTTER_BLOOD_OUT_DIR="$debug_dir" "$build_script" --debug

[[ "$(spy_count)" -eq 3 ]]
last_cmd=$(tail -n 1 "$spy_log")
grep -q -- '--dev' <<< "$last_cmd"
[[ -s "$debug_dir/libutter_core.a" ]]
[[ -s "$debug_dir/UtterCore.h" ]]
debug_nm=$(nm -gU "$debug_dir/libutter_core.a")
grep -Eq ' T _?utter_core_version$' <<< "$debug_nm"
echo 'PASS: --debug build (--dev), UTTER_BLOOD_OUT_DIR default, and utter_core_version symbol'

# 9. Verify stale artifact (older than Blood sources) triggers rebuild.
touch -t 202001010000 "$debug_dir/libutter_core.a"
UTTER_BLOOD_BIN="$spy_bin" UTTER_BLOOD_OUT_DIR="$debug_dir" "$build_script" --debug

[[ "$(spy_count)" -eq 4 ]]
echo 'PASS: stale artifact triggers rebuild'

# 10. Verify switching config (--debug -> --release) in the same --out-dir triggers rebuild.
UTTER_BLOOD_BIN="$spy_bin" "$build_script" --release --out-dir "$debug_dir"

[[ "$(spy_count)" -eq 5 ]]
last_cmd=$(tail -n 1 "$spy_log")
grep -q -- '--release' <<< "$last_cmd"
echo 'PASS: switching build mode in the same --out-dir triggers rebuild'

# 11. Verify default mode (--release), default --out-dir ($HOME/Library/Caches/utter-blood/release),
#     $HOME/.blood/bin/blood fallback discovery, and relative --header-out from another working directory.
fake_home="$work/fake-home"
mkdir -p "$fake_home/.blood/bin" "$work/caller-cwd"
real_home="$HOME"
cat > "$fake_home/.blood/bin/blood" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$spy_log"
HOME="$real_home" exec "$real_blood" "\$@"
EOF
chmod +x "$fake_home/.blood/bin/blood"

(
  cd "$work/caller-cwd"
  env -i PATH="/usr/bin:/bin" HOME="$fake_home" "$build_script" --header-out "rel-include/UtterCore.h"
)

[[ "$(spy_count)" -eq 6 ]]
last_cmd=$(tail -n 1 "$spy_log")
grep -q -- '--release' <<< "$last_cmd"
default_release_dir="$fake_home/Library/Caches/utter-blood/release"
[[ -s "$default_release_dir/libutter_core.a" ]]
[[ -s "$default_release_dir/UtterCore.h" ]]
[[ -s "$work/caller-cwd/rel-include/UtterCore.h" ]]
cmp -s "$default_release_dir/UtterCore.h" "$work/caller-cwd/rel-include/UtterCore.h"
echo 'PASS: default mode/out-dir, ~/.blood/bin/blood fallback, and relative --header-out'

# 12. Verify blood/.blood in the repository was not created.
if [[ "$had_repo_blood_db" == false && -e "$root_dir/blood/.blood" ]]; then
  echo "Unexpected $root_dir/blood/.blood created during build." >&2
  exit 1
fi
echo 'PASS: repository blood/.blood remains clean'
