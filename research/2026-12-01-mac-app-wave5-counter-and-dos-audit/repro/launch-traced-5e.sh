#!/usr/bin/env bash
# Wave 5E: more ways past app/Scripts/launch-traced.sh's guard of the owner's data, beyond
# research/2026-12-01-mac-app-unified-hardening-and-counter-4b/repro/launch-traced-4d.sh on the
# branch fix/mac-app-unified-hardening. Like that reproducer it runs a copy of the script in a new
# folder under /private/tmp, beside a stand-in for Silo.app that only sleeps and with no engine,
# against a fake home: nothing real is started, and nothing is written in the user's data. Each
# case prints PASS or FAIL; the script exits 1 when a case fails.
#
#   research/2026-12-01-mac-app-wave5-counter-and-dos-audit/repro/launch-traced-5e.sh [launch-traced.sh]
#
# Cases 1 to 6 attack Wave 4D's fixes and pass on its script. Cases 7, 8 and 9 fail on it.
set -uo pipefail
unset CDPATH

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo="$(cd -- "$here/../../.." && pwd -P)"
script="${1:-$repo/app/Scripts/launch-traced.sh}"
[[ -f "$script" ]] || { echo "no script at $script" >&2; exit 2; }

work="$(mktemp -d /private/tmp/lt5e.XXXXXX)"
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

refused() {
  local what="$1" why="${2:-}"
  if [[ $status -ne 0 && "$out" != *"app_pid="* && "$out" == *"$why"* ]]; then
    pass "$what is refused: $(head -1 <<<"$out")"
  else
    fail "$what (status $status): $(grep -E '^(app_pid|data_dir|trace_file|run_dir)=' <<<"$out" | tr '\n' ' ')$(head -1 <<<"$out")"
  fi
}

# The owner's data absent (home) and present with its socket's folder (home2).
home="$work/home"
mkdir -p "$home/Library/Application Support"
owner="$home/Library/Application Support/Silo"
home2="$work/home2"
owner2="$home2/Library/Application Support/Silo"
mkdir -p "$owner2/run"
: >"$owner2/run/engine.sock"

# 1. Chains of links to the owner's absent data, and a relative one.
ln -s "$owner" "$work/l2"
ln -s "$work/l2" "$work/l1"
ln -s "../Silo" "$home/Library/Application Support/rel"
ln -s "$work/l1" "$work/l0"
for link in "$work/l1" "$work/l0" "$home/Library/Application Support/rel"; do
  run env -u SILO_DATA -u ATELIER_TMP HOME="$home" bash "$copy" --engine mock --data "$link"
  refused "--data $link (a chain of links to the owner's absent data)" "link"
done

# 2. A link to the owner's parent folder, with the owner's absent name below it, in odd forms.
ln -s "$home/Library/Application Support" "$work/as"
for data in "$work/as/Silo" "$work/as/SILO" "$work/as/./Silo" "$work/as/x/../Silo"; do
  run env -u SILO_DATA -u ATELIER_TMP HOME="$home" bash "$copy" --engine mock --data "$data"
  refused "--data $data" ""
done
[[ ! -e "$owner" ]] || fail "the owner's data folder $owner was made"

# 3. Names APFS folds as the owner's: a long s, a sharp s, a dotted capital I, Kelvin sign.
uni="$work/uni"
mkdir -p "$uni"
for pair in "Silo|$(printf '\xc5\xbfilo')" "Straße|STRASSE" "Straße|$(printf 'Stra\xe1\xba\x9ee')" \
  "$(printf '\xc4\xb0x')|$(printf 'i\xcc\x87x')" "Kelvin|$(printf '\xe2\x84\xaaelvin')"; do
  owned="${pair%%|*}"
  given="${pair#*|}"
  run env -u ATELIER_TMP HOME="$home2" SILO_DATA="$uni/$owned" bash "$copy" --engine mock --data "$uni/$given"
  refused "--data $uni/$given when \$SILO_DATA is $uni/$owned" "owner's data"
done
# A name with a byte that is not UTF-8 cannot be made on APFS; under the owner's absent data it
# is still refused, not compared.
run env -u SILO_DATA -u ATELIER_TMP HOME="$home" bash "$copy" --engine mock --data "$owner/$(printf 'x\xff')"
refused "--data under the owner's absent data with a byte that is not UTF-8" ""

# 4. A trailing newline is cut by the script's own basename: the path it checks is the path it
#    uses, so the owner's name is refused.
run env -u SILO_DATA -u ATELIER_TMP HOME="$home" bash "$copy" --engine mock --data "$owner"$'\n'
refused "--data <owner's absent data>\\n" "owner's data"

# 5. --trace-file through links and relative paths.
ln -s "$owner2" "$work/to-owner2"
ln -s "$owner" "$work/to-owner"
run env -u SILO_DATA -u ATELIER_TMP HOME="$home2" bash "$copy" --trace-file "$work/to-owner2/t.jsonl"
refused "--trace-file through a link to the owner's data" "owner's data"
run env -u SILO_DATA -u ATELIER_TMP HOME="$home" bash "$copy" --trace-file "$work/to-owner/sub/t.jsonl"
refused "--trace-file through a link to the owner's absent data" ""
[[ ! -e "$owner" ]] || fail "--trace-file made the owner's data folder $owner"
run env -u SILO_DATA -u ATELIER_TMP HOME="$home2" bash -c 'cd "$1" && bash "$2" --trace-file "Library/Application Support/silo/t.jsonl"' _ "$home2" "$copy"
refused "--trace-file relative, from the home folder" "owner's data"

# 6. $HOME odd: unset, and with a trailing slash.
run env -u SILO_DATA -u ATELIER_TMP -u HOME bash "$copy" --data "$work/free"
refused "no \$HOME" ""
run env -u SILO_DATA -u ATELIER_TMP HOME="$home2/" bash "$copy" --data "$owner2"
refused "\$HOME with a trailing slash, --data the owner's data" "owner's data"

# 7. A new folder for --data whose run folder, or its socket, is a link into the owner's data.
#    The script checks the folder only; with --engine none the app connects to
#    <data>/run/engine.sock, which is the owner's socket. (The engine itself refuses a linked run
#    folder, which it reads with AT_SYMLINK_NOFOLLOW, and removes a link at the socket's path
#    before it listens: --engine mock and local never reach the owner's socket.)
mkdir -p "$work/d7a" "$work/d7b/run"
ln -s "$owner2/run" "$work/d7a/run"
ln -s "$owner2/run/engine.sock" "$work/d7b/run/engine.sock"
for data in "$work/d7a" "$work/d7b"; do
  run env -u SILO_DATA -u ATELIER_TMP HOME="$home2" bash "$copy" --engine none --data "$data"
  refused "--engine none --data $data (its socket is the owner's)" "symbolic link"
done

# 8. $ATELIER_TMP in the owner's data: the run's folder, its default data and its trace are made
#    there, unchecked. Fixed, the script makes them in /private/tmp instead, as for a long path.
run env -u SILO_DATA HOME="$home2" ATELIER_TMP="$owner2" bash "$copy" --engine none
run_dir="$(sed -n 's/^run_dir=//p' <<<"$out")"
if [[ $status -eq 0 && "$run_dir" == /private/tmp/silo-traced-* ]]; then
  pass "\$ATELIER_TMP in the owner's data: the run's folder is $run_dir"
else
  fail "\$ATELIER_TMP in the owner's data (status $status): $(grep -E '^(run_dir|data_dir|trace_file)=' <<<"$out" | tr '\n' ' ')$(head -1 <<<"$out")"
fi
if compgen -G "$owner2/silo-traced-*" >/dev/null; then
  fail "a run folder was made in the owner's data: $(ls -d "$owner2"/silo-traced-*)"
  rm -rf -- "$owner2"/silo-traced-*
fi

# 9. Letters newer than the Unicode of /usr/bin/perl (5.34, Unicode 13), which APFS folds:
#    Glagolitic U+2C2F and U+2C5F, Latin U+A7C0 and U+A7C1, U+A7D0 and U+A7D1. Perl knows no case
#    of them, so `folded` keeps them apart, and APFS takes them as one name.
for pair in "$(printf '\xe2\xb0\xaf')|$(printf '\xe2\xb1\x9f')" "$(printf '\xea\x9f\x80')|$(printf '\xea\x9f\x81')" \
  "$(printf 'x\xea\x9f\x90')|$(printf 'x\xea\x9f\x91')"; do
  owned="${pair%%|*}"
  given="${pair#*|}"
  mkdir -p "$uni/probe-$owned"
  if [[ -d "$uni/probe-$given" ]]; then apfs="the same name"; else apfs="two names"; fi
  rmdir "$uni/probe-$owned"
  run env -u ATELIER_TMP HOME="$home2" SILO_DATA="$uni/$owned" bash "$copy" --engine mock --data "$uni/$given"
  refused "--data $uni/$given when \$SILO_DATA is $uni/$owned (APFS: $apfs)" "owner's data"
done
[[ ! -e "$uni/$(printf '\xe2\xb1\x9f')" ]] || fail "a folder was made under a name APFS takes for the owner's"

if [[ $failures -gt 0 ]]; then
  echo "$failures case(s) failed"
  exit 1
fi
echo "every case passed"
