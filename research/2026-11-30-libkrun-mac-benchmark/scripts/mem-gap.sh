#!/bin/bash
# mem-gap.sh OUT: where an idle computer's memory goes when replace mode is on. One boot, 8 GiB,
# with --relieve-malloc, then after 60 s idle: the footprint, the helper's own regions (vmmap),
# the guest's free memory by block size (/proc/buddyinfo: free page reporting only reports free
# blocks of 2 MiB and more); then the same after compacting the guest's memory, after dropping its
# caches and compacting again, and after proactive reclaim of the root cgroup (memory.reclaim).
# Holds the measuring lock for the boot.
set -u
R="$(cd "$(dirname "$0")/.." && pwd)"
export B=/tmp/sb1
. "$R/scripts/vm.sh"; . "$R/scripts/lock.sh"
HELPER="$B/helper-out2/bin/bench-helper"
O="$1"; mkdir -p "$O"; exec > >(tee "$O/mem-gap.txt") 2>&1
trap 'lock_drop' EXIT
n=gap; v="$B/vm/$n"; rm -rf "$v"; mkdir -p "$v"; cp -c "$B/vm/base/disk.raw" "$v/disk.raw"
lock_take "memory gap"
vm_boot "$n" --balloon replace --sync full --relieve-malloc
echo "boot to SSH: $(vm_wait "$n" 180) s"; grep -E 'relief' "$v/helper.log"
P="$(vm_pid "$n")"
state() { # LABEL
  echo; echo "== $1 (load $(loadavg))"
  echo "mac: $(python3 -I "$R/scripts/mem.py" "$P")"
  vmmap -summary "$P" 2>/dev/null | grep -E '^(MALLOC_LARGE|VM_ALLOCATE|MALLOC_SMALL|Stack|page table)' | awk '{print "  " $1, $2, $3, "resident", $4, "dirty", $5}'
  vm_ssh "$n" 'echo "guest: $(bin/guest-mem.sh meminfo)"; echo "buddyinfo order:  0..10 (4 KiB..4 MiB), free blocks"; grep -E "Normal|DMA" /proc/buddyinfo' < /dev/null
  vm_ssh "$n" 'awk "/^Node/ {for (i = 5; i <= NF; i++) { o = i - 5; t += \$i * 2^o * 4; if (o >= 9) big += \$i * 2^o * 4 } } END {printf \"free in blocks of 2 MiB or more: %d MiB of %d MiB free\\n\", big/1024, t/1024}" /proc/buddyinfo' < /dev/null
}
sleep 60
state "idle 60 s"
vm_ssh "$n" 'echo 1 | sudo tee /proc/sys/vm/compact_memory > /dev/null' < /dev/null; sleep 20
state "20 s after compact_memory"
vm_ssh "$n" 'sync; echo 3 | sudo tee /proc/sys/vm/drop_caches > /dev/null; echo 1 | sudo tee /proc/sys/vm/compact_memory > /dev/null' < /dev/null; sleep 20
state "20 s after drop_caches and compact_memory"
vm_ssh "$n" 'bin/guest-bench.sh build > /dev/null; bin/guest-bench.sh npmci > /dev/null' < /dev/null; sleep 30
state "30 s after Git make -j8 and npm ci"
vm_ssh "$n" 'echo 3G | sudo tee /sys/fs/cgroup/memory.reclaim > /dev/null 2>&1; echo "memory.reclaim exit $?"; echo 1 | sudo tee /proc/sys/vm/compact_memory > /dev/null' < /dev/null; sleep 20
state "20 s after memory.reclaim 3G and compact_memory"
echo; echo "stop: $(vm_down "$n" 60)"
lock_drop
rm -rf "$v"
