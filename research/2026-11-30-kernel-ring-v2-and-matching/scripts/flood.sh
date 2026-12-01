#!/bin/bash
# flood.sh OUT [KERNEL]: the two rings under a file flood, under the measurement lock. 8 processes
# create a file in tmpfs, write a byte, close and remove it, as fast as they can (the kernel
# benchmark's flood.c), while a loop starts /bin/true with numbered arguments.
#   phase drain: 10 s with the host draining both rings every millisecond
#   phase stop:  the host stops draining the file ring; 5 s of the same; then it drains again
# Before and after each phase, both rings' counters (OUT/flood-*.json); then every exec of the
# loop is looked for in the process ring by its arguments (check-flood.py).
set -u
export B=/tmp/silo-r3-kernel R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
O="$1"; K="${2:-v2-slim}"; n=fl; v="$B/vm/$n"
mkdir -p "$O"
vm_clone "$n"; vm_net "$n"; vm_boot "$n" "$K"
vm_wait "$n" 300 > /dev/null || { echo "no boot"; exit 1; }
vm_ssh "$n" 'cat > /tmp/flood.c && gcc -O2 -o /tmp/flood /tmp/flood.c && mkdir -p /dev/shm/fl' < "$R/../2026-11-30-silo-kernel-benchmark/scripts/flood.c"
spawn() { # TAG COUNT: /bin/true TAG-i, COUNT times, then print how long it took
  vm_ssh "$n" "t0=\$(date +%s.%N); for i in \$(seq $2); do /bin/true $1-\$i x y z; done; echo spawn $1 $2 \$(echo \"\$(date +%s.%N) - \$t0\" | bc)" < /dev/null
}
lock_take
for phase in drain stop; do
  secs=10; [ $phase = stop ] && secs=5
  vm_ctl "$n" ring > "$O/flood-$phase-before.json"
  [ $phase = stop ] && vm_ctl "$n" ring-stop 1 > /dev/null
  spawn "$phase" 2000 > "$O/spawn-$phase.txt" &
  sp=$!
  l0=$(sysctl -n vm.loadavg | awk '{print $2}')
  vm_ssh "$n" "/tmp/flood /dev/shm/fl 8 $secs" < /dev/null | tee "$O/flood-$phase.txt"
  wait $sp
  vm_ctl "$n" ring > "$O/flood-$phase-during.json"
  [ $phase = stop ] && vm_ctl "$n" ring-go 1 > /dev/null
  sleep 2
  # A file record after the flood, which carries the count of the records dropped before it.
  vm_ssh "$n" "/bin/true after-flood; touch /home/silo/after-$phase" < /dev/null
  sleep 1
  vm_ctl "$n" ring > "$O/flood-$phase-after.json"
  echo "load $l0" >> "$O/flood-$phase.txt"
  cat "$O/spawn-$phase.txt"
done
lock_drop
vm_ssh "$n" 'sudo dmesg | grep -i -E "silo|bug|warn|stall|lockup" | tail -5' < /dev/null > "$O/dmesg.txt"
vm_stop "$n" > /dev/null
python3 -I "$R/scripts/check-flood.py" "$v/out" "$O" | tee "$O/check.txt"
[ -n "${KEEP:-}" ] || rm -rf "$v"
