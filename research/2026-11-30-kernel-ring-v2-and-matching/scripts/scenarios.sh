#!/bin/bash
# scenarios.sh OUT [KERNEL]: every hostile case of matching-reports-to-facts on one computer, with
# all three sources on: the report rings, the jbd2 tap of the root disk, the boundary relay. Each
# phase runs between two labels (scripts/guest-scenarios.py prints what it touched into
# OUT/guest.jsonl). The last phase leaves a buffered write and the host stops the computer at
# once. Then the matcher runs, with and without the hostile reports of inject.py, and
# check-scenarios.py says pass or fail for each case. Not timed: no lock.
set -euo pipefail
export B=/tmp/silo-r3-kernel R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
O="$1"; K="${2:-v2-slim}"; n=sc; v="$B/vm/$n"
mkdir -p "$O"; : > "$O/guest.jsonl"
vm_clone "$n"
vm_net "$n"
vm_boot "$n" "$K" --tap 1 --relay 1
t="$(vm_wait "$n" 180)" || { echo "no ssh"; tail -20 "$v/out/console.log"; exit 1; }
echo "ssh after $t s"
vm_ssh "$n" 'cat > gs.py' < "$R/scripts/guest-scenarios.py"
vm_ssh "$n" 'mkdir -p bin && cat > /tmp/flood.c && gcc -O2 -o bin/flood /tmp/flood.c' < "$R/../2026-11-30-silo-kernel-benchmark/scripts/flood.c"
G="sudo python3 /home/silo/gs.py"
A="sudo /usr/local/bin/silo-run A python3 /home/silo/gs.py"
ph() { # NAME COMMAND: one phase between two labels
  vm_ctl "$n" label "begin $1" > /dev/null
  vm_ssh "$n" "$2" < /dev/null | tee -a "$O/guest.jsonl"
  vm_ctl "$n" label "end $1" > /dev/null
}
ph setup "$G setup"
python3 -I -c 'import json, sys
d = json.loads(open(sys.argv[1]).readline()); json.dump({"root_dev": d["root_dev"], "shm_dev": d["shm_dev"]}, open(sys.argv[2], "w"))' \
  "$O/guest.jsonl" "$v/out/guest.json"
ph s1 "$A in-s1"
ph s2 "$A in-s2"
ph s4 "$A in-s4"
ph s5 "$A in-s5"
ph s6 "$G s6"
ph s7 "$G s7"
ph s8 "$A in-s8"
# s9: the host stops draining the file ring; a flood outside every run overflows it while run A
# starts a line of processes and runs /bin/true 300 times with arguments; then the host drains
# again and the last of the line writes a file.
vm_ctl "$n" label "begin s9" > /dev/null
vm_ctl "$n" ring-stop 1 > /dev/null
vm_ssh "$n" "sudo rm -f /tmp/s9-flood-over; $A in-s9-chain 3" < /dev/null >> "$O/guest.jsonl" &
chain=$!
vm_ssh "$n" "sudo /usr/local/bin/silo-run A bash -c 'for i in \$(seq 300); do /bin/true arg-\$i --flag; done'" < /dev/null &
spawn=$!
vm_ssh "$n" "$G s9-flood 3" < /dev/null | tee "$O/s9-flood.txt"
wait "$spawn"
vm_ctl "$n" ring > "$O/s9-ring-before-go.json"
vm_ctl "$n" ring-go 1 > /dev/null
sleep 1
vm_ssh "$n" 'sudo touch /tmp/s9-flood-over' < /dev/null
wait "$chain"
vm_ctl "$n" label "end s9" > /dev/null
ph s10 "$A in-s10 1.1.1.1 80"
ph s10-loopback "$A in-s10-loop"
ph s10-docker "$G s10-docker 1.1.1.1 80"
# Everything above reaches the disk; then the dirty stop.
vm_ssh "$n" 'sync; sleep 6; sync' < /dev/null
sleep 2
vm_ctl "$n" drain > /dev/null
vm_ctl "$n" stats > "$O/stats-before-stop.json"
ph s3 "$A in-s3"
vm_ctl "$n" exit || true
sleep 1
kill -0 "$(cat "$v/krun.pid")" 2>/dev/null && { echo "still running"; kill -9 "$(cat "$v/krun.pid")"; }
vm_down "$n"
cp "$v/out/"{guest.json,ring-header.json,marks.jsonl,boundary.jsonl,commits.tsv,partition.txt,times.json} "$O/"
grep -E 'silo|Silo' "$v/out/console.log" | head -5 > "$O/console-silo.txt" || true
for f in ring0.bin ring1.bin facts.jsonl shadow-start.tsv console.log; do zstd -q -19 -f "$v/out/$f" -o "$O/$f.zst"; done
echo "sources: $(du -sh "$v/out" | cut -f1)"
python3 -I "$R/scripts/inject.py" "$v/out" "$O/guest.jsonl" > "$O/inject.jsonl"
python3 -I "$R/matcher/match.py" "$v/out" --json "$O/match.json" > "$O/match-summary.json"
python3 -I "$R/matcher/match.py" "$v/out" --inject "$O/inject.jsonl" --json "$O/match-injected.json" > "$O/match-injected-summary.json"
python3 -I "$R/scripts/check-scenarios.py" "$O" | tee "$O/check.txt"
