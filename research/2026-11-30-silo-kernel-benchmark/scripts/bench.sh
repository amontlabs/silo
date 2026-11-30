#!/bin/bash
# bench.sh ROUNDS REPS OUT [ARMS...]: the paired workload benchmark (the 29 November benchmark's
# bench.sh, with kernels for arms). Each round boots one fresh clone of the base computer per arm
# (ubuntu, base, lsm by default), in an order that rotates every round, and runs the five
# workloads of guest-bench.sh REPS times in each boot. One JSON line per workload run goes to
# OUT/runs.jsonl: the guest's elapsed time, the host's load average, silo-boot's process CPU over
# the run, and on the lsm arm the ring's counters over the run. Holds the shared measurement lock
# for one round at a time.
set -u
export B=/tmp/sb3 R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
ROUNDS="$1"; REPS="$2"; O="$3"; shift 3
ARMS=("${@:-ubuntu base lsm}"); [ $# -eq 0 ] && ARMS=(ubuntu base lsm)
WORKLOADS=(build checkout npmci docker smallfiles)
mkdir -p "$O"
stats() { vm_ctl "$1" stats 2>/dev/null || echo '{}'; }
for r in $(seq 1 "$ROUNDS"); do
  lock_take
  for k in $(seq 0 $((${#ARMS[@]} - 1))); do
    arm="${ARMS[$(( (k + r) % ${#ARMS[@]} ))]}"
    n="w-$arm"; v="$B/vm/$n"
    vm_clone "$n"
    vm_boot "$n" "$arm"
    boot="$(vm_wait "$n" 120)" || { echo "round $r $arm: no boot"; tail -20 "$v/out/console.log"; vm_stop "$n"; continue; }
    vm_ssh "$n" "sync" < /dev/null
    sleep 15
    for rep in $(seq 1 "$REPS"); do
      for w in "${WORKLOADS[@]}"; do
        [ "${arm#lsm}" != "$arm" ] && vm_ctl "$n" ring-reset > /dev/null
        s0="$(stats "$n")"; l0="$(sysctl -n vm.loadavg | awk '{print $2}')"
        out="$(vm_ssh "$n" "read u0 _ < /proc/uptime; bin/guest-bench.sh $w; read u1 _ < /proc/uptime; echo window \$u0 \$u1" < /dev/null 2>/dev/null)"
        e="$(echo "$out" | awk '/^elapsed/{print $2}')"; win="$(echo "$out" | awk '/^window/{print $2, $3}')"
        s1="$(stats "$n")"; l1="$(sysctl -n vm.loadavg | awk '{print $2}')"
        # shellcheck disable=SC2086
        python3 -I "$R/scripts/record.py" "$r" "$arm" "$rep" "$w" "${e:-nan}" "$l0" "$l1" "$boot" "$s0" "$s1" $win >> "$O/runs.jsonl"
        tail -1 "$O/runs.jsonl" | python3 -I -c 'import json,sys; d=json.loads(sys.stdin.read()); print("r%d %-6s %-10s %6.3f s load %.1f cpu %.1f s ring %s" % (d["round"], d["arm"], d["workload"], d["elapsed"], d["load0"], (d["utime_us"]+d["stime_us"])/1e6, d.get("records", "-")), flush=True)'
      done
    done
    echo "{\"round\":$r,\"arm\":\"$arm\",\"final\":$(stats "$n")}" >> "$O/boots.jsonl"
    vm_stop "$n"
    # The ring's records, for the windows of each run (ring-windows.py).
    if [ -f "$v/out/ring.bin" ]; then mkdir -p "$B/rings/$(basename "$O")"; zstd -q -3 -f "$v/out/ring.bin" -o "$B/rings/$(basename "$O")/r$r-$arm.bin.zst"; fi
    rm -rf "$v"
  done
  lock_drop
done
