#!/bin/bash
# latency.sh OUT N: latency.py on a fresh computer per arm (tap, then marks).
set -u
export B=/tmp/sjb R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
O="$1"; N="${2:-10}"; mkdir -p "$O"
for arm in tap marks; do
  n="lat-$arm"; rm -rf "$B/vm/$n"; mkdir -p "$B/vm/$n"; cp -c "$B/vm/base/disk.raw" "$B/vm/$n/disk.raw"
  VM_CPUS=4 VM_MEM=4096 vm_boot "$n" "$arm"; echo "== $arm, boot $(vm_wait "$n" 120) s"
  sleep 10
  python3 -I "$R/scripts/latency.py" "$n" "$arm" "$O/latency.jsonl" "$N"
  vm_stop "$n"; rm -rf "$B/vm/$n"
done
