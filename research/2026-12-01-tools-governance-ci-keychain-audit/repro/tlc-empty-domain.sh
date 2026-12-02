#!/usr/bin/env bash
# The zero-dead-actions gate of tools/tla/tlc against an action that never fires because the set it
# ranges over is empty. TLC instantiates `\E m \in Msgs : Send(m)` once per element of the constant
# Msgs; with Msgs = {} there is no instance, the coverage report omits Send entirely, and the gate,
# which reads only the lines TLC printed, passes a spec where Send fired zero times.
#
#   research/2026-12-01-tools-governance-ci-keychain-audit/repro/tlc-empty-domain.sh
#
# Exit 0: the dead action is refused. Exit 1: the spec passes (the bug). Needs Java and tla2tools.jar.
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
printf 'SPECIFICATION Spec\nCONSTANT Msgs = {}\nINVARIANT TypeOK\n' >"$work/EmptyDomain.cfg"
ATELIER_TMP=$work "$root/tools/tla/tlc" "$work/EmptyDomain.tla" >"$work/log" 2>&1
status=$?
if [ "$status" -eq 0 ]; then
  echo "BUG: tools/tla/tlc passed a spec whose action Send never fired; its coverage block:"
  sed -n '/^The coverage statistics/,/^End of statistics/p' "$work/log" | grep '^<'
  exit 1
fi
echo "ok: refused (exit $status)"
