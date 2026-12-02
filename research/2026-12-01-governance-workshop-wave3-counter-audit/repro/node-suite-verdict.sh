#!/usr/bin/env bash
# What tools/ci/check.sh's tests part makes of a Node suite that ran nothing. node --test, the
# runner of the plan and Workshop suites and of the website's first half, exits 0 with no test
# file, with a file that holds no test (which it reports as one passing test named by its path),
# and with only skipped and todo tests. `every-check-runs` says a check that ran no case fails.
#
#   research/2026-12-01-governance-workshop-wave3-counter-audit/repro/node-suite-verdict.sh
#
# check.sh's verdict on a suite is node_tests_verdict when it has one, else npm's exit code, which is
# node --test's. Exit 0: each such suite is refused and a passing one is taken. Exit 1: a suite that
# ran nothing is taken (the bug).
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/node-suite-verdict.XXXXXX") || exit 2
trap 'rm -rf "$work"' EXIT
# check.sh's functions, without running a part: everything above its dispatch, beside common.sh.
mkdir -p "$work/ci"
sed '/^part=\${1:-all}$/,$d' "$root/tools/ci/check.sh" >"$work/ci/check.sh"
cp "$root/tools/ci/common.sh" "$work/ci/common.sh"
# shellcheck source=/dev/null
source "$work/ci/check.sh"
head="import { test } from 'node:test';"
mkdir -p "$work/empty/test" "$work/none/test" "$work/skipped/test" "$work/passed/test"
echo '// no test here' >"$work/none/test/x.test.mjs"
echo "$head test('s', { skip: 'off' }, () => {}); test.todo('t', () => { throw new Error('t'); });" >"$work/skipped/test/x.test.mjs"
echo "$head test('a', () => {}); test('s', { skip: 'no films' }, () => {});" >"$work/passed/test/x.test.mjs"
bug=0
for suite in empty none skipped passed; do
  (cd "$work/$suite" && node --test test/ >"$work/$suite.log" 2>&1)
  status=$?
  if declare -F node_tests_verdict >/dev/null; then
    node_tests_verdict "$work/$suite.log" 1 >/dev/null 2>&1 && verdict=taken || verdict=refused
  else
    [ "$status" -eq 0 ] && verdict=taken || verdict=refused
  fi
  echo "$suite: node --test exit $status, check.sh: $verdict"
  if [ "$suite" = passed ]; then [ "$verdict" = taken ] || bug=1; else [ "$verdict" = refused ] || bug=1; fi
done
[ "$bug" -eq 0 ] && echo "ok" || echo "BUG: check.sh takes a Node suite that ran no test"
exit "$bug"
