#!/bin/bash
# Part 2, the cost of discards: four of guest-bench.sh's workloads (research/2026-11-29-jbd2-benchmark:
# build, checkout, npmci, smallfiles) with the root filesystem mounted `discard`, where each journal
# commit sends the blocks it freed as discards and libkrun punches them with F_PUNCHHOLE, against
# `nodiscard`, where nothing is sent. One computer of 8 vCPUs and 8 GiB on the delta arm with no
# checkpoint open, so the hook only counts the discards. ROUNDS rounds, the order of the two mounts
# turned each round. Holds the measuring lock throughout.
# Out: raw/gbench/runs.jsonl
set -uo pipefail
. "$(dirname "$0")/lib.sh"
ROUNDS="${1:-4}"
OUT="$R/raw/gbench"; mkdir -p "$OUT"; J="$OUT/runs.jsonl"; : > "$J"
LOCKLOG="$OUT/lock.log"
V=gb; D="$B/vm/$V"
cleanup() { lock_release; vm_stop "$V" > /dev/null 2>&1; rm -f "$D/disk.raw"; }
trap cleanup EXIT
trap 'exit 130' INT TERM
mkdir -p "$D"; rm -f "$D/disk.raw"; cp -c "$B/vm/base/disk.raw" "$D/disk.raw"
VM_CPUS=8 VM_MEM=8192 vm_boot "$V" delta
vm_wait "$V" 180 > /dev/null || exit 1
vm_ssh "$V" 'sudo fstrim / ; sync; for w in build checkout npmci smallfiles; do ./guest-bench.sh $w > /dev/null; done'  # warm-up, not counted
lock_acquire "gbench discard vs nodiscard"
for r in $(seq 1 "$ROUNDS"); do
  if [ $((r % 2)) = 1 ]; then order="discard nodiscard"; else order="nodiscard discard"; fi
  for m in $order; do
    vm_ssh "$V" "sudo mount -o remount,$m / && sync"
    for w in build checkout npmci smallfiles; do
      s0="$(vm_ctl "$V" stats)"; a0=$(alloc_bytes "$D/disk.raw")
      e="$(vm_ssh "$V" "./guest-bench.sh $w" | awk '/elapsed/{print $2}')"
      sleep 6  # a journal commit after the workload's own sync sends the rest of its discards
      s1="$(vm_ctl "$V" stats)"; a1=$(alloc_bytes "$D/disk.raw")
      python3 -c 'import json,sys; s0,s1=json.loads(sys.argv[5])["hook"],json.loads(sys.argv[6])["hook"]
print(json.dumps({"round":int(sys.argv[1]),"mount":sys.argv[2],"workload":sys.argv[3],"elapsed_s":float(sys.argv[4] or "nan"),
 "discards":s1["discards"]-s0["discards"],"discard_mib":(s1["discard_bytes"]-s0["discard_bytes"])/1048576,
 "writes":s1["writes"]-s0["writes"],"write_mib":(s1["write_bytes"]-s0["write_bytes"])/1048576,
 "image_alloc_change_mib":(int(sys.argv[8])-int(sys.argv[7]))/1048576,"loadavg":float(sys.argv[9])}))' \
        "$r" "$m" "$w" "$e" "$s0" "$s1" "$a0" "$a1" "$(loadavg)" >> "$J"
      tail -1 "$J"
    done
  done
done
lock_release
