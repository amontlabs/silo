#!/bin/bash
# equiv.sh ARM OUT: the equivalence check of one arm (tap or marks) on a real computer.
# Four checkpoints: after boot, after the five workloads, after guest-ops.sh files, after
# guest-ops.sh raw. At each, the observer's shadow is compared with ckptread.py's walk of the
# disk clone, and the facts since the last checkpoint are folded onto the last walk (foldcheck.py).
set -u
export B=/tmp/sjb R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"; . "$R/scripts/checkpoint.sh"
ARM="$1"; O="$2"; N="eq-$ARM"; V="$B/vm/$N"; C="$B/ck-$ARM"
mkdir -p "$O" "$V" "$C"; rm -rf "${C:?}"/*
cp -c "$B/vm/base/disk.raw" "$V/disk.raw"
vm_boot "$N" "$ARM" ${EXTRA_ARGS:-}
echo "boot to ssh: $(vm_wait "$N" 120) s"
vm_ssh "$N" "cat > bin/guest-ops.sh && chmod +x bin/guest-ops.sh" < "$R/scripts/guest-ops.sh"
ck() {
  vm_checkpoint "$N" "$C/$1" "$1"
  echo "$1: $(vm_compare "$C/$1")"
  grep -m5 '^[<>]' "$C/$1/diff.txt"
}
fold() { python3 -I "$R/scripts/foldcheck.py" "$C/$1/reference.txt" "$C/$2/reference.txt" "$V/out/facts.jsonl" "$1" "$2"; }
ck ck0
for w in build checkout npmci docker smallfiles; do echo "$w: $(vm_ssh "$N" "bin/guest-bench.sh $w" < /dev/null | tail -1)"; done
ck ck1; fold ck0 ck1
echo "ops: $(vm_ssh "$N" "bin/guest-ops.sh files" < /dev/null | tail -1)"
ck ck2; fold ck1 ck2
python3 -I "$R/scripts/expect.py" "$V/out/facts.jsonl" ck1 ck2 files
raw="$(vm_ssh "$N" "bin/guest-ops.sh raw" < /dev/null | tail -1)"; echo "raw: $raw"
ck ck3; fold ck2 ck3
# shellcheck disable=SC2086
python3 -I "$R/scripts/expect.py" "$V/out/facts.jsonl" ck2 ck3 raw $(echo "$raw" | awk '{print $2, $4}')
vm_ctl "$N" stats > "$O/stats.json"
vm_stop "$N"
cp "$V/out/commits.tsv" "$O/" 2>/dev/null
zstd -q -19 -f "$V/out/facts.jsonl" -o "$O/facts.jsonl.zst"
for k in ck0 ck1 ck2 ck3; do cp "$C/$k/diff.txt" "$O/$k-diff.txt"; done
rm -rf "$C" "$V"
