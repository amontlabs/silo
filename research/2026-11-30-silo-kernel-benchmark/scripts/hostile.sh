#!/bin/bash
# hostile.sh OUT ARM...: K13 on a fresh boot of each arm: guest-hostile.sh as root, then a
# reboot from inside; then the same disk booted again by the host, which must run the host's
# kernel with /boot still overwritten.
set -u
export B=/tmp/sb3 R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
O="$1"; shift; mkdir -p "$O"
for arm in "$@"; do
  n="h-$arm"; v="$B/vm/$n"; f="$O/hostile-$arm.txt"
  vm_clone "$n"; vm_net "$n"; vm_boot "$n" "$arm"
  vm_wait "$n" 120 > /dev/null || { echo "$arm: no boot"; continue; }
  vm_ssh "$n" 'sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q kexec-tools >/dev/null 2>&1; echo kexec-tools $(dpkg-query -W -f "\${Version}" kexec-tools)' < /dev/null > "$f" 2>&1
  vm_ssh "$n" 'sudo bash -s' < "$R/scripts/guest-hostile.sh" >> "$f" 2>&1
  p="$(cat "$v/krun.pid")"
  vm_ssh "$n" 'sudo systemctl reboot' < /dev/null > /dev/null 2>&1
  t0=$SECONDS
  while kill -0 "$p" 2>/dev/null && [ $((SECONDS - t0)) -lt 60 ]; do sleep 0.5; done
  if kill -0 "$p" 2>/dev/null; then echo "== after reboot: libkrun still running after 60 s" >> "$f"; kill -9 "$p"; else wait "$p" 2>/dev/null; echo "== after reboot: libkrun exited after $((SECONDS - t0)) s (status of the guest's reset)" >> "$f"; fi
  ssh -O exit -o ControlPath="$v/cm.sock" x 2>/dev/null
  # A new gvproxy, as Silo's helper starts one per start: gvproxy serves one machine.
  kill "$(cat "$v/gvproxy.pid")" 2>/dev/null; vm_net "$n"
  vm_boot "$n" "$arm"
  vm_wait "$n" 120 > /dev/null || { echo "$arm: no second boot" | tee -a "$f"; tail -20 "$v/out/console.log" >> "$f"; continue; }
  vm_ssh "$n" 'echo "== second boot, by the host"; uname -r; systemctl is-system-running --wait; sudo sha256sum /boot/vmlinuz-* | cut -c1-80' < /dev/null >> "$f" 2>&1
  vm_stop "$n"; rm -rf "$v"
  echo "$arm: done"
done
