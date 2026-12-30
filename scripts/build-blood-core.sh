#!/bin/bash
set -euo pipefail

usage() {
  cat <<'EOF'
Build the Utter Blood core static library (libutter_core.a) and C header (UtterCore.h).

Usage: scripts/build-blood-core.sh [--debug | --release] [--out-dir DIR] [--header-out PATH] [--force] [--help]
  --debug            Build with Blood --dev profile (default output: ~/Library/Caches/utter-blood/debug).
  --release          Build with Blood --release profile (default; output: ~/Library/Caches/utter-blood/release).
  --out-dir DIR      Output directory for libutter_core.a, UtterCore.h, and blood-db.
                     Defaults to ${UTTER_BLOOD_OUT_DIR:-$HOME/Library/Caches/utter-blood/<config>}.
  --header-out PATH  Also sync UtterCore.h to PATH (writes only if contents differ).
  --force            Rebuild even when outputs are newer than all Blood sources.
  --help             Show this help without building anything.

Environment:
  UTTER_BLOOD_BIN      Explicit path to the blood compiler binary.
  UTTER_BLOOD_OUT_DIR  Default output directory when --out-dir is not passed.
EOF
}

fail() {
  printf 'Utter Blood build: %s\n' "$*" >&2
  exit 1
}

resolve_path() {
  local raw=$1
  if [[ "$raw" == /* ]]; then
    printf '%s\n' "$raw"
  else
    printf '%s/%s\n' "$PWD" "$raw"
  fi
}

config=release
blood_profile=--release
out_dir=""
header_out=""
force=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)
      usage
      exit 0
      ;;
    --debug)
      config=debug
      blood_profile=--dev
      shift
      ;;
    --release)
      config=release
      blood_profile=--release
      shift
      ;;
    --force)
      force=true
      shift
      ;;
    --out-dir)
      [[ $# -ge 2 && -n "$2" ]] || fail '--out-dir requires a non-empty directory path.'
      out_dir=$2
      shift 2
      ;;
    --out-dir=*)
      out_dir=${1#--out-dir=}
      [[ -n "$out_dir" ]] || fail '--out-dir requires a non-empty directory path.'
      shift
      ;;
    --header-out)
      [[ $# -ge 2 && -n "$2" ]] || fail '--header-out requires a non-empty file path.'
      header_out=$2
      shift 2
      ;;
    --header-out=*)
      header_out=${1#--header-out=}
      [[ -n "$header_out" ]] || fail '--header-out requires a non-empty file path.'
      shift
      ;;
    *)
      printf 'Unknown option: %s\n' "$1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

resolve_blood_bin() {
  if [[ -n "${UTTER_BLOOD_BIN:-}" ]]; then
    if [[ -x "$UTTER_BLOOD_BIN" && ! -d "$UTTER_BLOOD_BIN" ]]; then
      resolve_path "$UTTER_BLOOD_BIN"
      return 0
    fi
    if [[ "$UTTER_BLOOD_BIN" != */* ]] && command -v "$UTTER_BLOOD_BIN" >/dev/null 2>&1; then
      command -v "$UTTER_BLOOD_BIN"
      return 0
    fi
    fail "UTTER_BLOOD_BIN ($UTTER_BLOOD_BIN) is not an executable Blood compiler. Install Blood from https://blood-lang.org/install.sh or unset UTTER_BLOOD_BIN."
  fi

  if command -v blood >/dev/null 2>&1; then
    command -v blood
    return 0
  fi

  if [[ -x "$HOME/.blood/bin/blood" && ! -d "$HOME/.blood/bin/blood" ]]; then
    printf '%s\n' "$HOME/.blood/bin/blood"
    return 0
  fi

  fail 'Blood compiler not found. Install it with: curl -fsSL https://blood-lang.org/install.sh | sh (or set UTTER_BLOOD_BIN=/path/to/blood).'
}

script_dir=$(cd "$(dirname "$0")" && pwd -P)
repo_dir=$(cd "$script_dir/.." && pwd -P)
blood_dir="$repo_dir/blood"
[[ -f "$blood_dir/workspace.blood" ]] || fail "Blood workspace not found at $blood_dir/workspace.blood."

if [[ -z "$out_dir" ]]; then
  out_dir="${UTTER_BLOOD_OUT_DIR:-$HOME/Library/Caches/utter-blood/$config}"
fi
out_dir=$(resolve_path "$out_dir")
if [[ -n "$header_out" ]]; then
  header_out=$(resolve_path "$header_out")
fi

blood_bin=$(resolve_blood_bin)

mkdir -p "$out_dir"
out_dir=$(cd "$out_dir" && pwd -P)

lib_out="$out_dir/libutter_core.a"
header_stage="$out_dir/UtterCore.h"
blood_db="$out_dir/blood-db"
stamp_file="$out_dir/.utter-blood-stamp"

source_manifest() {
  (
    cd "$blood_dir"
    find . \
      \( -path './.blood' -prune \) -o \
      \( -type f -name '*.blood' -print \) | LC_ALL=C sort
  )
}

expected_stamp() {
  printf 'config=%s\n' "$config"
  printf 'rt_prefix=utter_rt\n'
  source_manifest
}

is_up_to_date() {
  local expected_content current_content newer_source
  [[ "$force" == false ]] || return 1
  [[ -s "$lib_out" && -s "$header_stage" && -f "$stamp_file" ]] || return 1
  expected_content=$(expected_stamp)
  current_content=$(cat "$stamp_file")
  [[ "$expected_content" == "$current_content" ]] || return 1
  newer_source=$(find "$blood_dir" \
    \( -path "$blood_dir/.blood" -prune \) -o \
    \( -type f -name '*.blood' \( -newer "$lib_out" -o -newer "$header_stage" \) -print \))
  [[ -z "$newer_source" ]]
}

sync_header() {
  local src=$1
  local dst=$2
  local dst_dir tmp_dst
  [[ ! -d "$dst" ]] || fail "--header-out ($dst) must be a file path, not a directory."
  dst_dir=$(dirname "$dst")
  mkdir -p "$dst_dir"
  dst_dir=$(cd "$dst_dir" && pwd -P)
  dst="$dst_dir/$(basename "$dst")"
  [[ ! -d "$dst" ]] || fail "--header-out ($dst) must be a file path, not a directory."
  if [[ "$src" == "$dst" ]]; then
    return 0
  fi
  if [[ -f "$dst" ]] && cmp -s "$src" "$dst"; then
    return 0
  fi
  tmp_dst=$(mktemp "$dst_dir/.UtterCore.h.XXXXXX")
  if ! cp "$src" "$tmp_dst"; then
    rm -f "$tmp_dst"
    fail "Could not copy UtterCore.h to $dst."
  fi
  xattr -c "$tmp_dst" 2>/dev/null || true
  chmod 0644 "$tmp_dst"
  if ! mv -f "$tmp_dst" "$dst"; then
    rm -f "$tmp_dst"
    fail "Could not update $dst."
  fi
}

if is_up_to_date; then
  printf 'Utter Blood core (%s) is up to date: %s\n' "$config" "$lib_out"
else
  rm -f "$stamp_file"
  printf 'Building Utter Blood core (%s) in %s…\n' "$config" "$out_dir"
  (
    cd "$blood_dir"
    "$blood_bin" build utter_core "$blood_profile" \
      --emit staticlib \
      --emit-header "$header_stage" \
      --rt-prefix utter_rt \
      -o "$lib_out" \
      --db "$blood_db"
  )
  [[ -s "$lib_out" ]] || fail "Expected non-empty static library at $lib_out."
  [[ -s "$header_stage" ]] || fail "Expected non-empty C header at $header_stage."
  xattr -c "$lib_out" "$header_stage" 2>/dev/null || true
  expected_stamp > "$stamp_file"
fi

if [[ -n "$header_out" ]]; then
  sync_header "$header_stage" "$header_out"
fi
