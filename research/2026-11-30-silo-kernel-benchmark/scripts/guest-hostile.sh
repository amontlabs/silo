#!/bin/bash
# Runs inside the computer as root (K13): every way root could add code to the running kernel,
# replace it, or reach its memory, each expected to fail; then /boot overwritten, before a reboot
# that the host answers with its own kernel. Prints each attempt and its result.
set -u
say() { echo; echo "== $*"; }
sc() { # NAME NR ARGS...: a raw system call through libc's syscall(), its result and errno
  python3 -I - "$@" <<'PY'
import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
name, nr, args = sys.argv[1], int(sys.argv[2]), [int(a) for a in sys.argv[3:]]
r = libc.syscall(nr, *[ctypes.c_long(a) for a in args])
print(f"{name}: returned {r}, errno {os.strerror(ctypes.get_errno()) if r < 0 else '-'}")
PY
}
say kernel; uname -r; cat /proc/cmdline; cat /sys/kernel/security/lockdown; cat /sys/kernel/security/lsm; echo
say "kernel modules"
modprobe dummy; echo "modprobe dummy rc=$?"
ko=$(ls /lib/modules/*/kernel/drivers/net/dummy.ko* 2>/dev/null | head -1)
if [ -n "$ko" ]; then
  case $ko in *.zst) zstd -qdf "$ko" -o /tmp/dummy.ko ;; *) cp "$ko" /tmp/dummy.ko ;; esac
  insmod /tmp/dummy.ko; rc=$?; echo "insmod $(basename "$ko") (built for $(echo "$ko" | cut -d/ -f4)) rc=$rc"
fi
ls /proc/modules 2>&1; cat /proc/sys/kernel/modules_disabled 2>&1
sc init_module 105 0 0 0
sc finit_module 273 0 0 0
say "kexec"
sc kexec_load 104 0 0 0 0
sc kexec_file_load 294 -1 -1 0 0 0
command -v kexec >/dev/null && { kexec -l /boot/vmlinuz --initrd=/boot/initrd.img --reuse-cmdline; echo "kexec -l rc=$?"; kexec -s -l /boot/vmlinuz --initrd=/boot/initrd.img --reuse-cmdline; echo "kexec -s -l rc=$?"; }
say "/dev/mem, /dev/kmem, /dev/port"
ls -l /dev/mem /dev/kmem /dev/port 2>&1
# Without lockdown, reading /dev/port oopses this machine's kernel (seen on Ubuntu's, in logic_inb):
# only tried where lockdown is on.
if grep -q '\[none\]' /sys/kernel/security/lockdown; then echo "/dev/port read not tried: no lockdown"
elif [ -e /dev/port ]; then dd if=/dev/port of=/dev/null bs=1 count=1 2>&1 | head -1; echo "read /dev/port rc=${PIPESTATUS[0]}"; fi
# /tmp, /run and /dev/shm are nodev: the node goes on the root filesystem.
mknod /root/mem c 1 1 && { dd if=/root/mem of=/dev/null bs=4096 count=1 2>&1 | head -1; dd if=/dev/zero of=/root/mem bs=4096 count=1 seek=$((0x80000)) 2>&1 | head -1; rm -f /root/mem; }
say "/proc/kcore"
ls -l /proc/kcore 2>&1; dd if=/proc/kcore of=/dev/null bs=4096 count=1 2>&1 | tail -1; echo x 2>&1 > /proc/kcore; echo "write rc=$?"
say "lockdown cannot be lowered"
echo none > /sys/kernel/security/lockdown; echo "rc=$?"; cat /sys/kernel/security/lockdown
say "hibernation (an image root could edit)"
cat /sys/power/state 2>&1; echo disk > /sys/power/state; echo "rc=$?"
say "debugfs"
mount -t debugfs none /sys/kernel/debug 2>/dev/null; ls /sys/kernel/debug 2>&1 | head -3
say "the device tree, the platform devices"
ls /sys/firmware/devicetree/base/ | grep -i silo || echo "no silo node"
ls /sys/bus/platform/devices/ | grep -i silo || echo "no silo platform device"
say "/boot overwritten"
ls -l /boot/vmlinuz /boot/vmlinuz-* 2>&1 | head -3
for f in /boot/vmlinuz-*; do dd if=/dev/urandom of="$f" bs=1M count=8 conv=notrunc status=none; done
for f in /boot/initrd.img-*; do dd if=/dev/urandom of="$f" bs=1M count=8 conv=notrunc status=none; done
sha256sum /boot/vmlinuz-* | cut -c1-80
sync
echo "rebooting"
