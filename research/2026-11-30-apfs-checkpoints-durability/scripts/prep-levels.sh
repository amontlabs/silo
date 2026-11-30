#!/bin/bash
# The images of each fragmentation level, made in the background without the measuring lock (the
# timed scripts stop these fragbench processes while they measure, lib.sh). Two chains in parallel:
#   host  f-fresh.raw: 24 GiB sparse, 8 GiB written; f-10000, f-100000, f-500000: each a clone of
#         the level before, cut further by rounds of random 4 KiB overwrites (500, 2,000, 8,000 a
#         round) each ended by a clonefile (the last 10 kept in clones-LEVEL/), until fragbench
#         counts that many pieces or MAX_S seconds pass; f-unshared.raw: a fill nothing shares
#   vm    l5-fresh.raw: a clone of the base computer's disk; l5-100000, l5-500000 likewise cut,
#         each block written back with its own bytes so the guest's filesystem stays as it was
# A file ready-LEVEL marks each image done. Out: raw/frag-host/ and raw/l5/ frag logs.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
H="$B/host"; mkdir -p "$H" "$R/raw/frag-host" "$R/raw/l5"
batch() { case "$1" in 10000) echo 500 ;; 100000) echo 2000 ;; *) echo 8000 ;; esac; }
host_chain() {
  local prev="" l
  for l in fresh 10000 100000 500000; do
    [ -f "$H/ready-$l" ] && { prev="$l"; continue; }
    if [ "$l" = fresh ]; then
      "$B/bin/fragbench" fill "$H/f-fresh.raw" 24 8 > "$R/raw/frag-host/fill.json" || return 1
    else
      rm -f "$H/f-$l.raw"; cp -c "$H/f-$prev.raw" "$H/f-$l.raw"; mkdir -p "$H/clones-$l"
      "$B/bin/fragbench" frag "$H/f-$l.raw" "$H/clones-$l" "$l" "$(batch "$l")" 10 "${MAX_S:-5400}" > "$R/raw/frag-host/frag-$l.jsonl" || return 1
    fi
    touch "$H/ready-$l"; prev="$l"
  done
  # an image nothing else shares, measured as written
  [ -f "$H/ready-unshared" ] || { "$B/bin/fragbench" fill "$H/f-unshared.raw" 24 8 > "$R/raw/frag-host/fill-unshared.json" && touch "$H/ready-unshared"; }
}
vm_chain() {
  local prev="" l
  for l in fresh 100000 500000; do
    [ -f "$B/vm/ready-$l" ] && { prev="$l"; continue; }
    if [ "$l" = fresh ]; then cp -c "$B/vm/base/disk.raw" "$B/vm/l5-fresh.raw"
    else
      rm -f "$B/vm/l5-$l.raw"; cp -c "$B/vm/l5-$prev.raw" "$B/vm/l5-$l.raw"; mkdir -p "$B/vm/clones-$l"
      "$B/bin/fragbench" frag "$B/vm/l5-$l.raw" "$B/vm/clones-$l" "$l" "$(batch "$l")" 10 "${MAX_S:-5400}" preserve > "$R/raw/l5/frag-$l.jsonl" || return 1
    fi
    touch "$B/vm/ready-$l"; prev="$l"
  done
}
host_chain > "$B/logs/prep-host.log" 2>&1 &
vm_chain > "$B/logs/prep-vm.log" 2>&1 &
wait
echo "levels ready"
