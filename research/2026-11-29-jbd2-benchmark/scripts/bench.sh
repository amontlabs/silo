#!/bin/bash
# bench.sh ROUNDS REPS OUT: the paired benchmark. Each round boots one fresh clone of the base
# computer per arm (off, marks, tap), in an order that rotates every round, and runs the five
# workloads REPS times in each boot. One JSON line per workload run goes to OUT/runs.jsonl: the
# guest's elapsed time, the host's load average, and the deltas of silo-observe's process CPU and
# of its observer's counters over the run.
set -u
export B=/tmp/sjb R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
ROUNDS="$1"; REPS="$2"; O="$3"
mkdir -p "$O"
ARMS=(off marks tap)
WORKLOADS=(build checkout npmci docker smallfiles)
stats() { vm_ctl "$1" stats 2>/dev/null || echo '{}'; }
for r in $(seq 1 "$ROUNDS"); do
  for k in 0 1 2; do
    arm="${ARMS[$(( (k + r) % 3 ))]}"
    n="b-$arm"; v="$B/vm/$n"
    rm -rf "$v"; mkdir -p "$v"
    cp -c "$B/vm/base/disk.raw" "$v/disk.raw"
    vm_boot "$n" "$arm"
    boot="$(vm_wait "$n" 120)" || { echo "round $r $arm: no boot"; vm_stop "$n"; continue; }
    vm_ssh "$n" "sync" < /dev/null
    sleep 15
    for rep in $(seq 1 "$REPS"); do
      for w in "${WORKLOADS[@]}"; do
        [ "$arm" != off ] && vm_ctl "$n" label "w=$w rep=$rep" > /dev/null
        s0="$(stats "$n")"; l0="$(sysctl -n vm.loadavg | awk '{print $2}')"
        e="$(vm_ssh "$n" "bin/guest-bench.sh $w" < /dev/null 2>/dev/null | awk '/^elapsed/{print $2}')"
        s1="$(stats "$n")"; l1="$(sysctl -n vm.loadavg | awk '{print $2}')"
        python3 -I "$R/scripts/record.py" "$r" "$arm" "$rep" "$w" "$e" "$l0" "$l1" "$boot" "$s0" "$s1" >> "$O/runs.jsonl" ||
          echo "{\"round\": $r, \"arm\": \"$arm\", \"rep\": $rep, \"workload\": \"$w\", \"elapsed\": ${e:-NaN}, \"load0\": $l0, \"load1\": $l1, \"boot_s\": $boot, \"utime_us\": 0, \"stime_us\": 0, \"recorder\": \"failed\"}" >> "$O/runs.jsonl"
        tail -1 "$O/runs.jsonl" | python3 -I -c 'import json,sys; d=json.loads(sys.stdin.read()); print("r%d %-5s %-10s %6.3f s load %.1f cpu %.1f s" % (d["round"], d["arm"], d["workload"], d["elapsed"], d["load0"], (d["utime_us"]+d["stime_us"])/1e6))'
      done
    done
    final="$(stats "$n")"
    echo "{\"round\":$r,\"arm\":\"$arm\",\"final\":$final}" >> "$O/boots.jsonl"
    vm_stop "$n"
    mkdir -p "$B/facts"
    [ -f "$v/out/facts.jsonl" ] && zstd -q -3 -f "$v/out/facts.jsonl" -o "$B/facts/facts-r$r-$arm.jsonl.zst"
    rm -rf "$v"
  done
done
