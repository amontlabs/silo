#!/bin/bash
# Applies Silo's libkrun series to its upstream base in a temporary clone and, with --test, runs
# the tests of the crates the series touches. The clone is removed on exit.
#
#   verify-patches.sh [--test] [--keep DIR]
#
# --keep DIR clones into DIR (which must not exist) and leaves it there, for a build.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="${LIBKRUN_REPO:-https://github.com/libkrun/libkrun}"
BASE=715c1c9857576c7a1e2057abcaf4a782ba527f97   # libkrun main, 2026-11-23
test=0 keep=""
while [ $# -gt 0 ]; do
  case "$1" in
    --test) test=1 ;;
    --keep) keep="$2"; shift ;;
    *) echo "usage: $0 [--test] [--keep DIR]" >&2; exit 64 ;;
  esac
  shift
done

if [ -n "$keep" ]; then
  [ ! -e "$keep" ] || { echo "$keep exists" >&2; exit 1; }
  W="$keep"
else
  W="$(mktemp -d "${TMPDIR:-/tmp}/silo-libkrun.XXXXXX")"
  trap 'rm -rf "$W"' EXIT
fi
git() { command git -c user.name=Silo -c user.email=silo@localhost -c commit.gpgsign=false "$@"; }

git clone -q "$REPO" "$W"
cd "$W"
git checkout -q "$BASE"
git am -q "$HERE"/patches/*.patch
patches=("$HERE"/patches/*.patch)
echo "applied ${#patches[@]} patches on $BASE"

[ $test -eq 1 ] || exit 0
cargo test -p krun-utils
cargo test -p krun-devices --features blk,net
cargo test -p libkrun --features blk,net
