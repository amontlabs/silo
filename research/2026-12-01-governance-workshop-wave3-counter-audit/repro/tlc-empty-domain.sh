#!/usr/bin/env bash
# The zero-dead-actions gate of tools/tla/tlc against an action TLC never instantiates. TLC splits
# `\E m \in Msgs : Send(m)` into one action per element of the constant Msgs; with Msgs = {} there
# is none, the coverage report leaves Send out, and a gate that reads only the report's lines passes
# a spec where Send fired zero times. The configuration names its actions on a `\* ACTIONS:` line,
# which TLC reads as a comment.
#
#   research/2026-12-01-governance-workshop-wave3-counter-audit/repro/tlc-empty-domain.sh
#
# Exit 0: the gate refuses the run and names Send. Exit 1: the run passes (the bug). Exit 2: the run
# failed for another reason. Needs Java and tla2tools.jar.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../../.." && pwd)
work=$(mktemp -d "${ATELIER_TMP:-${TMPDIR:-/tmp}}/tlc-empty-domain.XXXXXX") || exit 2
trap 'rm -rf "$work"' EXIT
cat >"$work/EmptyDomain.tla" <<'TLA'
---- MODULE EmptyDomain ----
EXTENDS Naturals
CONSTANT Msgs
VARIABLE x
Init == x = 0
Inc == x < 2 /\ x' = x + 1
Reset == x = 2 /\ x' = 0
Send(m) == x' = m
Next == Inc \/ Reset \/ \E m \in Msgs : Send(m)
Spec == Init /\ [][Next]_x /\ WF_x(Next)
TypeOK == x \in 0..2
====
TLA
printf 'SPECIFICATION Spec\n\\* ACTIONS: Inc Reset Send\nCONSTANT Msgs = {}\nINVARIANT TypeOK\n' >"$work/EmptyDomain.cfg"
ATELIER_TMP=$work "$root/tools/tla/tlc" "$work/EmptyDomain.tla" >"$work/log" 2>&1
status=$?
if [ "$status" -eq 0 ]; then
  echo "BUG: tools/tla/tlc passed a spec whose action Send never fired; its coverage block:"
  sed -n '/^The coverage statistics/,/^End of statistics/p' "$work/log" | grep '^<'
  exit 1
fi
if grep -q "^tlc: .*not in TLC's coverage report.*Send" "$work/log"; then
  echo "ok: refused (exit $status):"
  grep '^tlc: ' "$work/log"
  exit 0
fi
echo "refused for another reason (exit $status):"
tail -n 5 "$work/log"
exit 2
