#!/bin/bash
# flood.sh OUT: the ring under a flood (`processes-from-inside-linux`'s multi-threaded tmpfs ring
# flood). On the lsm arm: 8 processes create, write and remove files in tmpfs for 10 s with the
# host draining every millisecond, an SSH round trip timed during it; then the same for 3 s with
# the host not draining at all, so the ring fills, and draining again. On the base arm: the same
# 10 s flood, for the rate without reports. Under the measurement lock.
set -u
export B=/tmp/sb3 R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
O="$1"; mkdir -p "$O"
lock_take
for arm in base lsm; do
  n="f-$arm"; v="$B/vm/$n"; f="$O/flood-$arm.txt"
  vm_clone "$n"; vm_boot "$n" "$arm"
  vm_wait "$n" 120 > /dev/null || { echo "$arm: no boot"; continue; }
  vm_ssh "$n" 'cat > /tmp/flood.c && gcc -O2 -o /tmp/flood /tmp/flood.c && mkdir -p /dev/shm/fl /home/silo/fl' < "$R/scripts/flood.c"
  sleep 10
  {
    echo "== $arm, load $(sysctl -n vm.loadavg)"
    for fs in /dev/shm/fl /home/silo/fl; do
      s0="$(vm_ctl "$n" ring)"; [ "$arm" = lsm ] && vm_ctl "$n" ring-reset > /dev/null
      vm_ssh "$n" "/tmp/flood $fs 8 10" < /dev/null > "$v/flood.out" &
      fp=$!
      sleep 5; t0=$(python3 -c 'import time; print(time.time())')
      vm_ssh "$n" true < /dev/null; t1=$(python3 -c 'import time; print(time.time())')
      wait "$fp"
      sleep 1
      echo "flood 8 x 10 s in $fs: $(cat "$v/flood.out"); ssh round trip during it $(python3 -c "print('%.3f s' % ($t1 - $t0))")"
      [ "$arm" = lsm ] && python3 -I -c 'import json,sys
a, b = json.loads(sys.argv[1]), json.loads(sys.argv[2])
d = {k: b[k] - a[k] for k in ("records", "gaps", "dropped", "waits", "drain_cpu_ns")}
d["host_max_fill"] = b["host_max_fill"]; d["guest_max_fill"] = b["header"]["guest_max_fill"]
d["drops_total"] = b["header"]["drops_total"] - a["header"]["drops_total"]
print("  ring over the run:", json.dumps(d))' "$s0" "$(vm_ctl "$n" ring)"
    done
    if [ "$arm" = lsm ]; then
      echo "-- the host stops draining for 3 s of flood"
      s0="$(vm_ctl "$n" ring)"
      vm_ctl "$n" ring-stop > /dev/null
      vm_ssh "$n" "/tmp/flood /dev/shm/fl 8 3" < /dev/null
      vm_ctl "$n" ring-go > /dev/null
      sleep 2
      vm_ssh "$n" "true" < /dev/null
      sleep 1
      python3 -I -c 'import json,sys
a, b = json.loads(sys.argv[1]), json.loads(sys.argv[2])
print("  records drained after:", b["records"] - a["records"], "gaps:", b["gaps"] - a["gaps"], "dropped (sum carried by records):", b["dropped"] - a["dropped"], "drops counted by the kernel:", b["header"]["drops_total"] - a["header"]["drops_total"], "full on producers:", b["header"]["full"] - a["header"]["full"])' "$s0" "$(vm_ctl "$n" ring)"
    fi
    echo "-- the kernel's log after the floods"
    vm_ssh "$n" 'sudo dmesg | grep -iE "lockup|stall|rcu|bug|warn|oops|panic|silo" | head -10; echo "dmesg lines: $(sudo dmesg | wc -l)"; uptime' < /dev/null
  } > "$f" 2>&1
  vm_stop "$n"
  [ "$arm" = lsm ] && python3 -I "$R/scripts/ring.py" summary "$v/out/ring.bin" >> "$f"
  rm -rf "$v"
  cat "$f"
done
lock_drop
