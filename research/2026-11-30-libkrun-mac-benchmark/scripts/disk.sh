#!/bin/bash
# disk.sh ROUNDS REPS OUT: the computer's disk (virtio-blk, ext4 on a raw file on APFS) against
# the Mac's own APFS (linux-vm-engine #5, L3). Each round, in an order that rotates every round:
# one fresh boot per libkrun sync mode (full: a guest flush is F_FULLFSYNC; relaxed: fsync;
# none: no flush offered to the guest), and one run on the Mac. In each, REPS times: the 1 GiB
# sequential write, 2,000 random 4 KiB synced writes, and the workloads (build, checkout, npmci,
# smallfiles; docker in the computer only). One JSON line per run to OUT/runs.jsonl with the
# load average before it. Each boot and each Mac run holds the measuring lock, or, with
# DISK_LOCK=round, each round holds it once. ROUND0 numbers the rounds after those of an earlier run.
set -u
R="$(cd "$(dirname "$0")/.." && pwd)"
export B=/tmp/sb1
. "$R/scripts/vm.sh"; . "$R/scripts/lock.sh"
ROUNDS="$1"; REPS="$2"; O="$3"
mkdir -p "$O"
trap 'lock_drop' EXIT
trap 'exit 130' INT TERM
ARMS=(full relaxed none host)
WORK=(build checkout npmci smallfiles docker)
H="$B/host"

rec() { # ARM REP BENCH JSON_OR_ELAPSED LOAD
  local j="$4"
  case "$j" in "{"*) ;; *) j="{\"s\":${j:-null}}" ;; esac
  echo "{\"round\":$r,\"arm\":\"$1\",\"rep\":$2,\"bench\":\"$3\",\"load\":$5,\"res\":$j}" >> "$O/runs.jsonl"
  echo "r$r $1 rep$2 $3 $j load $5"
}

hold() { [ "${DISK_LOCK:-}" = round ] || lock_take "$1"; }
give() { [ "${DISK_LOCK:-}" = round ] || lock_drop; }
for r in $(seq $((1 + ${ROUND0:-0})) $((ROUNDS + ${ROUND0:-0}))); do
  [ "${DISK_LOCK:-}" = round ] && lock_take "disk round $r"
  for k in 0 1 2 3; do
    arm="${ARMS[$(( (k + r) % 4 ))]}"
    if [ "$arm" = host ]; then
      hold "disk r$r host"
      for rep in $(seq 1 "$REPS"); do
        for m in nocache-fsync nocache-fullfsync; do l="$(loadavg)"; rec host "$rep" "seq-$m" "$(python3 -I "$R/scripts/disk.py" seq "$H" "$m")" "$l"; done
        for m in fsync fullfsync; do l="$(loadavg)"; rec host "$rep" "rand4k-$m" "$(python3 -I "$R/scripts/disk.py" rand4k "$H" "$m")" "$l"; done
        for w in build checkout npmci smallfiles; do
          l="$(loadavg)"; rec host "$rep" "$w" "$("$R/scripts/host-bench.sh" "$w" 2>/dev/null | awk '/^elapsed/{print $2}')" "$l"
        done
      done
      give
      continue
    fi
    n="d-$arm"; v="$B/vm/$n"
    rm -rf "$v"; mkdir -p "$v"
    cp -c "$B/vm/base/disk.raw" "$v/disk.raw"
    hold "disk r$r $arm"
    vm_boot "$n" --balloon replace --sync "$arm"
    vm_wait "$n" 180 > /dev/null || { echo "r$r $arm: no boot"; vm_kill "$n"; give; continue; }
    vm_ssh "$n" 'python3 -I bin/disk.py prep ~ > /dev/null; sync' < /dev/null
    sleep 15
    for rep in $(seq 1 "$REPS"); do
      l="$(loadavg)"; rec "$arm" "$rep" seq-direct "$(vm_ssh "$n" 'python3 -I bin/disk.py seq ~ direct' < /dev/null)" "$l"
      l="$(loadavg)"; rec "$arm" "$rep" rand4k-dsync "$(vm_ssh "$n" 'python3 -I bin/disk.py rand4k ~ dsync' < /dev/null)" "$l"
      for w in "${WORK[@]}"; do
        l="$(loadavg)"; rec "$arm" "$rep" "$w" "$(vm_ssh "$n" "bin/guest-bench.sh $w" < /dev/null 2>/dev/null | awk '/^elapsed/{print $2}')" "$l"
      done
    done
    echo "r$r $arm stop: $(vm_down "$n" 60)"
    give
    rm -rf "$v"
  done
  [ "${DISK_LOCK:-}" = round ] && lock_drop
done
