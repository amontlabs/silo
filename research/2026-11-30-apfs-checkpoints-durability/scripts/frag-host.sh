#!/bin/bash
# frag-host.sh LEVEL: Part 1 on the host, at one fragmentation level of the image prep-levels.sh
# made ($B/host/f-LEVEL.raw: 24 GiB sparse, 8 GiB written, cut into about LEVEL pieces by rounds of
# random 4 KiB overwrites each ended by a clonefile, the last 10 kept, as #365 and the Mac kit's
# test 03 do). A writer paced at 1,000 random 4 KiB writes a second runs while REPS checkpoints are
# taken (20 by default), by clonefile and by a copy-before-write delta, cached and with a flush
# after each write.
# Holds the measuring lock. Out: raw/frag-host/stall.jsonl and extents.jsonl.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
LEVEL="$1"
OUT="$R/raw/frag-host"; mkdir -p "$OUT"
LOCKLOG="$OUT/lock.log"
H="$B/host"; F="$H/f-$LEVEL.raw"; WD="$H/work-$LEVEL"
REPS="${REPS:-20}"
cleanup() { lock_release; rm -rf "$WD"; }
trap cleanup EXIT
trap 'exit 130' INT TERM
until [ -f "$H/ready-$LEVEL" ]; do sleep 10; done
mkdir -p "$WD"
lock_acquire "frag-host level $LEVEL"
"$B/bin/fragbench" extents "$F" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); d["level"]=sys.argv[1]; print(json.dumps(d))' "$LEVEL" >> "$OUT/extents.jsonl"
la="$(loadavg)"
for mode in cached dsync; do for act in clone delta; do
  line="$("$B/bin/fragbench" stall "$F" "$mode" "$act" "$REPS" "$WD")" || line="{\"failed\":\"stall $mode $act\"}"
  printf '%s\n' "$line" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); d.update(level=sys.argv[1], loadavg=float(sys.argv[2])); print(json.dumps(d))' "$LEVEL" "$la" >> "$OUT/stall.jsonl"
  echo "$LEVEL $mode $act: $(tail -1 "$OUT/stall.jsonl" | cut -c1-300)"
done; done
lock_release
