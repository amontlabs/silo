#!/usr/bin/env bash
# The whole check of this repository. CI and the merge gate both run it.
#
#   check.sh          every part, in order
#   check.sh PART     one part: deps, typecheck, tests, build, engine, app, plan or links
#
# The links part needs lychee 0.24.2: $LYCHEE when set, otherwise lychee on PATH.
# The engine and app parts need zig 0.17.1: $ZIG when set, otherwise zig on PATH.
# The app part runs on macOS only, with swift on PATH; elsewhere it says it is skipped and passes.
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

# zig_present ZIG: fails unless ZIG is installed at ZIG_VERSION.
zig_present() {
  local zig=$1 version
  if ! command -v "$zig" >/dev/null 2>&1; then
    echo "zig $ZIG_VERSION is not installed; put it on PATH or set ZIG" >&2
    return 1
  fi
  version=$("$zig" version 2>&1)
  if [ "$version" != "$ZIG_VERSION" ]; then
    echo "zig $ZIG_VERSION is required, found: $version" >&2
    return 1
  fi
}

zig_engine() {
  local zig=${ZIG:-zig}
  zig_present "$zig" || return 1
  # In order: the check of how test steps are counted, the header as C reads it, the build, the
  # source check (which also checks every test the tree holds runs), every test with the limits
  # of a release and with the tiny ones, the C interface built for debugging (whose frames are
  # the largest, and must fit the stack of a thread an app starts), then the simulators of the
  # core, at both limits, and of its loop.
  zig_tests_selfcheck || return 1
  (
    cd "$ENGINE" &&
      cc -std=c11 -Wall -Wextra -Werror -fsyntax-only include/silo_client.h &&
      "$zig" build &&
      "$zig" build check-source &&
      zig_tests "$zig" &&
      zig_tests "$zig" -Dlimits_profile=tiny &&
      "$zig" build test-c-api -Doptimize=debug &&
      "$zig" build sim &&
      "$zig" build sim-tiny &&
      "$zig" build loop-sim
  )
}

# tested_roots: how many modules of engine/build.zig's table run their tests: each a test step.
tested_roots() {
  awk '/^const modules = \[_\]Mod\{/ { on = 1; next } on && /^\};/ { on = 0 } on' "$ENGINE/build.zig" |
    grep '\.name = ' | grep -vc '\.tested = false'
}

# test_steps LOG: the lines of the build summary of LOG that are test steps, one per step. What
# a test printed comes before the summary, under a line `run test stderr` that is no step.
test_steps() {
  sed -n '/^Build Summary:/,$p' "$1" | grep -E '^[ |+-]*run test( |$)'
}

# tests_verdict LOG EXPECTED: fails unless the summary of LOG holds EXPECTED test steps and each
# ran tests (`every-check-runs`): a step that ran tests says how many passed, and a step whose
# tests were all skipped or that holds none says 0, or no count at all.
tests_verdict() {
  local log=$1 expected=$2 steps count empty
  steps=$(test_steps "$log")
  count=$(printf '%s' "$steps" | grep -c 'run test')
  empty=$(printf '%s\n' "$steps" | grep -vE 'run test [1-9][0-9]* pass')
  if [ "$count" -eq 0 ]; then
    echo "no test step ran" >&2
    return 1
  elif [ "$count" -ne "$expected" ]; then
    echo "$count test steps ran, $expected modules run their tests" >&2
    return 1
  elif [ -n "$empty" ]; then
    echo "a test step ran no test:" >&2
    printf '%s\n' "$empty" >&2
    return 1
  fi
  echo "$count test steps, each ran tests; $(grep -oE 'Build Summary: .*' "$log")"
}

# zig_tests_selfcheck: the verdict on test steps catches what it must (`check-must-catch-a-fault`):
# it takes a summary whose steps all ran tests, one of which printed to stderr, and refuses one
# with a step whose tests were all skipped, one with a step that holds none, and one that lacks a
# step.
zig_tests_selfcheck() {
  local log status=0
  log=$(mktemp "${TMPDIR:-/tmp}/silo-engine-selfcheck.XXXXXX") || return 1
  summary() {
    printf 'test\n+- run test stderr\nhello from a test\n\nBuild Summary: 5/5 steps succeeded; 3/3 tests passed\ntest success\n'
    printf '%s\n' "$@"
  }
  summary '+- run test 1 pass (1 total) 455ms MaxRSS:2M' '+- run test 2 pass (2 total) 251ms MaxRSS:2M' >"$log"
  tests_verdict "$log" 2 >/dev/null 2>&1 || { echo "check.sh: a summary whose every step ran tests was refused" >&2; status=1; }
  summary '+- run test 1 pass (1 total) 455ms MaxRSS:2M' '+- run test 0 pass, 1 skip (1 total) 251ms MaxRSS:2M' >"$log"
  tests_verdict "$log" 2 >/dev/null 2>&1 && { echo "check.sh: a step whose tests were all skipped was taken" >&2; status=1; }
  summary '+- run test 1 pass (1 total) 455ms MaxRSS:2M' '+- run test success 251ms MaxRSS:2M' >"$log"
  tests_verdict "$log" 2 >/dev/null 2>&1 && { echo "check.sh: a step that holds no test was taken" >&2; status=1; }
  summary '+- run test 1 pass (1 total) 455ms MaxRSS:2M' >"$log"
  tests_verdict "$log" 2 >/dev/null 2>&1 && { echo "check.sh: a summary that lacks a step was taken" >&2; status=1; }
  rm -f "$log"
  return "$status"
}

# zig_tests ZIG [OPTION...]: runs every test step of the engine, none from its cache, and fails
# unless each module that runs its tests ran some (`tests_verdict`).
zig_tests() {
  local zig=$1 log status expected
  shift
  expected=$(tested_roots) || return 1
  log=$(mktemp "${TMPDIR:-/tmp}/silo-engine-tests.XXXXXX") || return 1
  "$zig" build test --summary all -Drerun=true "$@" >"$log" 2>&1
  status=$?
  if [ "$status" -ne 0 ]; then
    tail -n 60 "$log" >&2
  elif ! tests_verdict "$log" "$expected" | sed "s/^/zig build test $*: /"; then
    echo "zig build test $*: the test steps did not all run" >&2
    status=1
  fi
  rm -f "$log"
  return "$status"
}

engine() { step engine zig_engine; }

# The marks Swift Testing starts its own lines with: a test or suite started, passed, failed,
# passed with a known issue, did not run to its end (skipped or cancelled), and details.
SWIFT_TESTING_MARK='(◇|✔|✘|━|➜|↳)'

# swift_tests_verdict LOG: fails unless the swift test run of LOG passed with at least one test,
# and every test ran to its end with no issue (`every-check-runs`). Only the runners' own lines
# count, so a test named with the word skipped, or a line a test printed, changes nothing. The
# summary counts skipped and cancelled tests among those it ran, so they are looked for apart.
swift_tests_verdict() {
  local log=$1 summary count bad
  bad=$(grep -E "^✘ |^➜ |^$SWIFT_TESTING_MARK (Test|Suite) .* with [1-9][0-9]* known issues?\.\$|^Test Case '.*' skipped \(|with [1-9][0-9]* tests? skipped" "$log" | head -n 20)
  if [ -n "$bad" ]; then
    echo "a test failed, was skipped, was cancelled or has a known issue:" >&2
    printf '%s\n' "$bad" >&2
    return 1
  fi
  summary=$(grep -E '^✔ Test run with [0-9]+ tests? in [0-9]+ suites? passed after [0-9.]+ seconds\.$' "$log" | tail -n 1)
  if [ -z "$summary" ]; then
    echo "no passing Swift Testing summary" >&2
    return 1
  fi
  count=$(printf '%s\n' "$summary" | sed -E 's/^✔ Test run with ([0-9]+) tests?.*/\1/')
  if [ "$count" -eq 0 ]; then
    echo "the run held no test: $summary" >&2
    return 1
  fi
  printf '%s\n' "${summary#✔ }"
}

# swift_tests_selfcheck: the verdict on a swift test run catches what it must
# (`check-must-catch-a-fault`). It takes a run whose tests all passed, with a test named with the
# word skipped and a line a test printed with it. It refuses a run that held no test, one with a
# skipped test, a skipped suite, a cancelled test, a known issue, a failed test, an XCTest test
# skipped, one with no summary, and one whose only summary is a line a test printed. The lines
# are those swift test prints.
swift_tests_selfcheck() {
  local log status=0
  log=$(mktemp "${TMPDIR:-/tmp}/silo-app-selfcheck.XXXXXX") || return 1
  swift_run() {
    printf '\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds\n'
    printf '◇ Test run started.\n'
    printf '%s\n' "$@"
  }
  taken() {
    swift_run "$@" >"$log"
    swift_tests_verdict "$log" >/dev/null 2>&1
  }
  taken '◇ Test "restore is skipped: the head holds" started.' 'engine: Test connection skipped.' \
    '✔ Test "restore is skipped: the head holds" passed after 0.001 seconds.' '✔ Test a() passed after 0.001 seconds.' \
    '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' ||
    { echo "check.sh: a run whose every test passed was refused" >&2; status=1; }
  taken '✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.' &&
    { echo "check.sh: a run that held no test was taken" >&2; status=1; }
  taken '➜ Test b() skipped: "off"' '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
    { echo "check.sh: a run with a skipped test was taken" >&2; status=1; }
  taken '➜ Suite S skipped.' '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
    { echo "check.sh: a run with a skipped suite was taken" >&2; status=1; }
  taken '➜ Test c() was cancelled after 0.001 seconds: "not now"' '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
    { echo "check.sh: a run with a cancelled test was taken" >&2; status=1; }
  taken '━ Test k() passed after 0.001 seconds with 1 known issue.' \
    '━ Test run with 2 tests in 1 suite passed after 0.001 seconds with 1 known issue.' &&
    { echo "check.sh: a run with a known issue was taken" >&2; status=1; }
  taken '✘ Test a() failed after 0.001 seconds with 1 issue.' '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
    { echo "check.sh: a run with a failed test was taken" >&2; status=1; }
  taken "Test Case '-[T.X testSkip]' skipped (0.001 seconds)." \
    '	 Executed 1 test, with 1 test skipped and 0 failures (0 unexpected) in 0.001 (0.001) seconds' \
    '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
    { echo "check.sh: a run with an XCTest test skipped was taken" >&2; status=1; }
  taken '✔ Test a() passed after 0.001 seconds.' &&
    { echo "check.sh: a run with no summary was taken" >&2; status=1; }
  taken '✔ Test a() passed after 0.001 seconds.' 'engine: ✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
    { echo "check.sh: a run whose only summary a test printed was taken" >&2; status=1; }
  rm -f "$log"
  return "$status"
}

# swift_tests APP: runs the tests already built in APP, and fails unless they all passed, at least
# one ran and none was skipped (`swift_tests_verdict`). What swift test printed goes to a file
# removed when the subshell ends. On a failure, the lines that name what failed come first, then
# the end of the run.
swift_tests() {
  (
    local log status
    log=$(mktemp "${TMPDIR:-/tmp}/silo-app-tests.XXXXXX") || exit 1
    trap 'rm -f "$log"' EXIT
    (cd "$1" && swift test --skip-build) >"$log" 2>&1
    status=$?
    if [ "$status" -ne 0 ]; then
      echo "swift test failed; what failed:" >&2
      grep -E "^✘ |recorded an issue|^Test Case '.*' failed|error:" "$log" | head -n 40 >&2
      echo "the end of the run:" >&2
      tail -n 60 "$log" >&2
      exit "$status"
    fi
    if ! swift_tests_verdict "$log" | sed 's/^/swift test: /'; then
      tail -n 60 "$log" >&2
      exit 1
    fi
  )
}

# The Mac app, on macOS only: the verdict's own check, the engine's library and its E2E harness
# into app/.zig-out, the package and its tests with every warning an error, every test, and the
# signed bundle, built with the same flags so nothing is compiled twice.
mac_app() {
  if [ "$(uname -s)" != "Darwin" ]; then
    echo "mac-app: skipped on $(uname -s) (macOS only)"
    return 0
  fi
  local zig=${ZIG:-zig} app=$ROOT/app
  if ! command -v swift >/dev/null 2>&1; then
    echo "swift is not installed; install Xcode or its command line tools" >&2
    return 1
  fi
  zig_present "$zig" || return 1
  swift_tests_selfcheck || return 1
  ZIG=$zig "$app/Scripts/build-engine-lib.sh" safe || return 1
  (cd "$ENGINE" && "$zig" build e2e-engine --prefix "$app/.zig-out") || return 1
  (cd "$app" && swift build --build-tests -Xswiftc -warnings-as-errors) || return 1
  swift_tests "$app" || return 1
  ZIG=$zig "$app/Scripts/bundle-app.sh" debug || return 1
  codesign --verify "$app/.build/Silo.app"
}

app() { step app mac_app; }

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
[ $# -le 1 ] || die "usage: check.sh [deps|typecheck|tests|build|engine|app|plan|links]"
case "$part" in
  all) deps; typecheck; tests; build; engine; app; plan; links ;;
  deps | typecheck | tests | build | engine | app | plan | links) "$part" ;;
  *) die "unknown part '$part' (deps, typecheck, tests, build, engine, app, plan or links)" ;;
esac
finish
