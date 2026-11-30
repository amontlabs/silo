#!/bin/bash
# Part 3: the engine's write-ahead log on this Mac's SSD. ROUNDS rounds of the matrix (mode x record
# x records per flush x layout x clone), the order of the modes turned each round, then a smaller
# set while another program writes 8 MiB at a time and flushes. Each round holds the measuring lock.
# Out: raw/wal/runs.jsonl (one line per run, with round, load and loadavg).
set -uo pipefail
. "$(dirname "$0")/lib.sh"
ROUNDS="${1:-3}"
OUT="$R/raw/wal"; mkdir -p "$OUT"; J="$OUT/runs.jsonl"; : > "$J"
LOCKLOG="$OUT/lock.log"; : > "$LOCKLOG"
DIR="$B/wal"; mkdir -p "$DIR"
BG=""
cleanup() { [ -n "$BG" ] && { kill "$BG" 2>/dev/null; wait "$BG" 2>/dev/null; }; rm -rf "$DIR"; lock_release; }
trap cleanup EXIT
trap 'exit 130' INT TERM

run() { # LOAD ROUND MODE REC PER FLUSHES LAYOUT CLONE
  local la line
  la="$(loadavg)"
  line="$("$B/bin/walbench" "$DIR" "$3" "$4" "$5" "$6" "$7" "$8")" || { echo "{\"failed\":\"$*\"}" >> "$J"; return; }
  printf '%s\n' "$line" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); d.update(load=sys.argv[1], round=int(sys.argv[2]), loadavg=float(sys.argv[3])); print(json.dumps(d))' "$1" "$2" "$la" >> "$J"
}
flushes_for() { case "$1" in 1) echo 300 ;; 8) echo 100 ;; *) echo 40 ;; esac; }

MODES=(none fsync barrier full)
for r in $(seq 1 "$ROUNDS"); do
  lock_acquire "wal round $r"
  for k in 0 1 2 3; do
    m="${MODES[$(( (k + r) % 4 ))]}"
    for rec in 4096 65536; do for per in 1 8 64; do for lay in prealloc append; do for cl in 0 1; do
      run quiet "$r" "$m" "$rec" "$per" "$(flushes_for "$per")" "$lay" "$cl"
    done; done; done; done
  done
  # F_PREALLOCATE'd space, never written, overwritten by the log
  for m in full barrier; do for cl in 0 1; do run quiet "$r" "$m" 4096 1 300 fprealloc "$cl"; done; done
  # New space for an overwrite: a 256 MiB log overwritten in full, 1 MiB per flush, with and without a clone
  for cl in 0 1; do run quiet "$r" barrier 1048576 1 256 prealloc "$cl"; done
  lock_release
  echo "round $r done: $(wc -l < "$J") runs"
done

lock_acquire "wal under a writer"
python3 -I - "$DIR/busy" <<'PY' &
import os, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
buf = os.urandom(8 << 20)
while True:
    for i in range(32):
        os.pwrite(fd, buf, i * len(buf))
    os.fsync(fd)
PY
BG=$!
sleep 2
for m in full barrier fsync; do for per in 1 8 64; do for cl in 0 1; do
  run busy 1 "$m" 4096 "$per" "$(flushes_for "$per")" prealloc "$cl"
done; done; done
kill "$BG"; wait "$BG" 2>/dev/null; BG=""
lock_release
echo "done: $(wc -l < "$J") runs"
