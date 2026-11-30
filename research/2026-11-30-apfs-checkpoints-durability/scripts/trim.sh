#!/bin/bash
# Part 2: does a discard inside the computer give the space back to the Mac? A computer on stock
# libkrun (arm off) writes 4 GiB of random data, deletes it and runs fstrim; then the same with the
# filesystem mounted `discard` (online discard at each journal commit, no fstrim); then 1 GiB while
# an APFS clone of disk.raw (a checkpoint) shares it. The image's space is what stat reports
# (st_blocks * 512). Then a computer on the delta arm: what fstrim costs while a delta checkpoint
# is open and has to keep the deleted file's blocks. Timed parts hold the measuring lock.
# Out: raw/trim/trim.jsonl
set -uo pipefail
. "$(dirname "$0")/lib.sh"
PARTS="${PARTS:-off delta}"
OUT="$R/raw/trim"; mkdir -p "$OUT"; J="$OUT/trim.jsonl"; [[ " $PARTS " == *" off "* ]] && : > "$J"
LOCKLOG="$OUT/lock.log"
V=trim; D="$B/vm/$V"; DD="$B/vm/trim-delta"
cleanup() { lock_release; vm_stop "$V" > /dev/null 2>&1; rm -rf "$DD" "$D/ck.raw"; }
trap cleanup EXIT
trap 'exit 130' INT TERM
mkdir -p "$D" "$DD"
rm -f "$D/disk.raw"; cp -c "$B/vm/base/disk.raw" "$D/disk.raw"
g() { vm_ssh "$V" "$@"; }
note() { # STEP JSON-FIELDS...
  python3 -c 'import json,sys; d={"step":sys.argv[1]}; [d.update({k:(json.loads(v) if v[:1] in "{[0123456789-" else v)}) for k,v in (a.split("=",1) for a in sys.argv[2:])]; print(json.dumps(d))' "$@" >> "$J"
  tail -1 "$J"
}
gtime() { g "s=\$(date +%s.%N); $1 > /tmp/o 2>&1; rc=\$?; e=\$(date +%s.%N); python3 -c \"print('%.3f' % (\$e - \$s))\"; tail -1 /tmp/o; exit \$rc"; }

boot() {
  VM_CPUS=4 VM_MEM=4096 vm_boot "$V" "$1"
  vm_wait "$V" 180 > /dev/null || { echo "no boot"; exit 1; }
}

if [[ " $PARTS " == *" off "* ]]; then
boot off
note guest "mount=$(g "grep ' / ' /proc/mounts")" "discard_granularity=$(g cat /sys/block/vda/queue/discard_granularity)" \
  "discard_max_bytes=$(g cat /sys/block/vda/queue/discard_max_bytes)" "write_zeroes_max_bytes=$(g cat /sys/block/vda/queue/write_zeroes_max_bytes)"
# Everything freed since the image was made is trimmed once, so later fstrims see only new frees.
g 'sudo fstrim / ; sync'
lock_acquire "trim off arm"
a0=$(alloc_bytes "$D/disk.raw")
t=$(gtime 'dd if=/dev/urandom of=big bs=1M count=4096 conv=fsync status=none; sync')
a1=$(alloc_bytes "$D/disk.raw")
note write-4g "seconds=$(echo "$t" | head -1)" "alloc_before=$a0" "alloc_after=$a1"
g 'sudo mount -o remount,nodiscard / && rm big && sync && sleep 7 && sync'
a2=$(alloc_bytes "$D/disk.raw")
note rm-nodiscard "alloc=$a2" "freed_mib=$(( (a1 - a2) / 1048576 ))"
t=$(gtime 'sudo fstrim -v /')
sleep 1; a3=$(alloc_bytes "$D/disk.raw")
note fstrim "seconds=$(echo "$t" | head -1)" "guest_says=$(echo "$t" | tail -1)" "alloc=$a3" "freed_mib=$(( (a2 - a3) / 1048576 ))"
g 'sudo mount -o remount,discard /'
t=$(gtime 'dd if=/dev/urandom of=big bs=1M count=4096 conv=fsync status=none; sync')
a4=$(alloc_bytes "$D/disk.raw")
note write-4g-again "seconds=$(echo "$t" | head -1)" "alloc=$a4"
t=$(gtime 'rm big; sync; sleep 7; sync')
a5=$(alloc_bytes "$D/disk.raw")
note rm-online-discard "seconds_incl_7s_wait=$(echo "$t" | head -1)" "alloc=$a5" "freed_mib=$(( (a4 - a5) / 1048576 ))"
# While a clone of disk.raw shares its blocks: the image's own count falls, the volume keeps them.
g 'sudo mount -o remount,nodiscard /; dd if=/dev/urandom of=big bs=1M count=1024 conv=fsync status=none; sync'
c="$(vm_ctl "$V" clone "$D/ck.raw")"
b0=$(alloc_bytes "$D/disk.raw"); v0=$(df -k "$D" | awk 'NR==2{print $4}')
t=$(gtime 'rm big; sync; sudo fstrim -v /')
sleep 1; b1=$(alloc_bytes "$D/disk.raw"); v1=$(df -k "$D" | awk 'NR==2{print $4}')
note fstrim-with-clone "clone=$c" "seconds=$(echo "$t" | head -1)" "guest_says=$(echo "$t" | tail -1)" "image_freed_mib=$(( (b0 - b1) / 1048576 ))" \
  "volume_free_change_mib=$(( (v1 - v0) / 1024 ))" "clone_alloc=$(alloc_bytes "$D/ck.raw")"
rm -f "$D/ck.raw"
g 'sudo mount -o remount,discard /'
lock_release
vm_stop "$V"
fi

# The delta arm: a deleted file the open checkpoint holds must be kept when fstrim discards it.
boot delta
g 'sudo fstrim / ; sync'
lock_acquire "trim delta arm"
for keep in no yes; do
  g 'sudo mount -o remount,nodiscard /; dd if=/dev/urandom of=big bs=1M count=1024 conv=fsync status=none; sync'
  # keep=yes: a checkpoint's moment after the file is written, so the checkpoint holds it
  [ "$keep" = yes ] && vm_ctl "$V" ckpt "$DD" "d-$keep" > /dev/null
  s0="$(vm_ctl "$V" stats)"
  t=$(gtime 'rm big; sync; sudo fstrim -v /')
  s1="$(vm_ctl "$V" stats)"
  note "delta-fstrim-checkpoint-holds-file-$keep" "seconds=$(echo "$t" | head -1)" "guest_says=$(echo "$t" | tail -1)" "stats_before=$s0" "stats_after=$s1"
done
lock_release
vm_stop "$V"
ls -l "$DD" >> "$OUT/delta-files.txt"
