#!/usr/bin/env bash
# `tools/ci/check.sh plan` must check the plan of the checkout the script is in, wherever it is run
# from. Run once from the top of the checkout and once from a directory that holds another plan,
# it must give the same result. Before the fix it found the plan from the working directory and
# checked the other one.
#
#   research/2026-12-01-tools-governance-ci-keychain-audit/repro/plan-step-cwd.sh
#
# Exit 0: both runs checked the checkout's plan. Exit 1: the second checked the other plan (the bug).
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../../.." && pwd)
other=$(mktemp -d "${TMPDIR:-/tmp}/plan-step-cwd.XXXXXX") || exit 2
trap 'rm -rf "$other"' EXIT
# Another directory whose plan/ fails the check in its own way: it has no parts.json.
mkdir -p "$other/plan" && printf '[]\n' >"$other/plan/order.json"
summary() { grep -vE '^(== |note: )' "$1" | sort; }
(cd "$root" && "$root/tools/ci/check.sh" plan) >"$other/from-root.log" 2>&1
from_root=$?
(cd "$other" && "$root/tools/ci/check.sh" plan) >"$other/from-other.log" 2>&1
from_other=$?
if [ "$from_root" -eq "$from_other" ] && [ "$(summary "$other/from-root.log")" = "$(summary "$other/from-other.log")" ] && ! grep -q 'plan/parts.json: -: missing' "$other/from-other.log"; then
  echo "ok: check.sh plan checked $root/plan from both directories (exit $from_root)"
  exit 0
fi
echo "BUG: check.sh plan, run from $other, checked $other/plan and not $root/plan:"
grep -m 3 'plan/' "$other/from-other.log"
exit 1
