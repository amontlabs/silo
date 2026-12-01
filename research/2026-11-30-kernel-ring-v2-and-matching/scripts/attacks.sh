#!/bin/bash
# attacks.sh OUT KERNEL...: boots each kernel with its report rings and the boundary relay, runs
# guest-attacks.sh as root, and then looks in the drained rings for every probe the attacks left
# (check-attacks.py). Not timed: no lock.
set -euo pipefail
export B=/tmp/silo-r3-kernel R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
O="$1"; shift
mkdir -p "$O"
for k in "$@"; do
  n="at"; v="$B/vm/$n"
  vm_clone "$n"
  vm_net "$n"
  vm_boot "$n" "$k" --relay 1
  t="$(vm_wait "$n" 300)" || { echo "$k: no ssh"; tail -20 "$v/out/console.log"; exit 1; }
  echo "== $k: ssh after $t s"
  vm_ssh "$n" 'mkdir -p atk && cat > atk/bpf-attacks.c' < "$R/scripts/bpf-attacks.c"
  vm_ssh "$n" 'cat > atk/guest-attacks.sh' < "$R/scripts/guest-attacks.sh"
  vm_ssh "$n" 'sudo bash atk/guest-attacks.sh atk' < /dev/null > "$O/$k.txt" 2>&1 || true
  vm_ssh "$n" 'sudo dmesg | grep -i -E "silo|bpf|lockdown|warn|bug|oops" | tail -20' < /dev/null > "$O/$k-dmesg.txt" 2>&1 || true
  sleep 2
  vm_ctl "$n" ring > "$O/$k-ring.json"
  vm_stop "$n" > /dev/null
  python3 -I "$R/scripts/check-attacks.py" "$v/out" "$O/$k.txt" | tee "$O/$k-check.txt"
  rm -rf "$v"
done
