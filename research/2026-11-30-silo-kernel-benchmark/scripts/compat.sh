#!/bin/bash
# compat.sh OUT ARM...: one fresh boot per arm, guest-compat.sh in it, OUT/compat-ARM.txt.
set -u
export B=/tmp/sb3 R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
O="$1"; shift; mkdir -p "$O"
for arm in "$@"; do
  n="c-$arm"; vm_clone "$n"; vm_net "$n"; vm_boot "$n" "$arm"
  vm_wait "$n" 120 > /dev/null || { echo "$arm: no boot"; continue; }
  vm_ssh "$n" 'bash -s' < "$R/scripts/guest-compat.sh" > "$O/compat-$arm.txt" 2>&1
  vm_ssh "$n" 'sudo dmesg' < /dev/null > "$O/dmesg-$arm.txt" 2>&1
  vm_stop "$n"; rm -rf "$B/vm/$n"
  echo "$arm: $(grep -A1 '^== systemd' "$O/compat-$arm.txt" | tail -1)"
done
