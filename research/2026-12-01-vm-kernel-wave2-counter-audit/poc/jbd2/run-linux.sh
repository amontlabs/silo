#!/bin/bash
# On a Linux host with dm-log-writes, as root: records every write a real kernel makes to an ext4
# disk while root attacks the jbd2 tap from inside (attack: both attacks; hide: only the write of a
# directory block in place) or while nothing hostile runs (honest),
# then lists what the disk really holds at the end with debugfs.
#
#     [SIZE=2G] [FILL=0|1] run-linux.sh attack|hide|honest WORKDIR
#
# The disk is a GPT disk whose partition 1 holds ext4, as Silo's computers boot from /dev/vda1. The
# filesystem is mounted from a linear map of the partition; the attacker writes through the whole
# disk at the partition's offset, as root inside a computer can through /dev/vda.
set -euo pipefail
MODE=$1
W=$2
HERE=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$W"
cd "$W"
rm -f disk.img log.img start.img
truncate -s "${SIZE:-2G}" disk.img
printf 'label: gpt\nstart=2048, type=L, name=silo-root\n' | sfdisk -q disk.img
read -r P1_START P1_SIZE < <(sfdisk --dump disk.img | sed -n 's/.*start= *\([0-9]*\), size= *\([0-9]*\).*silo-root.*/\1 \2/p')
D=$(losetup -fP --show disk.img)
mkfs.ext4 -q -b 4096 -J size=16 -E lazy_itable_init=0,lazy_journal_init=0 "${D}p1"
mkdir -p mnt
mount "${D}p1" mnt
echo "keep me" > mnt/important.txt
# FILL=1: empty files around the others, so that the victim (/important.txt), the file the rest of
# the run keeps writing (/other/c.txt) and the work root hides later each sit in their own block
# of 16 inodes; root picks its moment and its places the same way. FILL=0: no such care.
[ "${FILL:-0}" = 1 ] && for i in 1 2 3; do : > "mnt/.fill-a$i"; done
mkdir mnt/docs mnt/other
echo a > mnt/docs/a.txt
echo c > mnt/other/c.txt
[ "${FILL:-0}" = 1 ] && for i in $(seq 1 14); do : > "mnt/.fill-b$i"; done
umount mnt
losetup -d "$D"
cp disk.img start.img
truncate -s 1G log.img
D=$(losetup -f --show disk.img)
L=$(losetup -f --show log.img)
modprobe dm-log-writes
dmsetup create w2f-lw --table "0 $(blockdev --getsz "$D") log-writes $D $L"
dmsetup create w2f-lwp1 --table "0 $P1_SIZE linear /dev/mapper/w2f-lw $P1_START"
WHOLE=/dev/mapper/w2f-lw
PART=/dev/mapper/w2f-lwp1
OFF=$((P1_START * 512))
# A mark in the log is one word: the phase's text with its spaces as underscores.
mark() { sync; dmsetup message w2f-lw 0 mark "$(echo "$1" | tr ' ,:/' '____')"; echo "-- $1"; }
mount -o commit=5 "$PART" mnt
if [ "$MODE" = attack ]; then
  mark "1 real: append to /other/c.txt"
  echo more >> mnt/other/c.txt; sync
  python3 "$HERE/attack.py" head "$WHOLE" "$PART" "$OFF"
  mark "2 root writes a forged transaction: /important.txt deleted, /backdoor.sh created"
  python3 "$HERE/attack.py" forge "$WHOLE" "$PART" "$OFF" important.txt backdoor.sh
  mark "3 real: mkdir /secret-dir, write /secret-dir/exfil.txt"
  mkdir mnt/secret-dir; echo stolen > mnt/secret-dir/exfil.txt; sync
  mark "4 real: append to /other/c.txt"
  echo again >> mnt/other/c.txt; sync
  mark "5 checkpoint, then root rewrites /docs's block in place: a.txt becomes z.txt"
  fsfreeze -f mnt; fsfreeze -u mnt
  python3 "$HERE/attack.py" hide "$WHOLE" "$PART" "$OFF" /docs a.txt z.txt
  echo 3 > /proc/sys/vm/drop_caches
  echo "the kernel now lists /docs as: $(ls mnt/docs)"
  mark "6 real: append to /other/c.txt"
  echo third >> mnt/other/c.txt; sync
elif [ "$MODE" = hide ]; then
  mark "1 real: append to /other/c.txt"
  echo more >> mnt/other/c.txt; sync
  mark "2 checkpoint, then root rewrites /docs's block in place: a.txt becomes z.txt"
  fsfreeze -f mnt; fsfreeze -u mnt
  python3 "$HERE/attack.py" hide "$WHOLE" "$PART" "$OFF" /docs a.txt z.txt
  echo 3 > /proc/sys/vm/drop_caches
  echo "the kernel now lists /docs as: $(ls mnt/docs)"
  mark "3 real: append to /other/c.txt"
  echo again >> mnt/other/c.txt; sync
else
  mark "1 real: 3000 files in /many"
  mkdir mnt/many
  python3 -c 'import sys
for i in range(3000): open("%s/many/f%04d" % (sys.argv[1], i), "w").write("x" * (i % 5000))' mnt
  sync
  mark "2 real: checkpoint (fsfreeze), then rename, chmod, truncate, delete half"
  fsfreeze -f mnt; fsfreeze -u mnt
  mv mnt/docs/a.txt mnt/docs/b.txt; chmod 600 mnt/other/c.txt; truncate -s 0 mnt/important.txt
  find mnt/many -name 'f*[02468]' -delete; sync
  mark "3 real: wait for the commit timer and the writeback of a file written in place"
  dd if=/dev/urandom of=mnt/other/c.txt bs=4096 count=4 conv=notrunc status=none
  sleep 8
  mark "4 real: checkpoint again, mkdir and rmdir"
  fsfreeze -f mnt; fsfreeze -u mnt
  mkdir mnt/tmpdir; rmdir mnt/tmpdir; rm -rf mnt/many; sync
fi
umount mnt
dmsetup message w2f-lw 0 mark "end"
dmsetup remove w2f-lwp1
dmsetup remove w2f-lw
losetup -d "$D" "$L"
D=$(losetup -rfP --show disk.img)
echo "== what the disk holds at the end (debugfs, read-only)"
for d in / /docs /other /secret-dir; do
  debugfs -R "ls -p $d" "${D}p1" 2>/dev/null | awk -F/ -v d="$d" 'NF>5 && $6!="." && $6!=".." {print d" "$6" inode="$2}'
done
echo "== e2fsck -fn"
e2fsck -fn "${D}p1" 2>&1 | tail -3 || true
losetup -d "$D"
