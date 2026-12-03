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

# run_step_bg NAME LOG COMMAND...: runs one check in its own process group in the background,
# capturing its output in LOG and recording its PID/PGID in SILO_LAST_BG_PID.
# Resets parent cleanup traps in the worker subshell so only the main shell tears down shared state.
run_step_bg() {
  local name=$1 log=$2
  shift 2
  set -m
  (
    trap - EXIT INT TERM
    SILO_BG_PIDS=()
    SILO_TEMP_DIRS=()
    SILO_RAMDISK_DEV=
    SILO_RAMDISK_CONTAINER=
    SILO_RAMDISK_MNT=
    local started=$SECONDS
    echo "== $name: $*"
    if "$@"; then
      echo "== $name: ok ($((SECONDS - started)) s)"
    else
      echo "== $name: FAILED ($((SECONDS - started)) s)" >&2
      exit 1
    fi
  ) </dev/null >"$log" 2>&1 &
  SILO_LAST_BG_PID=$!
  set +m
}

# Every test suite, run concurrently and reported in order: the verdict check, the website's
# (node --test, then vitest), the plan tool's, and the Workshop tool's.
tests() {
  prefer_direct_git
  setup_ramdisk
  local dir names pids logs i pid
  names=(tests-verdict website-tests plan-tests workshop-tests)
  dir=$(mktemp -d "${TMPDIR:-/tmp}/silo-tests-par.XXXXXX") || { failed+=(tests); return 1; }
  SILO_TEMP_DIRS+=("$dir")
  logs=("$dir/0.log" "$dir/1.log" "$dir/2.log" "$dir/3.log")
  pids=()
  run_step_bg tests-verdict "${logs[0]}" node_tests_selfcheck
  pid=$SILO_LAST_BG_PID; pids+=("$pid"); SILO_BG_PIDS+=("$pid")
  run_step_bg website-tests "${logs[1]}" node_suite 2 "$WEBSITE" -- --maxWorkers=2
  pid=$SILO_LAST_BG_PID; pids+=("$pid"); SILO_BG_PIDS+=("$pid")
  run_step_bg plan-tests "${logs[2]}" node_suite 1 "$ROOT/tools/plan"
  pid=$SILO_LAST_BG_PID; pids+=("$pid"); SILO_BG_PIDS+=("$pid")
  run_step_bg workshop-tests "${logs[3]}" node_suite 1 "$ROOT/tools/workshop"
  pid=$SILO_LAST_BG_PID; pids+=("$pid"); SILO_BG_PIDS+=("$pid")
  for i in 0 1 2 3; do
    if wait "${pids[$i]}"; then
      cat "${logs[$i]}"
    else
      cat "${logs[$i]}" >&2
      failed+=("${names[$i]}")
    fi
  done
  SILO_BG_PIDS=()
  rm -rf "$dir"
}

# strip_colors FILE: FILE without the terminal's color codes, which runners print when told to.
strip_colors() {
  sed "s/$(printf '\033')\[[0-9;]*m//g" "$1"
}

# node_tests_runs LOG: one line per run of node --test or vitest in LOG, from the summary each
# prints last: `<runner> <tests> <passed> <cancelled> <skipped and todo> <expected failures>`.
# An expected failure is a test that threw and passes because it is marked so (node's
# `expectFailure`, vitest's `it.fails`): node marks each one `# EXPECTED FAILURE` after its time,
# and vitest counts them in its summary.
node_tests_runs() {
  strip_colors "$1" | awk '
    /^ *✔ .* \([0-9.]+m?s\) # EXPECTED FAILURE$/ { expected += 1; next }
    /^ℹ tests [0-9]+$/ { tests = $3; pass = 0; cancelled = 0; left = 0; on = 1; next }
    on && /^ℹ pass [0-9]+$/ { pass = $3; next }
    on && /^ℹ cancelled [0-9]+$/ { cancelled = $3; next }
    on && /^ℹ skipped [0-9]+$/ { left += $3; next }
    on && /^ℹ todo [0-9]+$/ { left += $3; print "node", tests, pass, cancelled, left, expected + 0; on = 0; expected = 0; next }
    /^ +Tests +no tests$/ { print "vitest", 0, 0, 0, 0, 0; next }
    /^ +Tests +.* \([0-9]+\)$/ {
      total = $NF; gsub(/[()]/, "", total); passed = 0; left = 0; failing = 0
      if (match($0, /[0-9]+ passed/)) passed = substr($0, RSTART, RLENGTH - 7) + 0
      if (match($0, /[0-9]+ skipped/)) left += substr($0, RSTART, RLENGTH - 8) + 0
      if (match($0, /[0-9]+ todo/)) left += substr($0, RSTART, RLENGTH - 5) + 0
      if (match($0, /[0-9]+ expected fail/)) failing = substr($0, RSTART, RLENGTH - 14) + 0
      print "vitest", total, passed, 0, left, failing; next
    }
  '
}

# node_tests_verdict LOG RUNS: fails unless LOG holds RUNS runs of node --test or vitest, each of
# which ran tests, passed at least one, cancelled none and had no expected failure, and no test
# file of node --test held no test (`every-check-runs`). node --test exits 0 with no test file,
# and with only skipped and todo tests, and it reports a file that holds no test as one passing
# test named by its path. A test skipped or left todo beside tests that ran is the suite's own,
# with its reason; the count says it. An expected failure is a red test counted as passed, so it is
# refused, as a known issue is in the Swift verdict.
node_tests_verdict() {
  local log=$1 expected=$2 runs count bad empty
  runs=$(node_tests_runs "$log")
  count=$(printf '%s' "$runs" | grep -c .)
  bad=$(printf '%s\n' "$runs" | awk 'NF == 6 && ($2 == 0 || $3 == 0 || $4 != 0 || $6 != 0)')
  empty=$(strip_colors "$log" | grep -E '^✔ [^ ]+\.test\.[cm]?[jt]sx? \([0-9.]+m?s\)$')
  if [ "$count" -ne "$expected" ]; then
    echo "$count test runs reported a summary, $expected expected" >&2
    return 1
  elif [ -n "$bad" ]; then
    echo "a run ran no test, passed none, cancelled some or had a failure its test expected (runner, tests, passed, cancelled, skipped and todo, expected failures):" >&2
    printf '%s\n' "$bad" >&2
    return 1
  elif [ -n "$empty" ]; then
    echo "a test file holds no test:" >&2
    printf '%s\n' "$empty" >&2
    return 1
  fi
  printf '%s\n' "$runs" | awk '{ printf "%s%s: %s tests, %s passed, %s skipped or todo", (NR > 1 ? "; " : ""), $1, $2, $3, $5 } END { print "" }'
}

# node_tests_selfcheck: the verdict on the Node suites catches what it must
# (`check-must-catch-a-fault`). It runs node --test on small suites, and takes one whose test
# passed beside a skipped and a todo test, in color too. It refuses one with no test file, one with
# a file that holds no test, one with only skipped and todo tests, one with a cancelled test, one
# with a failure its test expected, and a log that lacks a run. It takes vitest's summary of a run
# that passed tests, and refuses one whose tests were all skipped or todo, one that found none and
# one with an expected failure. The vitest lines are those vitest 5 prints.
node_tests_selfcheck() {
  (
    local dir dir_q status=0 head="import { test } from 'node:test';"
    dir=$(mktemp -d "${TMPDIR:-/tmp}/silo-node-selfcheck.XXXXXX") || exit 1
    dir_q=$(printf '%q' "$dir")
    trap "rm -rf $dir_q" EXIT
    trap "rm -rf $dir_q; exit 143" TERM
    # suite NAME [TEXT...]: a suite with one test file per TEXT, run by node --test into NAME.log.
    suite() {
      local name=$1 text i=0
      shift
      mkdir -p "$dir/$name/test"
      for text in "$@"; do
        i=$((i + 1))
        printf '%s\n' "$text" >"$dir/$name/test/t$i.test.mjs"
      done
      (cd "$dir/$name" && node --test test/ >"$dir/$name.log" 2>&1)
      return 0
    }
    taken() { node_tests_verdict "$dir/$1.log" "${2:-1}" >/dev/null 2>&1; }
    vitest_tests() { printf ' Test Files  1 passed (1)\n      Tests  %s\n' "$1" >>"$dir/$2.log"; }
    suite passed "$head test('a', () => {}); test('s', { skip: 'off' }, () => {}); test.todo('t');"
    taken passed || { echo "check.sh: a suite whose test passed was refused" >&2; status=1; }
    (cd "$dir/passed" && FORCE_COLOR=1 node --test test/ >"$dir/colored.log" 2>&1)
    taken colored || { echo "check.sh: a suite whose test passed, in color, was refused" >&2; status=1; }
    suite empty
    taken empty && { echo "check.sh: a suite with no test file was taken" >&2; status=1; }
    suite none '// no test here' "$head test('a', () => {});"
    taken none && { echo "check.sh: a suite with a file that holds no test was taken" >&2; status=1; }
    suite skipped "$head test('s', { skip: 'off' }, () => {}); test.todo('t', () => { throw new Error('t'); });"
    taken skipped && { echo "check.sh: a suite with only skipped and todo tests was taken" >&2; status=1; }
    sed 's/^ℹ cancelled 0$/ℹ cancelled 1/' "$dir/passed.log" >"$dir/cancelled.log"
    taken cancelled && { echo "check.sh: a suite with a cancelled test was taken" >&2; status=1; }
    taken passed 2 && { echo "check.sh: a log that lacks a run was taken" >&2; status=1; }
    cp "$dir/passed.log" "$dir/both.log" && vitest_tests '55 passed | 3 skipped (58)' both
    taken both 2 || { echo "check.sh: a node --test run and a vitest run that passed tests were refused" >&2; status=1; }
    cp "$dir/passed.log" "$dir/vskipped.log" && vitest_tests '1 skipped | 1 todo (2)' vskipped
    taken vskipped 2 && { echo "check.sh: a vitest run with only skipped and todo tests was taken" >&2; status=1; }
    cp "$dir/passed.log" "$dir/vnone.log" && vitest_tests 'no tests' vnone
    taken vnone 2 && { echo "check.sh: a vitest run with no test was taken" >&2; status=1; }
    suite expected "$head test('a', () => {}); test('k', { expectFailure: true }, () => { throw new Error('k'); });"
    taken expected && { echo "check.sh: a suite with a failure its test expected was taken" >&2; status=1; }
    cp "$dir/passed.log" "$dir/vexpected.log" && vitest_tests '1 passed | 1 expected fail (2)' vexpected
    taken vexpected 2 && { echo "check.sh: a vitest run with a failure its test expected was taken" >&2; status=1; }
    exit "$status"
  )
}

# node_suite RUNS DIR [ARG...]: runs DIR's npm test with ARGs and prints what it printed. It fails
# unless the run passed and its RUNS runs of node --test and vitest each ran tests
# (`node_tests_verdict`).
node_suite() {
  (
    local runs=$1 dir=$2 log log_q status
    shift 2
    log=$(mktemp "${TMPDIR:-/tmp}/silo-node-tests.XXXXXX") || exit 1
    log_q=$(printf '%q' "$log")
    trap "rm -f $log_q" EXIT
    trap "rm -f $log_q; exit 143" TERM
    npm --prefix "$dir" test "$@" 2>&1 | tee "$log"
    status=${PIPESTATUS[0]}
    if [ "$status" -eq 0 ] && ! node_tests_verdict "$log" "$runs" | sed "s|^|${dir#"$ROOT"/}: |"; then
      status=1
    fi
    exit "$status"
  )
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
  local zig=${ZIG:-zig} log_dir p1 p2 s1 s2
  zig_present "$zig" || return 1
  setup_ramdisk
  # In order: the check of how test steps are counted, the header as C reads it, the build, the
  # source check (which also checks every test the tree holds runs and enforces `.tiny = false`
  # exclusions), then in two bounded parallel waves: (1) every test with release limits alongside
  # all six simulators concurrently, and (2) every limit-dependent test with tiny limits alongside
  # the C interface built for debugging (whose frames are the largest, and must fit the stack of a
  # thread an app starts).
  zig_tests_selfcheck || return 1
  log_dir=$(mktemp -d "${TMPDIR:-/tmp}/silo-engine-par.XXXXXX") || return 1
  SILO_TEMP_DIRS+=("$log_dir")
  (cd "$ENGINE" && cc -std=c11 -Wall -Wextra -Werror -fsyntax-only include/silo_client.h) || { rm -rf "$log_dir"; return 1; }
  (cd "$ENGINE" && "$zig" build) || { rm -rf "$log_dir"; return 1; }
  (cd "$ENGINE" && "$zig" build check-source) || { rm -rf "$log_dir"; return 1; }

  set -m
  (
    trap - EXIT INT TERM
    SILO_BG_PIDS=()
    SILO_TEMP_DIRS=()
    SILO_RAMDISK_DEV=
    SILO_RAMDISK_CONTAINER=
    SILO_RAMDISK_MNT=
    cd "$ENGINE" && zig_tests "$zig"
  ) </dev/null >"$log_dir/prod.log" 2>&1 &
  p1=$!
  SILO_BG_PIDS=("$p1")
  (
    trap - EXIT INT TERM
    SILO_BG_PIDS=()
    SILO_TEMP_DIRS=()
    SILO_RAMDISK_DEV=
    SILO_RAMDISK_CONTAINER=
    SILO_RAMDISK_MNT=
    cd "$ENGINE" && "$zig" build sims
  ) </dev/null >"$log_dir/sims.log" 2>&1 &
  p2=$!
  SILO_BG_PIDS+=("$p2")
  set +m
  wait "$p1"; s1=$?
  wait "$p2"; s2=$?
  SILO_BG_PIDS=()
  if [ "$s1" -ne 0 ]; then cat "$log_dir/prod.log" >&2; else cat "$log_dir/prod.log"; fi
  if [ "$s2" -ne 0 ]; then cat "$log_dir/sims.log" >&2; else cat "$log_dir/sims.log"; fi
  if [ "$s1" -ne 0 ] || [ "$s2" -ne 0 ]; then
    rm -rf "$log_dir"
    return 1
  fi

  set -m
  (
    trap - EXIT INT TERM
    SILO_BG_PIDS=()
    SILO_TEMP_DIRS=()
    SILO_RAMDISK_DEV=
    SILO_RAMDISK_CONTAINER=
    SILO_RAMDISK_MNT=
    cd "$ENGINE" && zig_tests "$zig" -Dlimits_profile=tiny
  ) </dev/null >"$log_dir/tiny.log" 2>&1 &
  p1=$!
  SILO_BG_PIDS=("$p1")
  (
    trap - EXIT INT TERM
    SILO_BG_PIDS=()
    SILO_TEMP_DIRS=()
    SILO_RAMDISK_DEV=
    SILO_RAMDISK_CONTAINER=
    SILO_RAMDISK_MNT=
    cd "$ENGINE" && "$zig" build test-c-api -Doptimize=debug
  ) </dev/null >"$log_dir/capi.log" 2>&1 &
  p2=$!
  SILO_BG_PIDS+=("$p2")
  set +m
  wait "$p1"; s1=$?
  wait "$p2"; s2=$?
  SILO_BG_PIDS=()
  if [ "$s1" -ne 0 ]; then cat "$log_dir/tiny.log" >&2; else cat "$log_dir/tiny.log"; fi
  if [ "$s2" -ne 0 ]; then cat "$log_dir/capi.log" >&2; else cat "$log_dir/capi.log"; fi
  rm -rf "$log_dir"
  if [ "$s1" -ne 0 ] || [ "$s2" -ne 0 ]; then
    return 1
  fi
}

# tested_roots [prod|tiny] [BUILD_ZIG]: how many modules of BUILD_ZIG's table run their tests for
# the given limits profile: each a test step.
tested_roots() {
  local profile=${1:-prod} build_zig=${2:-$ENGINE/build.zig} rows
  rows=$(awk '/^const modules = \[_\]Mod\{/ { on = 1; next } on && /^\};/ { on = 0 } on' "$build_zig" |
    grep '\.name = ' | grep -vE '\.tested = \(*false\)*')
  if [ "$profile" = "tiny" ]; then
    printf '%s\n' "$rows" | grep -vcE '\.tiny = \(*false\)*'
  else
    printf '%s\n' "$rows" | grep -c .
  fi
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
# it takes a summary whose steps all ran tests, one of which printed to stderr, refuses one with a
# step whose tests were all skipped, one with a step that holds none, and one that lacks a step,
# and verifies profile-aware expected-step counting (`tested_roots prod` vs `tiny`).
zig_tests_selfcheck() {
  (
    local dir dir_q log fake_build status=0 prod_n tiny_n
    dir=$(mktemp -d "${TMPDIR:-/tmp}/silo-engine-selfcheck.XXXXXX") || exit 1
    dir_q=$(printf '%q' "$dir")
    trap "rm -rf $dir_q" EXIT
    trap "rm -rf $dir_q; exit 143" TERM
    log="$dir/summary.log"
    fake_build="$dir/build.zig"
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

    cat >"$fake_build" <<'EOF'
const modules = [_]Mod{
    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
    .{ .name = "io", .root = "src/io.zig", .imports = &.{"engine"}, .tiny = false },
    .{ .name = "support", .root = "test/support.zig", .imports = &.{}, .tested = false },
};
EOF
    prod_n=$(tested_roots prod "$fake_build")
    tiny_n=$(tested_roots tiny "$fake_build")
    [ "$prod_n" -eq 2 ] || { echo "check.sh: tested_roots prod counted $prod_n, expected 2" >&2; status=1; }
    [ "$tiny_n" -eq 1 ] || { echo "check.sh: tested_roots tiny counted $tiny_n, expected 1" >&2; status=1; }
    cat >"$fake_build" <<'EOF'
const modules = [_]Mod{
    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{} },
    .{ .name = "io", .root = "src/io.zig", .imports = &.{"engine"}, .tiny = (false) },
    .{ .name = "support", .root = "test/support.zig", .imports = &.{}, .tested = (false) },
};
EOF
    [ "$(tested_roots prod "$fake_build")" -eq 2 ] || { echo "check.sh: tested_roots prod miscounted parenthesized flags" >&2; status=1; }
    [ "$(tested_roots tiny "$fake_build")" -eq 1 ] || { echo "check.sh: tested_roots tiny miscounted parenthesized flags" >&2; status=1; }
    summary '+- run test 1 pass (1 total) 455ms MaxRSS:2M' >"$log"
    tests_verdict "$log" "$tiny_n" >/dev/null 2>&1 || { echo "check.sh: tiny summary with expected step count was refused" >&2; status=1; }
    tests_verdict "$log" "$prod_n" >/dev/null 2>&1 && { echo "check.sh: prod summary missing a tiny-excluded step was taken" >&2; status=1; }
    prod_n=$(tested_roots prod)
    tiny_n=$(tested_roots tiny)
    if [ "$prod_n" -le 0 ] || [ "$tiny_n" -le 0 ] || [ "$tiny_n" -gt "$prod_n" ]; then
      echo "check.sh: unexpected tested_roots counts on build.zig: prod=$prod_n tiny=$tiny_n" >&2
      status=1
    fi
    exit "$status"
  )
}

# zig_tests ZIG [OPTION...]: runs every test step of the engine for its profile, none from its
# cache, and fails unless each module that runs its tests ran some (`tests_verdict`).
zig_tests() {
  (
    local zig=$1 log log_q status expected profile=prod arg
    shift
    for arg in "$@"; do
      case "$arg" in
        -Dlimits_profile=tiny) profile=tiny ;;
      esac
    done
    expected=$(tested_roots "$profile") || exit 1
    log=$(mktemp "${TMPDIR:-/tmp}/silo-engine-tests.XXXXXX") || exit 1
    log_q=$(printf '%q' "$log")
    trap "rm -f $log_q" EXIT
    trap "rm -f $log_q; exit 143" TERM
    "$zig" build test --summary all -Drerun=true "$@" >"$log" 2>&1
    status=$?
    if [ "$status" -ne 0 ]; then
      cat "$log" >&2
    elif ! tests_verdict "$log" "$expected" | sed "s/^/zig build test $*: /"; then
      echo "zig build test $*: the test steps did not all run" >&2
      status=1
    fi
    exit "$status"
  )
}

engine() { step engine zig_engine; }

# The marks Swift Testing starts its own lines with: a test or suite started, passed, failed,
# passed with a known issue, did not run to its end (skipped or cancelled), and details.
SWIFT_TESTING_MARK='(◇|✔|✘|━|➜|↳)'

# swift_tests_verdict LOG: fails unless the swift test run of LOG passed with at least one test,
# and every test ran to its end with no issue (`every-check-runs`). Only the runners' own lines
# count, so a test named with the word skipped, or a line a test printed, changes nothing. The
# summary counts skipped and cancelled tests among those it ran, so they are looked for apart. An
# XCTest failure that XCTExpectFailure expected, XCTest's known issue, counts in no summary: its
# own lines are looked for.
swift_tests_verdict() {
  local log=$1 summary count bad
  bad=$(grep -E "^✘ |^➜ |^$SWIFT_TESTING_MARK (Test|Suite) .* with [1-9][0-9]* known issues?\.\$|^Test Case '.*' skipped \(|with [1-9][0-9]* tests? skipped|^XCTExpectFailure: |:[0-9]+: Expected failure in -\[" "$log" | head -n 20)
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
# skipped, an XCTest failure XCTExpectFailure expected, one with no summary, and one whose only
# summary is a line a test printed. The lines are those swift test prints.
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
  taken 'XCTExpectFailure: matcher accepted Assertion Failure at T.swift:4: XCTAssertEqual failed: ("1") is not equal to ("2")' \
    "T.swift:4: Expected failure in -[T.X testKnown]: XCTAssertEqual failed: (\"1\") is not equal to (\"2\")Reason: (known bug)" \
    "Test Case '-[T.X testKnown]' passed (0.001 seconds)." \
    '	 Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds' \
    '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
    { echo "check.sh: a run with an XCTest expected failure was taken" >&2; status=1; }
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
    local log log_q status
    log=$(mktemp "${TMPDIR:-/tmp}/silo-app-tests.XXXXXX") || exit 1
    log_q=$(printf '%q' "$log")
    trap "rm -f $log_q" EXIT
    trap "rm -f $log_q; exit 143" TERM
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
  setup_ramdisk
  swift_tests_selfcheck || return 1
  ZIG=$zig "$app/Scripts/build-engine-lib.sh" safe || return 1
  (cd "$ENGINE" && "$zig" build e2e-engine --prefix "$app/.zig-out") || return 1
  (cd "$app" && swift build --build-tests -Xswiftc -warnings-as-errors) || return 1
  swift_tests "$app" || return 1
  SILO_SKIP_ENGINE_LIB=1 ZIG=$zig "$app/Scripts/bundle-app.sh" debug || return 1
  codesign --verify "$app/.build/Silo.app"
}

app() { step app mac_app; }

# The plan of this checkout: the command looks for plan/ from the directory it runs in.
plan_check() { (cd "$ROOT" && "$ROOT/tools/plan/bin/plan" check); }

plan() { step plan-check plan_check; }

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
