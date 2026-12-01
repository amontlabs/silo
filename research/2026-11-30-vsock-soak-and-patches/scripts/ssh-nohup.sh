#!/bin/bash
# The original failure end to end: 200 SSH commands one after the other, ssh's ProxyCommand
# `nc -U` inheriting an ignored SIGHUP (as under nohup), so each command ends when libkrun closes
# nc's socket. A command not done in 30 s is a stall. Stock libkrun 715c1c98, then the stack.
# usage: ssh-nohup.sh OUT   (B=/tmp/silo-r1-vsock)
R="$(cd "$(dirname "$0")/.." && pwd)"; B="${B:-/tmp/silo-r1-vsock}"; OUT="$1"; mkdir -p "$OUT"
export SSH_SIGHUP=inherit SOAK_VM=nh LOCK=0
trap '' HUP
HELPER=$B/soak-base/bin/soak-helper HELPER_ARGS=--ignore-sigpipe python3 -I "$R/scripts/soak.py" ssh "$OUT/stock" 200 --conc 1 > "$OUT/stock.log" 2>&1
HELPER=$B/soak-silo/bin/soak-helper HELPER_ARGS= python3 -I "$R/scripts/soak.py" ssh "$OUT/silo" 200 --conc 1 > "$OUT/silo.log" 2>&1
echo ssh-nohup-done
