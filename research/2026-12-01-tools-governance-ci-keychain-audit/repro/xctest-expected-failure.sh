#!/usr/bin/env bash
# The Swift verdict of tools/ci/check.sh against a real `swift test` run (Swift 6.3.2, macOS 26)
# whose XCTest case passed only through XCTExpectFailure, XCTest's known issue. The verdict refuses
# Swift Testing's withKnownIssue; it must refuse this run too.
#
#   research/2026-12-01-tools-governance-ci-keychain-audit/repro/xctest-expected-failure.sh
#
# Exit 0: refused, as it must be. Exit 1: taken (the bug).
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../../.." && pwd)
eval "$(sed -n '/^SWIFT_TESTING_MARK=/p;/^swift_tests_verdict()/,/^}/p' "$root/tools/ci/check.sh")"
if swift_tests_verdict "$here/xctest-expected-failure.log" >/dev/null 2>&1; then
  echo "BUG: swift_tests_verdict took a run whose XCTest case passed through XCTExpectFailure"
  exit 1
fi
echo "ok: a run with an XCTest expected failure is refused"
