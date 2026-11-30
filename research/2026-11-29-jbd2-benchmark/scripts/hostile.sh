#!/bin/bash
# hostile.sh OUT: what the observers do when the guest, or the load, works against them.
#   h1  commit=3600 (tap and marks): root delays every commit; what is seen, and when
#   h2  the tap's ring too small (64 blocks) for the 50,000-file burst: a gap, then the
#       checkpoint fallback (pause, rebuild, reconcile), then exact again
#   h3  compare-only marks under the same burst: the journal wraps past a mark, a gap, and the
#       rebuild from a full copy-before-write view, with nothing paused
#   h4  junk written by root into the journal area, after an fsfreeze emptied the journal
# Each ends on a checkpoint compared with ckptread.py, and a fold of the facts since the last
# exact point.
set -u
export B=/tmp/sjb R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"; . "$R/scripts/checkpoint.sh"
O="$1"; mkdir -p "$O"
want() { [ -z "${ONLY:-}" ] || [[ " $ONLY " == *" $1 "* ]]; }
fold() { python3 -I "$R/scripts/foldcheck.py" "$1/reference.txt" "$2/reference.txt" "$3" "$4" "$5"; }
start() { # NAME ARM [args]
  local n="$1" a="$2"; shift 2
  rm -rf "$B/vm/$n"; mkdir -p "$B/vm/$n"; cp -c "$B/vm/base/disk.raw" "$B/vm/$n/disk.raw"
  vm_boot "$n" "$a" "$@"; echo "boot $(vm_wait "$n" 120) s"
  vm_ssh "$n" "cat > bin/guest-ops.sh && chmod +x bin/guest-ops.sh" < "$R/scripts/guest-ops.sh"
}
finish() { # NAME
  vm_ctl "$1" stats > "$O/$1-stats.json"; vm_stop "$1"
  grep -E '"op":"(gap|label|unowned)"' "$B/vm/$1/out/facts.jsonl" | cut -c1-240 > "$O/$1-gaps.txt"
  rm -rf "$B/vm/$1" "$B/ck-$1"
}
facts_of() { grep -c "$2" "$B/vm/$1/out/facts.jsonl"; }

want h1 && for arm in ${H1_ARMS:-tap marks}; do
  n="h1-$arm"; C="$B/ck-$n"; echo "== h1 commit=3600, $arm"; start "$n" "$arm"
  vm_checkpoint "$n" "$C/a" a > /dev/null; vm_compare "$C/a" > /dev/null
  vm_ssh "$n" 'sudo mount -o remount,commit=3600 / && findmnt -no OPTIONS /' < /dev/null
  t0=$(date +%s)
  vm_ssh "$n" 'mkdir -p ~/h1 && for i in $(seq 200); do head -c 8192 /dev/urandom > ~/h1/f$i; done' < /dev/null
  for s in 10 20 30 45 60 75; do
    sleep $((t0 + s - $(date +%s)))
    echo "  at ${s}s: creates seen $(facts_of "$n" '/h1/f'), stall gaps $(facts_of "$n" 'commits-stalled')"
  done
  t1=$(date +%s.%N); vm_ssh "$n" sync < /dev/null
  for _ in $(seq 100); do [ "$(facts_of "$n" '/h1/f')" -ge 200 ] && break; sleep 0.1; done
  echo "  after sync: creates seen $(facts_of "$n" '/h1/f') in $(python3 -c "import time; print('%.2f' % (time.time() - $t1))") s"
  vm_ssh "$n" 'sudo mount -o remount,commit=5 /' < /dev/null
  vm_checkpoint "$n" "$C/b" b > /dev/null; echo "  b: $(vm_compare "$C/b")"; fold "$C/a" "$C/b" "$B/vm/$n/out/facts.jsonl" a b
  finish "$n"
done

if want h2; then
n="h2-tap"; C="$B/ck-$n"; echo "== h2 tap with a 64-block ring"; start "$n" tap --ring-slots 64
vm_checkpoint "$n" "$C/a" a > /dev/null; vm_compare "$C/a" > /dev/null
vm_ssh "$n" 'bin/guest-bench.sh smallfiles; bin/guest-bench.sh npmci' < /dev/null | tr '\n' ' '; echo
vm_ctl "$n" drain > /dev/null
echo "  gaps: $(facts_of "$n" '"op":"gap"'), stale: $(vm_ctl "$n" stats | python3 -c 'import json,sys; print(json.load(sys.stdin)["proc"]["stale"])')"
# The fallback at a checkpoint: pause, rebuild from the disk, reconcile, resume.
vm_ssh "$n" sync < /dev/null; vm_ctl "$n" pause > /dev/null; sleep 0.5; vm_ctl "$n" drain-last > /dev/null
echo "  resync: $(vm_ctl "$n" resync)"
vm_ctl "$n" label b > /dev/null; mkdir -p "$C/b"; vm_ctl "$n" snapshot "$C/b/shadow.txt" > /dev/null
cp -c "$B/vm/$n/disk.raw" "$C/b/disk.raw"; vm_ctl "$n" resume > /dev/null
echo "  b: $(vm_compare "$C/b")"; fold "$C/a" "$C/b" "$B/vm/$n/out/facts.jsonl" a b
echo "  then the cases of guest-ops.sh, with the ring kept small but no burst:"
vm_ssh "$n" 'bin/guest-ops.sh files' < /dev/null > /dev/null
vm_checkpoint "$n" "$C/c" c > /dev/null; echo "  c: $(vm_compare "$C/c")"; fold "$C/b" "$C/c" "$B/vm/$n/out/facts.jsonl" b c
python3 -I "$R/scripts/expect.py" "$B/vm/$n/out/facts.jsonl" b c files | grep -c PASS | sed 's/^/  expectations passed: /'
finish "$n"
fi
if want h3; then
n="h3-marks"; C="$B/ck-$n"; echo "== h3 marks under the burst: journal wrap, rebuild"; start "$n" marks
vm_checkpoint "$n" "$C/a" a > /dev/null; vm_compare "$C/a" > /dev/null
for i in 1 2 3; do vm_ssh "$n" 'bin/guest-bench.sh smallfiles; bin/guest-bench.sh npmci' < /dev/null | tr '\n' ' '; done; echo
sleep 6
echo "  gaps: $(facts_of "$n" '"op":"gap"'), rebuilds: $(vm_ctl "$n" stats | python3 -c 'import json,sys; print(json.load(sys.stdin)["proc"]["rebuilds"])')"
vm_checkpoint "$n" "$C/b" b > /dev/null; echo "  b: $(vm_compare "$C/b")"; fold "$C/a" "$C/b" "$B/vm/$n/out/facts.jsonl" a b
finish "$n"
fi
if want h4; then
n="h4-tap"; C="$B/ck-$n"; echo "== h4 junk in the journal area"; start "$n" tap
vm_checkpoint "$n" "$C/a" a > /dev/null; vm_compare "$C/a" > /dev/null
vm_ssh "$n" 'sudo sh -c "fsfreeze -f / && fsfreeze -u /"
  # Junk, and a forged commit block of a wrong sequence, at journal positions 8000 and 12000.
  sudo dd if=/dev/urandom of=/dev/vda1 bs=4096 seek=$((262144 + 8000)) count=1 oflag=direct conv=notrunc status=none
  python3 -c "import struct, os; b = struct.pack(\">III\", 0xC03B3998, 2, 0x7fffffff) + os.urandom(4084); open(\"/tmp/forged\", \"wb\").write(b)"
  sudo dd if=/tmp/forged of=/dev/vda1 bs=4096 seek=$((262144 + 12000)) count=1 oflag=direct conv=notrunc status=none
  bin/guest-ops.sh files > /dev/null' < /dev/null
vm_checkpoint "$n" "$C/b" b > /dev/null; echo "  b: $(vm_compare "$C/b")"; fold "$C/a" "$C/b" "$B/vm/$n/out/facts.jsonl" a b
echo "  gaps: $(facts_of "$n" '"op":"gap"')"
finish "$n"
fi
