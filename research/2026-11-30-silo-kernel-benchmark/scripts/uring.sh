#!/bin/bash
# uring.sh OUT: on the lsm arm, 64 writes of 4 KiB through io_uring, never write(2); the ring
# must report the file written by that process.
set -u
export B=/tmp/sb3 R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
O="$1"; mkdir -p "$O"; n=u-lsm; v="$B/vm/$n"
vm_clone "$n"; vm_net "$n"; vm_boot "$n" lsm
vm_wait "$n" 120 > /dev/null || { echo "no boot"; exit 1; }
vm_ssh "$n" 'sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q liburing-dev >/dev/null 2>&1; cat > /tmp/uring.c && gcc -O2 -o /tmp/uring /tmp/uring.c -luring && echo compiled' < "$R/scripts/uring.c"
vm_ssh "$n" 'sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q strace >/dev/null 2>&1; /tmp/uring /home/silo/uring.out 64; strace -f -e trace=write,pwrite64,pwritev,io_uring_enter /tmp/uring /home/silo/uring2.out 2 2>&1 | grep -E "^(write|pwrite64|pwritev)\(3|io_uring_enter" | sed "s/\".*\"/.../" | sort | uniq -c | tr "\n" ";"' < /dev/null > "$O/uring-run.txt"
sleep 1
vm_stop "$n"
python3 -I -c '
import json, sys
sys.path.insert(0, sys.argv[3])
from ring import records
lines = open(sys.argv[1]).read().split("\n")
run = json.loads(lines[0])
mine = [r for r in records(sys.argv[2]) if r["tgid"] == run["pid"] and r.get("ino") == run["ino"]]
print("io_uring run:", json.dumps(run))
print("system calls of a traced run with 2 writes (write, pwrite64, pwritev on fd 3; io_uring_enter):", lines[1] if len(lines) > 1 else "?")
print("records of that process naming the file:", [(r["kind"], r["tid"]) for r in mine])
' "$O/uring-run.txt" "$v/out/ring.bin" "$R/scripts" > "$O/uring.txt"
cat "$O/uring.txt"
rm -rf "$v"
