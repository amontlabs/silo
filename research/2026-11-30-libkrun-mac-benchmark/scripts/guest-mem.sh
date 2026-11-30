#!/bin/bash
# Memory workloads inside the computer, driven by memory.sh on the Mac.
#   guest-mem.sh touch GIB HOLD   allocate GIB GiB, write every page, print "held", sleep HOLD s, exit (frees it)
#   guest-mem.sh meminfo          one JSON line: MemTotal, MemFree, MemAvailable, Cached, AnonPages (KiB)
#   guest-mem.sh drop             sync, then drop the page cache, dentries and inodes
#   guest-mem.sh balloon          what the guest's balloon driver offers
set -uo pipefail
case "$1" in
  touch)
    python3 -c '
import mmap, sys, time
n = int(sys.argv[1]) << 30
m = mmap.mmap(-1, n)
for i in range(0, n, 4096):
    m[i] = 1
print("held", flush=True)
time.sleep(float(sys.argv[2]))
m.close()
' "$2" "$3" ;;
  meminfo)
    awk '/^(MemTotal|MemFree|MemAvailable|Cached|AnonPages):/ {gsub(":","",$1); v[$1]=$2}
      END {printf "{\"MemTotal\":%d,\"MemFree\":%d,\"MemAvailable\":%d,\"Cached\":%d,\"AnonPages\":%d}\n", v["MemTotal"], v["MemFree"], v["MemAvailable"], v["Cached"], v["AnonPages"]}' /proc/meminfo ;;
  drop)
    sync; echo 3 | sudo tee /proc/sys/vm/drop_caches > /dev/null ;;
  balloon)
    for d in /sys/bus/virtio/drivers/virtio_balloon/virtio*; do
      [ -e "$d" ] || continue
      echo "device $(basename "$d") features $(cat "$d/features")"
    done
    echo "page_reporting_order $(cat /sys/module/page_reporting/parameters/page_reporting_order 2>/dev/null || echo n/a)"
    lsmod | grep -E '^virtio_balloon' || echo "virtio_balloon built in or absent" ;;
  *) echo "unknown $1"; exit 2 ;;
esac
