#!/bin/bash
# bench.sh ROUNDS REPS OUT KERNEL...: the paired workload benchmark (the kernel benchmark's
# bench.sh, with this folder's kernels). Each round boots one fresh clone of the base computer per
# kernel, in an order that rotates every round, and runs the five workloads of the 29 November
# benchmark's guest-bench.sh REPS times in each boot. One JSON line per workload run goes to
# OUT/runs.jsonl (record.py): the guest's elapsed time, the host's load average, silo-boot's
# process CPU over the run, and on v2 kernels both rings' counters over the run. Extra kernel
# arguments for a kernel name: KERNEL=ARG, e.g. v2-slim=silo_coalesce=2 (its runs are named
# v2-slim+silo_coalesce=2). Takes the shared measurement lock for one round at a time, and lets
# it go for 20 s between rounds so other agents get their turn.
set -u
export B=/tmp/silo-r3-kernel R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
ROUNDS="$1"; REPS="$2"; O="$3"; shift 3
ARMS=("$@")
WORKLOADS=(build checkout npmci docker smallfiles)
mkdir -p "$O"
stats() { vm_ctl "$1" stats 2>/dev/null || echo '{}'; }
for r in $(seq 1 "$ROUNDS"); do
  lock_take
  for k in $(seq 0 $((${#ARMS[@]} - 1))); do
    spec="${ARMS[$(( (k + r) % ${#ARMS[@]} ))]}"
    kern="${spec%%=*}"; extra=""; [ "$spec" != "$kern" ] && extra="${spec#*=}"
    arm="$kern${extra:++$extra}"
    n="w$k"; v="$B/vm/$n"
    vm_clone "$n"
    VM_EXTRA_CMDLINE="$extra" vm_boot "$n" "$kern"
    boot="$(vm_wait "$n" 300)" || { echo "round $r $arm: no boot"; tail -20 "$v/out/console.log"; vm_stop "$n"; continue; }
    vm_ssh "$n" "sync" < /dev/null
    sleep 15
    for rep in $(seq 1 "$REPS"); do
      for w in "${WORKLOADS[@]}"; do
        vm_ctl "$n" ring-reset > /dev/null
        s0="$(stats "$n")"; l0="$(sysctl -n vm.loadavg | awk '{print $2}')"
        out="$(vm_ssh "$n" "read u0 _ < /proc/uptime; bin/guest-bench.sh $w; read u1 _ < /proc/uptime; echo window \$u0 \$u1" < /dev/null 2>/dev/null)"
        e="$(echo "$out" | awk '/^elapsed/{print $2}')"; win="$(echo "$out" | awk '/^window/{print $2, $3}')"
        s1="$(stats "$n")"; l1="$(sysctl -n vm.loadavg | awk '{print $2}')"
        # shellcheck disable=SC2086
        python3 -I "$R/scripts/record.py" "$r" "$arm" "$rep" "$w" "${e:-nan}" "$l0" "$l1" "$boot" "$s0" "$s1" $win >> "$O/runs.jsonl"
        tail -1 "$O/runs.jsonl" | python3 -I -c 'import json,sys; d=json.loads(sys.stdin.read()); print("r%d %-12s %-10s %6.3f s load %.1f cpu %.1f s rings %s" % (d["round"], d["arm"], d["workload"], d["elapsed"], d["load0"], (d["utime_us"]+d["stime_us"])/1e6, d.get("records", "-")), flush=True)'
      done
    done
    echo "{\"round\":$r,\"arm\":\"$arm\",\"final\":$(stats "$n")}" >> "$O/boots.jsonl"
    vm_stop "$n" > /dev/null
    rm -rf "$v"
  done
  lock_drop
  if [ "$r" -lt "$ROUNDS" ]; then sleep 20; fi
done
