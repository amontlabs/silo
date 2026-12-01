#!/bin/bash
# compat.sh OUT KERNEL...: one fresh boot per kernel, the kernel benchmark's guest-compat.sh in it
# (systemd's state, cgroups, Docker's check-config.sh, a build with the network, a container on
# the bridge with a published port and a way out through NAT, its systemd scope), the kernel log,
# and the rings' counters. Not timed: no lock.
set -u
export B=/tmp/silo-r3-kernel R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
O="$1"; shift; mkdir -p "$O"
for k in "$@"; do
  n="c-$k"; vm_clone "$n"; vm_net "$n"; vm_boot "$n" "$k"
  vm_wait "$n" 300 > /dev/null || { echo "$k: no boot"; continue; }
  vm_ssh "$n" 'bash -s' < "$R/../2026-11-30-silo-kernel-benchmark/scripts/guest-compat.sh" > "$O/compat-$k.txt" 2>&1
  vm_ssh "$n" 'sudo dmesg' < /dev/null > "$O/dmesg-$k.txt" 2>&1
  vm_ctl "$n" ring > "$O/ring-$k.json" 2>/dev/null
  vm_stop "$n"; rm -rf "$B/vm/$n"
  echo "$k: $(grep -A1 '^== systemd' "$O/compat-$k.txt" | tail -1); failed units: $(sed -n '/^== systemd/,/^Startup/p' "$O/compat-$k.txt" | grep -c 'failed')"
done
