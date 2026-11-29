#!/usr/bin/env bash
# The whole check of this repository. CI and the merge gate both run it.
#
#   check.sh          every part, in order
#   check.sh PART     one part: deps, typecheck, tests, build, engine, plan or links
#
# The links part needs lychee 0.24.2: $LYCHEE when set, otherwise lychee on PATH.
# The engine part needs zig 0.17.1: $ZIG when set, otherwise zig on PATH.
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

LYCHEE_VERSION=0.24.2
ZIG_VERSION=0.17.1
WEBSITE=$ROOT/website
ENGINE=$ROOT/engine

deps() { step website-deps npm_deps "$WEBSITE"; }

typecheck() { step website-typecheck npm --prefix "$WEBSITE" run typecheck; }

# Every test suite, in order: the website's, the plan tool's, the Workshop tool's.
tests() {
  step website-tests npm --prefix "$WEBSITE" test -- --maxWorkers=2
  step plan-tests npm --prefix "$ROOT/tools/plan" test
  step workshop-tests npm --prefix "$ROOT/tools/workshop" test
}

build() { step website-build npm --prefix "$WEBSITE" run build; }

zig_engine() {
  local zig=${ZIG:-zig} version
  if ! command -v "$zig" >/dev/null 2>&1; then
    echo "zig $ZIG_VERSION is not installed; put it on PATH or set ZIG" >&2
    return 1
  fi
  version=$("$zig" version 2>&1)
  if [ "$version" != "$ZIG_VERSION" ]; then
    echo "zig $ZIG_VERSION is required, found: $version" >&2
    return 1
  fi
  # In order: the header as C reads it, the build, the source check (which also checks every test
  # the tree holds runs), every test with the limits of a release and with the tiny ones, then
  # the simulators of the core, at both limits, and of its loop.
  (
    cd "$ENGINE" &&
      cc -std=c11 -Wall -Wextra -Werror -fsyntax-only include/silo_client.h &&
      "$zig" build &&
      "$zig" build check-source &&
      zig_tests "$zig" &&
      zig_tests "$zig" -Dlimits_profile=tiny &&
      "$zig" build sim &&
      "$zig" build sim-tiny &&
      "$zig" build loop-sim
  )
}

# zig_tests ZIG [OPTION...]: runs every test step of the engine, none from its cache, and fails
# when one ran no test (`every-check-runs`): a step that ran tests says how many passed, and a
# step whose tests were all skipped or that holds none says 0, or no count at all.
zig_tests() {
  local zig=$1 log status steps empty
  shift
  log=$(mktemp "${TMPDIR:-/tmp}/silo-engine-tests.XXXXXX") || return 1
  "$zig" build test --summary all -Drerun=true "$@" >"$log" 2>&1
  status=$?
  steps=$(grep -E 'run test( |$)' "$log")
  empty=$(printf '%s\n' "$steps" | grep -vE 'run test [1-9][0-9]* pass')
  if [ "$status" -ne 0 ]; then
    tail -n 60 "$log" >&2
  elif [ -z "$steps" ]; then
    echo "zig build test $*: no test step ran" >&2
    status=1
  elif [ -n "$empty" ]; then
    echo "zig build test $*: a test step ran no test:" >&2
    printf '%s\n' "$empty" >&2
    status=1
  else
    echo "zig build test $*: $(printf '%s\n' "$steps" | wc -l | tr -d ' ') test steps, each ran tests; $(grep -oE 'Build Summary: .*' "$log")"
  fi
  rm -f "$log"
  return "$status"
}

engine() { step engine zig_engine; }

plan() { step plan-check "$ROOT/tools/plan/bin/plan" check; }

# Relative links in every tracked Markdown file, offline so web links never
# make the check flaky.
lychee_links() {
  local lychee=${LYCHEE:-lychee} version files=()
  if ! command -v "$lychee" >/dev/null 2>&1; then
    echo "lychee $LYCHEE_VERSION is not installed (https://github.com/lycheeverse/lychee/releases/tag/lychee-v$LYCHEE_VERSION); put it on PATH or set LYCHEE" >&2
    return 1
  fi
  version=$("$lychee" --version 2>&1)
  if [ "$version" != "lychee $LYCHEE_VERSION" ]; then
    echo "lychee $LYCHEE_VERSION is required, found: $version" >&2
    return 1
  fi
  while IFS= read -r -d '' file; do files+=("$file"); done < <(git -C "$ROOT" ls-files -z -- '*.md')
  if [ "${#files[@]}" -eq 0 ]; then
    echo "no tracked Markdown file found" >&2
    return 1
  fi
  (cd "$ROOT" && "$lychee" --offline --no-progress "${files[@]}")
}

links() { step links lychee_links; }

part=${1:-all}
[ $# -le 1 ] || die "usage: check.sh [deps|typecheck|tests|build|engine|plan|links]"
case "$part" in
  all) deps; typecheck; tests; build; engine; plan; links ;;
  deps | typecheck | tests | build | engine | plan | links) "$part" ;;
  *) die "unknown part '$part' (deps, typecheck, tests, build, engine, plan or links)" ;;
esac
finish
