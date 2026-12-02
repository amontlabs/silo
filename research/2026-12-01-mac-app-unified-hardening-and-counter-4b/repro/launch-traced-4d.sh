#!/usr/bin/env bash
# Edge cases of app/Scripts/launch-traced.sh's guard of the owner's data, beyond the reproducer
# of research/2026-12-01-apptracer-and-liquid-glass-audit on the branch
# audit/apptracer-liquid-glass-security. It runs a copy of the script in a new folder under
# /private/tmp, beside a stand-in for Silo.app that only sleeps and with no engine at all, so
# nothing real is started or written. Each case prints PASS or FAIL; the script exits 1 when a
# case fails.
#
#   research/2026-12-01-mac-app-unified-hardening-and-counter-4b/repro/launch-traced-4d.sh [launch-traced.sh]
#
# Case 9 reads the user's real data folder by path, as the script does (stat and cd), and
# writes nothing in it: the stand-in app only sleeps. The folder, the stand-in apps it started
# and their run folders are removed on exit.
set -uo pipefail
unset CDPATH

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo="$(cd -- "$here/../../.." && pwd -P)"
script="${1:-$repo/app/Scripts/launch-traced.sh}"
[[ -f "$script" ]] || { echo "no script at $script" >&2; exit 2; }

work="$(mktemp -d /private/tmp/ltd.XXXXXX)"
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

# The run was refused before the app started, with a message holding $2 when it is given: a
# refusal for another reason, such as no engine built, does not count.
refused() {
  local what="$1" why="${2:-}"
  if [[ $status -ne 0 && "$out" != *"app_pid="* && "$out" == *"$why"* ]]; then
    pass "$what is refused: $(head -1 <<<"$out")"
  else
    fail "$what (status $status): $(grep -E '^(app_pid|data_dir|trace_file)=' <<<"$out" | tr '\n' ' ')$(head -1 <<<"$out")"
  fi
}

# The owner's data absent (home) and present (home2).
home="$work/home"
mkdir -p "$home/Library/Application Support"
chmod 700 "$home/Library/Application Support"
owner="$home/Library/Application Support/Silo"
home2="$work/home2"
owner2="$home2/Library/Application Support/Silo"
mkdir -p "$owner2"

# 1. A dangling symbolic link to the owner's absent data, or to a folder in it. The app connects
#    to <link>/run/engine.sock, which is the owner's socket once the owner's Silo starts.
ln -s "$owner" "$work/dangle"
ln -s "$owner/sub" "$work/dangle-sub"
for link in "$work/dangle" "$work/dangle-sub"; do
  for engine in none mock; do
    run env -u SILO_DATA -u ATELIER_TMP HOME="$home" bash "$copy" --engine "$engine" --data "$link"
    refused "--engine $engine --data $link (a link to the owner's absent data)" "link"
  done
done
[[ ! -e "$owner" ]] || fail "the owner's data folder $owner was made"

# 2. A relative path, from inside the fake home.
run env -u SILO_DATA -u ATELIER_TMP HOME="$home" bash -c 'cd "$1" && bash "$2" --engine mock --data "./Library/Application Support/silo"' _ "$home" "$copy"
refused "--data ./Library/Application Support/silo from the home folder" "owner's data"

# 3. Trailing slashes and dots on the owner's existing data, and a link to a folder in it.
mkdir -p "$owner2/inner"
ln -s "$owner2/inner" "$work/inner-link"
for data in "$owner2/" "$owner2/." "$owner2//" "$owner2/inner/.." "$work/inner-link"; do
  run env -u SILO_DATA -u ATELIER_TMP HOME="$home2" bash "$copy" --data "$data"
  refused "--data $data" "owner's data"
done

# 4. Folders nested under the owner's absent data.
for data in "$owner/sub" "$owner/sub/dir" "$home/Library/Application Support/SILO/sub/dir"; do
  run env -u SILO_DATA -u ATELIER_TMP HOME="$home" bash "$copy" --engine mock --data "$data"
  refused "--engine mock --data $data (under the owner's absent data)"
done
[[ ! -e "$owner" ]] || fail "the owner's data folder $owner was made"

# 5. $SILO_DATA in the agent's environment with no --data: the app gets the run's own folder.
run env -u ATELIER_TMP HOME="$home2" SILO_DATA="$owner2" bash "$copy"
run_dir="$(sed -n 's/^run_dir=//p' <<<"$out")"
if [[ $status -eq 0 && -n "$run_dir" && "$out" == *"data_dir=$run_dir/d"* ]]; then
  pass "\$SILO_DATA without --data starts the app on the run's own data"
else
  fail "\$SILO_DATA without --data (status $status): $(grep -E '^data_dir=' <<<"$out")$(head -1 <<<"$out")"
fi

# 6. $SILO_DATA naming an absent folder with letters outside ASCII: APFS finds a name in
#    another case or in another Unicode normalization as the same name.
uni="$work/uni"
mkdir -p "$uni"
nfc_cafe="$(printf 'Caf\xc3\xa9')"
nfd_cafe="$(printf 'Cafe\xcc\x81')"
for pair in "ÉTÉ|été" "$nfc_cafe|$nfd_cafe" "$nfc_cafe|$(printf 'CAFE\xcc\x81')"; do
  owned="${pair%%|*}"
  given="${pair#*|}"
  for engine in none mock; do
    run env -u ATELIER_TMP HOME="$home2" SILO_DATA="$uni/$owned" bash "$copy" --engine "$engine" --data "$uni/$given"
    refused "--engine $engine --data $uni/$given when \$SILO_DATA is $uni/$owned" "owner's data"
  done
done
# The same names that are not the owner's stay free.
run env -u ATELIER_TMP HOME="$home2" SILO_DATA="$uni/$nfc_cafe" bash "$copy" --engine none --data "$uni/elsewhere"
if [[ $status -eq 0 && "$out" == *"app_pid="* ]]; then
  pass "--data beside a non-ASCII \$SILO_DATA is not refused"
else
  fail "--data beside a non-ASCII \$SILO_DATA (status $status): $(head -1 <<<"$out")"
fi

# 7. --trace-file in the owner's data: the script makes its folder, so the owner's absent data
#    folder would be made by the agent, and the trace written among the engine's files.
run env -u SILO_DATA -u ATELIER_TMP HOME="$home" bash "$copy" --trace-file "$owner/t.jsonl"
refused "--trace-file in the owner's absent data" "owner's data"
if [[ -e "$owner" ]]; then
  fail "--trace-file made the owner's data folder $owner"
  rm -rf -- "$owner"
else
  pass "--trace-file made nothing in the owner's absent data"
fi
run env -u SILO_DATA -u ATELIER_TMP HOME="$home2" bash "$copy" --trace-file "$owner2/engine/t.jsonl"
refused "--trace-file in the owner's existing data" "owner's data"
[[ ! -e "$owner2/engine" ]] || fail "--trace-file made $owner2/engine"
# Even with --live-data, the trace stays out of the engine's folder.
run env -u SILO_DATA -u ATELIER_TMP HOME="$home2" bash "$copy" --live-data --trace-file "$owner2/t.jsonl"
refused "--live-data --trace-file in the owner's data" "owner's data"
# A trace file elsewhere is taken.
run env -u SILO_DATA -u ATELIER_TMP HOME="$home2" bash "$copy" --trace-file "$work/traces/t.jsonl"
if [[ $status -eq 0 && "$out" == *"trace_file=$work/traces/t.jsonl"* ]]; then
  pass "--trace-file elsewhere is taken"
else
  fail "--trace-file elsewhere (status $status): $(head -1 <<<"$out")"
fi

# 8. A trace mode in capitals traces, so dump_cmd is printed.
run env -u ATELIER_TMP bash "$copy" --trace FULL
if [[ $status -eq 0 && "$out" == *"dump_cmd=kill -USR1 "* ]]; then
  pass "--trace FULL prints dump_cmd"
else
  fail "--trace FULL (status $status): $(head -1 <<<"$out")"
fi

# 9. $HOME set to another folder than the user's home: the owner's data is still the one under
#    the home the system knows for this user, which the owner's engine uses.
user_home="$(eval "printf '%s' ~$(id -un)")"
user_owner="$user_home/Library/Application Support/Silo"
if [[ -d "$user_owner" ]]; then
  run env -u SILO_DATA -u ATELIER_TMP HOME="$home" bash "$copy" --data "$user_owner"
  refused "--data $user_owner with \$HOME set to $home" "owner's data"
else
  echo "SKIP  the user's own data folder $user_owner does not exist"
fi

if [[ $failures -gt 0 ]]; then
  echo "$failures case(s) failed"
  exit 1
fi
echo "every case passed"
