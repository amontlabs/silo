#!/bin/bash
# The before/after soak: the same three phases with stock libkrun 715c1c98 and with the
# consolidated stack (libkrun-patches/), one after the other. Each timed phase holds the shared
# measuring lock. Per build:
#   raw    12,000 raw vsock connections on one computer, 4,000 each 1, 8 and 32 at a time
#   ssh     2,000 SSH connections (ssh -> nc -U -> vsock port 22), 1,000 each 1 and 4 at a time
#   forks  20 cold forks of a running source (live and paused in turn), each with the banner
#          probe loop, `ssh echo ready`, four more SSH commands and 200 raw connections
# usage: soak-all.sh OUT     (B=/tmp/silo-r1-vsock; needs soak-base and soak-silo built)
set -u
R="$(cd "$(dirname "$0")/.." && pwd)"; B="${B:-/tmp/silo-r1-vsock}"; OUT="$1"
mkdir -p "$OUT"
run() { # BUILD HELPER HELPER_ARGS
  local b="$1"
  export HELPER="$2" HELPER_ARGS="$3"
  python3 -I "$R/scripts/soak.py" raw "$OUT/$b/raw" 4000 --conc 1,8,32 --lock > "$OUT/$b-raw.log" 2>&1
  python3 -I "$R/scripts/soak.py" ssh "$OUT/$b/ssh" 1000 --conc 1,4 --lock > "$OUT/$b-ssh.log" 2>&1
  python3 -I "$R/scripts/soak.py" boots "$OUT/$b/forks" 20 --source --raw-per-boot 200 --lock > "$OUT/$b-forks.log" 2>&1
}
# Stock libkrun ends a Zig helper by SIGPIPE when a client closes mid-reply (raw kinds abort and
# abortrx do), so its helper ignores SIGPIPE; the consolidated stack needs no such help.
run stock "$B/soak-base/bin/soak-helper" "--ignore-sigpipe"
run silo "$B/soak-silo/bin/soak-helper" ""
echo soak-all-done
