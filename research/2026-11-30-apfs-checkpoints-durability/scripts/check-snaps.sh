#!/bin/bash
# check-snaps.sh OUT.jsonl IMAGE...: checks checkpoint images of the computer's disk with the
# guest's own e2fsprogs, twelve at a time, in a checker computer booted from a clone of the base
# disk with the images as extra disks (root=/dev/vda1, since every image carries the same label).
# Per image: e2fsck -fn before the journal is replayed, the replay alone (e2fsck -E journal_only),
# e2fsck -fn after it (exit 0 is a clean filesystem), and the numbered records of
# /home/silo/seq.dat read with debugfs and checked by guest-writer.py check. One JSON line each.
# The images are changed by the replay: pass throwaway clones.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
OUT="$1"; shift
V=chk; D="$B/vm/$V"
cleanup() { vm_stop "$V" > /dev/null 2>&1; rm -f "$D/disk.raw"; }
trap cleanup EXIT
mkdir -p "$D"
imgs=("$@")
i=0
while [ "$i" -lt "${#imgs[@]}" ]; do
  batch=("${imgs[@]:$i:12}")
  rm -f "$D/disk.raw"; cp -c "$B/vm/base/disk.raw" "$D/disk.raw"
  extra=(); for f in "${batch[@]}"; do extra+=(--extra-disk "$f"); done
  VM_CPUS=4 VM_MEM=4096 vm_boot "$V" off --cmdline "root=/dev/vda1 ro console=hvc0" "${extra[@]}"
  vm_wait "$V" 180 > /dev/null || { echo "checker did not boot" >&2; tail -20 "$D/out/console.log" >&2; exit 1; }
  scp -F /dev/null -q -i "$B/key/id" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o ProxyCommand="nc -U $D/ssh.sock" "$R/scripts/guest-writer.py" silo@sb4:
  k=0
  for f in "${batch[@]}"; do
    dev="/dev/vd$(printf "\\x$(printf %x $((98 + k)))")1"
    vm_ssh "$V" bash -s -- "$dev" "$(basename "$f")" <<'EOS' >> "$OUT"
dev="$1"; name="$2"
pre="$(sudo e2fsck -fn "$dev" 2>&1)"; pre_rc=$?
rep="$(sudo e2fsck -E journal_only -y "$dev" 2>&1)"; rep_rc=$?
post="$(sudo e2fsck -fn "$dev" 2>&1)"; post_rc=$?
sudo debugfs -R "dump /home/silo/seq.dat /tmp/seq.dat" "$dev" > /dev/null 2>&1
rec="$(python3 ~/guest-writer.py check /tmp/seq.dat 16384 2>&1)"
sudo rm -f /tmp/seq.dat
python3 - "$name" "$pre_rc" "$rep_rc" "$post_rc" "$rec" "$pre" "$post" "$rep" <<'PY'
import json, sys
n, a, b, c, rec, pre, post, rep = sys.argv[1:9]
try: rec = json.loads(rec)
except Exception: rec = {"error": rec[-300:]}
print(json.dumps({"image": n, "fsck_before_replay_rc": int(a), "replay_rc": int(b), "fsck_after_replay_rc": int(c),
                  "records": rec, "replayed": "recovering journal" in rep.lower(), "replay_tail": rep.strip().splitlines()[-2:],
                  "fsck_after_tail": post.strip().splitlines()[-1:] , "fsck_before_tail": pre.strip().splitlines()[-2:]}))
PY
EOS
    k=$((k + 1))
  done
  vm_stop "$V" > /dev/null
  i=$((i + 12))
done
