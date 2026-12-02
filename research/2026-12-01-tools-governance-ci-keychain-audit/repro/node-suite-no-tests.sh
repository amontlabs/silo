#!/usr/bin/env bash
# What `node --test`, the runner of the plan and Workshop suites that tools/ci/check.sh runs, exits
# with when a suite holds no test, or only skipped and todo tests. `every-check-runs` says a check
# that ran no case fails; check.sh gates Zig and Swift runs on that and not these suites.
#
#   research/2026-12-01-tools-governance-ci-keychain-audit/repro/node-suite-no-tests.sh
#
# Prints the exit code of each run. 0 for a run that ran nothing is the gap.
set -uo pipefail
work=$(mktemp -d "${TMPDIR:-/tmp}/node-suite.XXXXXX") || exit 2
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/empty/test" "$work/none/test" "$work/skipped/test"
echo '// no test here' >"$work/none/test/x.test.js"
printf "import { test } from 'node:test';\ntest('a', { skip: 'off' }, () => { throw new Error('x'); });\ntest.todo('b', () => { throw new Error('y'); });\n" >"$work/skipped/test/x.test.mjs"
for suite in empty none skipped; do
  (cd "$work/$suite" && node --test test/ >/dev/null 2>&1)
  echo "$suite: node --test exit $?"
done
