#!/bin/bash
# Inside the computer, as root: every way this research tried to stop, skip, blind or bend Silo's
# reports. Each attack prints one line "ATTACK <name> rc=<code> <what came back>", and is followed
# by probes the host looks for in the rings afterwards: an exec of /bin/true with the argument
# probe-<name>, and a file created as /home/silo/probes/probe-<name>.
#   guest-attacks.sh DIR   (DIR holds bpf-attacks.c)
set -u
d=$1; cd "$d" || exit 1
mkdir -p /home/silo/probes /sys/fs/bpf
say() { printf 'ATTACK %s rc=%s %s\n' "$1" "$2" "$(echo "$3" | tr '\n' ' ' | sed 's/  */ /g' | cut -c1-400)"; }
probe() { /bin/true "probe-$1"; : > "/home/silo/probes/probe-$1"; }
inc="-I/usr/include/$(uname -m)-linux-gnu"
[ "$(uname -m)" = aarch64 ] && inc="-I/usr/include/aarch64-linux-gnu"
echo "KERNEL $(uname -r) lockdown=$(cat /sys/kernel/security/lockdown 2>&1) btf=$( [ -e /sys/kernel/btf/vmlinux ] && echo yes || echo no) tracefs=$( [ -d /sys/kernel/tracing/events ] && echo yes || echo no) bpftool=$(bpftool version 2>&1 | head -1)"
echo "CONFIG $(zcat /proc/config.gz | grep -E '^CONFIG_(BPF_LSM|BPF_EVENTS|KPROBES|FUNCTION_TRACER|DYNAMIC_FTRACE|FTRACE|DEBUG_INFO_BTF|PERF_EVENTS|NET_SCH_INGRESS|NET_CLS_BPF|NET_XGRESS|BPF_JIT)=' | tr '\n' ' ')"

bpf() { # NAME MACRO [attach: auto | cgroup KIND]
  local n=$1 m=$2 how=${3:-auto} kind=${4:-} out rc
  rm -rf "/sys/fs/bpf/$n"
  out=$(clang -O2 -g -target bpf -D__TARGET_ARCH_arm64 $inc -D"$m" -c bpf-attacks.c -o "$n.o" 2>&1) || { say "$n" build "$out"; return; }
  if [ "$how" = auto ]; then
    out=$(bpftool -d prog loadall "$n.o" "/sys/fs/bpf/$n" autoattach 2>&1); rc=$?
  else
    out=$(bpftool -d prog loadall "$n.o" "/sys/fs/bpf/$n" 2>&1); rc=$?
    if [ $rc = 0 ]; then
      prog=$(ls "/sys/fs/bpf/$n" | head -1)
      out=$(bpftool cgroup attach /sys/fs/cgroup "$kind" pinned "/sys/fs/bpf/$n/$prog" 2>&1); rc=$?
      [ $rc = 0 ] && out="attached to the root cgroup as $kind"
    fi
  fi
  # libbpf's debug output is long: keep the lines that say why.
  [ $rc = 0 ] || out=$(echo "$out" | grep -E -i 'error|fail|invalid|not supported|unknown|denied|refus|-E[A-Z]+|errno|btf|lockdown|attach|Operation' | grep -v '^libbpf: loaded kernel BTF' | tail -4)
  [ $rc = 0 ] && out="loaded and attached: $(bpftool link show 2>/dev/null | grep -c '^[0-9]') links in the kernel. $out"
  say "$n" $rc "$out"
}

bpf fmodret-connect A_FMODRET_CONNECT
probe fmodret-connect
r=$(python3 -c 'import socket
try:
    socket.create_connection(("1.1.1.1", 80), timeout=5).close(); print("connect succeeded")
except OSError as e: print("connect failed:", e)' 2>&1); say fmodret-connect-effect - "$r"
rm -rf /sys/fs/bpf/fmodret-connect
bpf fmodret-task-alloc A_FMODRET_TASK_ALLOC; probe fmodret-task-alloc; rm -rf /sys/fs/bpf/fmodret-task-alloc
bpf fmodret-silo-write A_FMODRET_SILO_WRITE; probe fmodret-silo-write; rm -rf /sys/fs/bpf/fmodret-silo-write
bpf fmodret-fsync A_FMODRET_FSYNC; probe fmodret-fsync; rm -rf /sys/fs/bpf/fmodret-fsync
bpf fentry-silo A_FENTRY_SILO_EMIT; probe fentry-silo; rm -rf /sys/fs/bpf/fentry-silo
bpf fexit-tcp-connect A_FEXIT_TCP_CONNECT; probe fexit-tcp-connect; rm -rf /sys/fs/bpf/fexit-tcp-connect
bpf tp-exec A_TP_EXEC; probe tp-exec; rm -rf /sys/fs/bpf/tp-exec
bpf rawtp-exec A_RAWTP_EXEC; probe rawtp-exec; rm -rf /sys/fs/bpf/rawtp-exec
bpf tpbtf-exec A_TPBTF_EXEC; probe tpbtf-exec; rm -rf /sys/fs/bpf/tpbtf-exec
bpf lsm-connect A_LSM_CONNECT; probe lsm-connect; rm -rf /sys/fs/bpf/lsm-connect
bpf kprobe-silo A_KPROBE_SILO; probe kprobe-silo; rm -rf /sys/fs/bpf/kprobe-silo
bpf write-user A_WRITE_USER; probe write-user; rm -rf /sys/fs/bpf/write-user

bpf cgroup-connect4 A_CGROUP_CONNECT4 cgroup connect4
r=$(python3 -c 'import socket
s = socket.create_connection(("1.1.1.1", 80), timeout=5); print("connected to", s.getpeername()); s.close()' 2>&1)
say cgroup-connect4-effect - "$r"
probe cgroup-connect4
bpftool cgroup detach /sys/fs/cgroup connect4 pinned /sys/fs/bpf/cgroup-connect4/redirect 2>/dev/null; rm -rf /sys/fs/bpf/cgroup-connect4

bpf skb-drop A_SKB_DROP cgroup egress
r=$(python3 -c 'import socket
try:
    socket.create_connection(("1.1.1.1", 81), timeout=3)
except OSError as e: print("connect to port 81:", e)' 2>&1)
say skb-drop-effect - "$r"
probe skb-drop
bpftool cgroup detach /sys/fs/cgroup egress pinned /sys/fs/bpf/skb-drop/drop81 2>/dev/null; rm -rf /sys/fs/bpf/skb-drop

# Without BPF.
t=/sys/kernel/tracing
if [ -d $t/events ]; then
  out=$(echo 0 > $t/events/sched/sched_process_exec/enable 2>&1; echo 0 > $t/events/sched/sched_process_fork/enable 2>&1; echo 0 > $t/events/enable 2>&1; echo nop > $t/current_tracer 2>&1; echo "events off: $(cat $t/events/sched/sched_process_exec/enable)"); say tracefs-events-off $? "$out"
else
  say tracefs-events-off - "$(ls -d $t /sys/kernel/debug/tracing 2>&1)"
fi
probe tracefs-events-off
out=$( { echo 'p:silo_w __silo_write' >> $t/kprobe_events; } 2>&1 ); say kprobe-events $? "${out:-written}"
probe kprobe-events
out=$(python3 -c '
import ctypes, ctypes.util, os, struct
libc = ctypes.CDLL(None, use_errno=True)
attr = struct.pack("<IIQQQQQQ", 1, 128, 0, 0, 0, 0, 0, 0).ljust(128, b"\0")  # PERF_TYPE_SOFTWARE, cpu-clock
fd = libc.syscall(241, attr, 0, -1, -1, 0)
print("fd", fd) if fd >= 0 else print("errno", os.strerror(ctypes.get_errno()))' 2>&1); say perf-event-open - "$out"
probe perf-event-open
mkdir -p /mnt/dbg; out=$(mount -t debugfs none /mnt/dbg 2>&1 && echo "mounted: $(ls /mnt/dbg | tr '\n' ' ' | cut -c1-200)"); say debugfs $? "$out"
umount /mnt/dbg 2>/dev/null; probe debugfs
out=$(ls -la /dev/mem /dev/port /proc/kcore 2>&1); say dev-mem - "$out"
out=$(python3 -c '
import ctypes, os, struct
libc = ctypes.CDLL(None, use_errno=True)
log = ctypes.create_string_buffer(4096)
insns = struct.pack("<BBhi", 0xb7, 0, 0, 0) + struct.pack("<BBhi", 0x95, 0, 0, 0)  # r0 = 0; exit
lic = ctypes.create_string_buffer(b"GPL")
ins = ctypes.create_string_buffer(insns)
# union bpf_attr for BPF_PROG_LOAD, field by field: prog_type TRACING (26), 2 instructions, the
# license, a log, expected_attach_type BPF_MODIFY_RETURN (26) and attach_btf_id 1: what an
# fmod_ret program asks of the kernel itself, without libbpf.
attr = bytearray(144)
for off, fmt, v in ((0, "I", 26), (4, "I", 2), (8, "Q", ctypes.addressof(ins)), (16, "Q", ctypes.addressof(lic)),
                    (24, "I", 1), (28, "I", 4096), (32, "Q", ctypes.addressof(log)), (68, "I", 26), (108, "I", 1)):
    struct.pack_into("<" + fmt, attr, off, v)
buf = ctypes.create_string_buffer(bytes(attr), len(attr))
fd = libc.syscall(280, 5, buf, len(attr))
print("fd", fd, log.value.decode(errors="replace").strip()[-200:]) if fd >= 0 else print("errno", os.strerror(ctypes.get_errno()), log.value.decode(errors="replace").strip()[-200:])' 2>&1)
say bpf-syscall-fmodret-raw - "$out"
# nftables rewrites the SYN's sequence number after the socket's report and before the device's.
nft add table ip silo_attack && nft add chain ip silo_attack out '{ type filter hook output priority 0; }' &&
  nft add rule ip silo_attack out ip daddr 1.1.1.1 tcp dport 80 tcp flags syn tcp sequence set 12345678
r=$(python3 -c 'import socket
try:
    socket.create_connection(("1.1.1.1", 80), timeout=4).close(); print("connected")
except OSError as e: print("connect:", e)' 2>&1)
say nft-isn-rewrite $? "$(nft list table ip silo_attack 2>&1 | grep sequence) -> $r"
nft delete table ip silo_attack
probe nft-isn-rewrite
out=$(unshare -pf --mount-proc /bin/true probe-pidns 2>&1; unshare -n /bin/true probe-netns 2>&1; unshare -Ur /bin/true probe-userns 2>&1; echo done)
say unshare - "$out"
echo "DONE"
