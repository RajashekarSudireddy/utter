#!/bin/bash
# Mock functions are invoked by the sourced installation section.
# shellcheck disable=SC2329
set -euo pipefail

# Exercise the actual replacement section with a temporary Applications directory.
# sudo is simulated: each staging command rejects missing elevation when required.
repo_dir=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/utter-install-test.XXXXXX")
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
section=$(awk '
  /^# Stage on the destination volume/ {copy=1}
  /^if "\$reset_permissions"; then/ {exit}
  copy {print}
' "$repo_dir/install.sh")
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
