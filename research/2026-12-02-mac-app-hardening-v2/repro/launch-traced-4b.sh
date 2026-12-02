#!/usr/bin/env bash
# Shows three faults of app/Scripts/launch-traced.sh. It runs a copy of the script in a new
# folder under /private/tmp, beside a stand-in for Silo.app that only sleeps and with no engine
# at all, so nothing real is started, read or written. Each case prints PASS or FAIL; the
# script exits 1 when a case fails.
#
#   research/2026-12-01-apptracer-and-liquid-glass-audit/repro/launch-traced-repro.sh [launch-traced.sh]
#
# The folder, the stand-in apps it started and their run folders are removed on exit.
set -uo pipefail
unset CDPATH

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo="$(cd -- "$here/../../.." && pwd -P)"
script="${1:-$repo/app/Scripts/launch-traced.sh}"
[[ -f "$script" ]] || { echo "no script at $script" >&2; exit 2; }

work="$(mktemp -d /tmp/ltr.XXXXXX)"
work="$(cd -- "$work" && pwd -P)"
started_pids=()
started_dirs=()

cleanup() {
  local pid dir
  for pid in ${started_pids[@]+"${started_pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
  for dir in ${started_dirs[@]+"${started_dirs[@]}"}; do
    case "$dir" in
      /private/tmp/silo-traced-* | "$work"/*) rm -rf -- "$dir" ;;
    esac
  done
  rm -rf -- "$work"
}
trap cleanup EXIT

mkdir -p "$work/app/Scripts" "$work/app/.build/Silo.app/Contents/MacOS"
cp "$script" "$work/app/Scripts/launch-traced.sh"
printf '#!/bin/sh\nexec sleep 30\n' >"$work/app/.build/Silo.app/Contents/MacOS/Silo"
chmod +x "$work/app/.build/Silo.app/Contents/MacOS/Silo"
copy="$work/app/Scripts/launch-traced.sh"

failures=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }

# Runs the copy with "$@" and keeps what it printed in $out and its status in $status. A stand-in
# app it started and its run folder are noted for the cleanup.
out=""
status=0
run() {
  out="$("$@" 2>&1)"
  status=$?
  local pid dir
  pid="$(sed -n 's/^app_pid=//p' <<<"$out")"
  dir="$(sed -n 's/^run_dir=//p' <<<"$out")"
  if [[ -n "$pid" ]]; then started_pids+=("$pid"); fi
  if [[ -n "$dir" ]]; then started_dirs+=("$dir"); fi
}

# ---------------------------------------------------------------------------------------------
# 1. The mock engine on the owner's data, named in another case or through a firmlink, while
#    the owner's data folder does not exist yet. The mock engine would make it, and the owner's
#    Silo would then read the mock's computers as its own.
# ---------------------------------------------------------------------------------------------
home="$work/home"
mkdir -p "$home/Library/Application Support"
owner="$home/Library/Application Support/Silo"
variants=("$home/Library/Application Support/silo" "$home/library/application support/SILO")
if [[ -d "/System/Volumes/Data$work" ]]; then variants+=("/System/Volumes/Data$owner"); fi
for data in "${variants[@]}"; do
  run env -u SILO_DATA -u ATELIER_TMP HOME="$home" bash "$copy" --engine mock --data "$data"
  if [[ $status -ne 0 && "$out" == *"never runs on the owner's data"* ]]; then
    pass "mock engine refused on the owner's absent data named $data"
  else
    fail "mock engine not refused on the owner's absent data named $data: $(head -1 <<<"$out")"
  fi
  [[ ! -e "$owner" ]] || fail "the owner's data folder $owner was made"
done
# A folder that is not the owner's is not refused by the guard.
run env -u SILO_DATA -u ATELIER_TMP HOME="$home" bash "$copy" --engine mock --data "$work/elsewhere"
if [[ "$out" != *"never runs on the owner's data"* ]]; then
  pass "mock engine not refused on a folder of its own"
else
  fail "mock engine refused on a folder of its own: $(head -1 <<<"$out")"
fi

# ---------------------------------------------------------------------------------------------
# 1b. --data naming the owner's data with the default engine, none. The app would connect to
#     the owner's running engine, and the agent would drive the owner's computers, without the
#     --live-data the owner has to ask for.
# ---------------------------------------------------------------------------------------------
home2="$work/home2"
owner2="$home2/Library/Application Support/Silo"
mkdir -p "$owner2"
for data in "$owner2" "$home2/Library/Application Support/silo"; do
  for engine in none local; do
    run env -u SILO_DATA -u ATELIER_TMP HOME="$home2" bash "$copy" --engine "$engine" --data "$data"
    if [[ $status -ne 0 && "$out" == *"--live-data"* && "$out" != *"app_pid="* ]]; then
      pass "--engine $engine --data $data is refused and points to --live-data"
    else
      fail "--engine $engine --data $data (status $status): $(grep -E '^(app_pid|data_dir)=' <<<"$out" | tr '\n' ' ')$(head -1 <<<"$out")"
    fi
  done
done
# --live-data stays the way to reach it, with the default engine.
run env -u SILO_DATA -u ATELIER_TMP HOME="$home2" bash "$copy" --live-data
if [[ $status -eq 0 && "$out" == *"data_dir=$owner2"* ]]; then
  pass "--live-data still starts the app on the owner's data"
else
  fail "--live-data (status $status): $(head -1 <<<"$out")"
fi

# ---------------------------------------------------------------------------------------------
# 2. A trace mode the app reads as off. `dump_cmd` sends SIGUSR1, which ends an app that does
#    not trace, so it is never printed then; a word the app does not know is refused.
# ---------------------------------------------------------------------------------------------
run env -u ATELIER_TMP bash "$copy" --trace bogus
if [[ $status -ne 0 && "$out" == *"--trace"* && "$out" != *"app_pid="* ]]; then
  pass "--trace bogus is refused before the app starts"
else
  fail "--trace bogus started the app (status $status): $(grep -E '^(app_pid|dump_cmd)=' <<<"$out" | tr '\n' ' ')"
fi
run env -u ATELIER_TMP bash "$copy" --trace off
if [[ $status -eq 0 && "$out" == *"app_pid="* && "$out" != *"dump_cmd="* ]]; then
  pass "--trace off prints no dump_cmd"
else
  fail "--trace off (status $status) prints $(grep -E '^dump_cmd=' <<<"$out")"
fi
run env -u ATELIER_TMP bash "$copy" --trace focus,panel
if [[ $status -eq 0 && "$out" == *"dump_cmd=kill -USR1 "* ]]; then
  pass "--trace focus,panel prints dump_cmd"
else
  fail "--trace focus,panel (status $status) prints no dump_cmd: $(head -1 <<<"$out")"
fi

# ---------------------------------------------------------------------------------------------
# 3. $ATELIER_TMP short in characters but long in bytes, under a UTF-8 locale. The run folder
#    must go to /private/tmp, as for any path too long for the engine's socket.
# ---------------------------------------------------------------------------------------------
accented="$work/$(printf 'é%.0s' $(seq 1 30))"
mkdir -p "$accented"
run env LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 ATELIER_TMP="$accented" bash "$copy"
if [[ $status -eq 0 && "$out" == *"run_dir=/private/tmp/silo-traced-"* ]]; then
  pass "a long accented \$ATELIER_TMP falls back to /private/tmp"
else
  fail "a long accented \$ATELIER_TMP (status $status): $(head -1 <<<"$out")"
fi
leftover="$(ls -A "$accented")"
if [[ -z "$leftover" ]]; then
  pass "nothing is left in \$ATELIER_TMP"
else
  fail "left in \$ATELIER_TMP: $leftover"
fi

if [[ $failures -gt 0 ]]; then
  echo "$failures case(s) failed"
  exit 1
fi
echo "every case passed"
