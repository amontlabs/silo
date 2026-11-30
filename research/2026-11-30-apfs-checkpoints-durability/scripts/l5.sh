#!/bin/bash
# l5.sh LEVEL: checkpoints of a running computer's disk.raw, at one fragmentation level of it.
# The computer (4 vCPUs, 4 GiB) writes numbered 4 KiB records with O_DIRECT|O_DSYNC
# (guest-writer.py) while the host takes N checkpoints one second apart, in five runs of the writer:
#   base    none, the writer alone
#   clone   clonefile(2) of disk.raw while the computer runs, no pause            (arm off)
#   pclone  handle.pause(), clonefile, handle.resume(): libkrun's pause as shipped (arm off)
#   wclone  pause_wait(), clonefile, resume_wait(): patch 0004, vCPUs frozen first (arm off)
#   delta   copy-before-write deltas on libkrun's write hook; the last one taken
#           paused with a reference clonefile at the same moment, to check it exactly (arm delta)
# A heartbeat from inside (a line a millisecond over SSH) shows each stop as the host sees it.
# Then every checkpoint is read back (delta: restored from the live disk and the deltas) and checked
# in a checker computer (check-snaps.sh). The computer's disk is a clone of the image of LEVEL
# that prep-levels.sh made (fresh: the base disk; 100000, 500000: cut into that many pieces with
# each block written back with its own bytes). Timed parts hold the measuring lock.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
LEVEL="$1"; N="${N:-10}"; PARTS="${PARTS:-clones delta}"
V=l5; D="$B/vm/$V"; SN="$B/snaps/$LEVEL"; DD="$SN/delta"
OUT="$R/raw/l5/$LEVEL${TAG:+-$TAG}"; mkdir -p "$OUT" "$SN" "$DD"
LOCKLOG="$OUT/lock.log"
HB=""
cleanup() {
  [ -n "$HB" ] && kill "$HB" 2>/dev/null
  lock_release
  vm_stop "$V" > /dev/null 2>&1
}
trap cleanup EXIT
trap 'exit 130' INT TERM
mkdir -p "$D"
until [ -f "$B/vm/ready-$LEVEL" ] || [ "$LEVEL" = smoke ]; do sleep 10; done
rm -f "$D/disk.raw"
if [ "$LEVEL" = smoke ]; then cp -c "$B/vm/base/disk.raw" "$D/disk.raw"; else cp -c "$B/vm/l5-$LEVEL.raw" "$D/disk.raw"; fi
"$B/bin/fragbench" extents "$D/disk.raw" > "$OUT/extents.json"; cat "$OUT/extents.json"

guest() { vm_ssh "$V" "$@"; }
fetch() { scp -F /dev/null -q -i "$B/key/id" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o ProxyCommand="nc -U $D/ssh.sock" "silo@sb4:$1" "$2"; }

one_run() { # MODE: the writer, N checkpoints of MODE, the writer stopped and its latencies fetched
  local mode="$1" k r
  guest "rm -f lat-$mode.bin; nohup python3 guest-writer.py seq.dat 16384 lat-$mode.bin > w-$mode.out 2>&1 < /dev/null &"
  python3 -I "$R/scripts/heartbeat.py" "$OUT/hb-$mode.txt" ssh -F /dev/null -q -i "$B/key/id" -o IdentitiesOnly=yes \
    -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ProxyCommand="nc -U $D/ssh.sock" silo@sb4 \
    'exec python3 -u -c "import time,sys
while True:
    sys.stdout.write(\"x\\n\"); time.sleep(0.001)"' &
  HB=$!
  sleep 3
  for k in $(seq 1 "$N"); do
    case "$mode" in
      base) r='{}' ;;
      clone|pclone|wclone) r="$(vm_ctl "$V" "$mode" "$SN/$mode-$k.raw")" ;;
      delta)
        if [ "$k" -lt "$N" ]; then r="$(vm_ctl "$V" ckpt "$DD" "d-$k")"
        else r="$(vm_ctl "$V" pckpt "$DD" "d-$k" "$SN/ref-$k.raw")"; fi ;;
    esac
    echo "{\"mode\":\"$mode\",\"k\":$k,\"t\":$(python3 -c 'import time; print(time.time())'),\"reply\":$r}" >> "$OUT/ctl.jsonl"
    sleep 1
  done
  sleep 2
  kill "$HB" 2>/dev/null; wait "$HB" 2>/dev/null; HB=""
  guest "pkill -TERM -f guest-writer.py; for i in \$(seq 50); do [ -s lat-$mode.bin ] && break; sleep 0.2; done; cat w-$mode.out"
  fetch "lat-$mode.bin" "$OUT/lat-$mode.bin"
}

boot() { # ARM
  VM_CPUS=4 VM_MEM=4096 vm_boot "$V" "$1"
  echo "ssh after $(vm_wait "$V" 180) s ($1)"
  scp -F /dev/null -q -i "$B/key/id" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o ProxyCommand="nc -U $D/ssh.sock" "$R/scripts/guest-writer.py" silo@sb4:
  guest '[ -f seq.dat ] || dd if=/dev/zero of=seq.dat bs=1M count=64 oflag=direct conv=fsync status=none; sync; cat /proc/mounts | grep " / "'
}

: > "$OUT/ctl.jsonl"
if [[ " $PARTS " == *" clones "* ]]; then
  boot off
  lock_acquire "l5 $LEVEL clone modes"
  echo "loadavg $(loadavg)" > "$OUT/loadavg.txt"
  for m in base clone pclone wclone; do one_run "$m"; done
  lock_release
  vm_stop "$V"
fi

rm -f "$DD"/d-*
boot delta
lock_acquire "l5 $LEVEL delta"
echo "loadavg delta $(loadavg)" >> "$OUT/loadavg.txt"
one_run delta
vm_ctl "$V" stats > "$OUT/delta-stats.json"
lock_release
vm_stop "$V"
cp "$D/out/ctl.log" "$OUT/helper-ctl-delta.log"
grep "slow hook" "$D/out/launcher.log" > "$OUT/slow-hooks.txt"

# Each delta checkpoint read back: the live disk with deltas k..N laid over it.
lock_acquire "l5 $LEVEL restores"
: > "$OUT/restore.jsonl"
for k in $(seq 1 "$N"); do
  ds=(); for j in $(seq "$k" "$N"); do ds+=("$DD/d-$j"); done
  r="$("$CK" restore "$D/disk.raw" "$SN/delta-$k.raw" "${ds[@]}")"
  echo "{\"k\":$k,\"deltas\":${#ds[@]},\"restore\":$r}" >> "$OUT/restore.jsonl"
done
# A clone checkpoint read back: a clonefile of it, the computer stopped.
for m in clone wclone; do
  [ -f "$SN/$m-1.raw" ] && echo "{\"from\":\"$m-1\",\"restore\":$("$CK" restore "$SN/$m-1.raw" "$SN/back-$m.raw")}" >> "$OUT/restore-clone.jsonl"
  rm -f "$SN/back-$m.raw"
done
lock_release
if cmp -s "$SN/delta-$N.raw" "$SN/ref-$N.raw"; then echo '{"delta_equals_reference":true}' > "$OUT/exact.json"
else echo "{\"delta_equals_reference\":false,\"first_difference\":\"$(cmp "$SN/delta-$N.raw" "$SN/ref-$N.raw" 2>&1 | head -1)\"}" > "$OUT/exact.json"; fi
cat "$OUT/exact.json"
du -k "$DD" | tail -1 > "$OUT/delta-du.txt"; ls -l "$DD" > "$OUT/delta-files.txt"

imgs=(); for m in clone pclone wclone delta; do for k in $(seq 1 "$N"); do [ -f "$SN/$m-$k.raw" ] && imgs+=("$SN/$m-$k.raw"); done; done
: > "$OUT/check.jsonl"
bash "$R/scripts/check-snaps.sh" "$OUT/check.jsonl" "${imgs[@]}"
rm -rf "$SN"
echo "l5 $LEVEL done"
