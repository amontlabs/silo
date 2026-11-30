#!/bin/bash
# memory.sh ROUNDS OUT [ARMS...]: memory given back to the Mac (linux-vm-engine #4, L2).
# Arms: off (no balloon), default (balloon, free page reporting, madvise), replace (balloon, free
# page reporting, the VMM replaces reported 2 MiB blocks), avf (Apple's Virtualization framework,
# traditional balloon, nothing done with it), avfballoon (the same, and the Mac sets the balloon's
# target to 2 GiB 5 s after the free, or right after the work ends). Each round, each arm boots a fresh clone of the base
# disk (8 vCPUs, 8 GiB, no network) three times, once per scenario:
#   touch     touch 4 GiB, free it, samples 5/30/60/180 s after the free
#   touchdrop the same, with sync + drop_caches right after the free
#   work      Git make -j8 then npm ci --offline, then idle: samples 0/10/30/60/180/300 s, then
#             drop_caches and samples 10/30/60 s after it
# One JSON line per sample to OUT/samples.jsonl: the process's phys_footprint and RSS on the Mac
# and the guest's /proc/meminfo. Each boot holds the measuring lock; the load average is in
# every line.
set -u
R="$(cd "$(dirname "$0")/.." && pwd)"
export B=/tmp/sb1
. "$R/scripts/vm.sh"; . "$R/scripts/lock.sh"
ROUNDS="$1"; O="$2"; shift 2
if [ $# -gt 0 ]; then ARMS=("$@"); else ARMS=(off default replace); fi
mkdir -p "$O"
trap 'lock_drop' EXIT
trap 'exit 130' INT TERM

now() { python3 -c 'import time; print("%.3f" % time.time())'; }

boot_arm() { # NAME ARM: boots it, sets PID (the process whose memory is measured)
  local n="$1" arm="$2" v="$B/vm/$1"
  if [ "$arm" = avf ] || [ "$arm" = avfballoon ]; then
    rm -f "$v/ssh.sock" "$v/ctl.sock"
    "$B/avf-out/avf-runner" --kernel "$B/img/Image" --initrd "$B/img/initrd" --disk "$v/disk.raw" \
      --ssh-sock "$v/ssh.sock" --ctl-sock "$v/ctl.sock" --console "$v/console.log" --cpus 8 --mem 8192 > "$v/helper.log" 2>&1 &
    echo $! > "$v/helper.pid"
    # The guest runs in Virtualization's XPC process, the one that holds the disk open.
    for _ in $(seq 100); do PID="$(lsof -t "$v/disk.raw" 2>/dev/null | grep -v "^$(cat "$v/helper.pid")\$" | head -1)"; [ -n "$PID" ] && break; sleep 0.1; done
  else
    vm_boot "$n" --balloon "$arm" --sync full
    PID="$(vm_pid "$n")"
  fi
}

sample() { # PHASE OFFSET [EXTRA_JSON]
  local m g
  m="$(python3 -I "$R/scripts/mem.py" "$PID")"
  g="$(vm_ssh "$n" 'bin/guest-mem.sh meminfo' < /dev/null 2>/dev/null)"; [ -n "$g" ] || g=null
  echo "{\"round\":$r,\"arm\":\"$arm\",\"scenario\":\"$sc\",\"phase\":\"$1\",\"offset_s\":$2,\"load\":$(loadavg),\"mac\":$m,\"guest\":$g${3:+,$3}}" >> "$O/samples.jsonl"
  tail -1 "$O/samples.jsonl" | python3 -I -c 'import json,sys; d=json.loads(sys.stdin.read()); print("r%d %-7s %-9s %-6s %5s s  footprint %7.1f MiB  rss %7.1f MiB  guest free %s MiB" % (d["round"], d["arm"], d["scenario"], d["phase"], d["offset_s"], d["mac"]["footprint_mib"], d["mac"]["rss_mib"], (d["guest"] or {}).get("MemFree", 0)//1024))'
}

at() { # T0 OFFSET: sleeps until OFFSET seconds after T0
  python3 -c "import time,sys; d=$1+$2-time.time(); time.sleep(d if d>0 else 0)"
}

# ROUND0 numbers the rounds of a later run after those of an earlier one.
for r in $(seq $((1 + ${ROUND0:-0})) $((ROUNDS + ${ROUND0:-0}))); do
  for sc in ${SCEN:-touch touchdrop work}; do
    for k in $(seq 0 $(( ${#ARMS[@]} - 1 ))); do
      arm="${ARMS[$(( (k + r) % ${#ARMS[@]} ))]}"
      n="m-$arm"; v="$B/vm/$n"
      rm -rf "$v"; mkdir -p "$v"
      cp -c "$B/vm/base/disk.raw" "$v/disk.raw"
      lock_take "memory r$r $arm $sc"
      boot_arm "$n" "$arm"
      bt="$(vm_wait "$n" 180)" || { echo "r$r $arm $sc: no boot"; tail -5 "$v/helper.log"; vm_kill "$n"; lock_drop; continue; }
      [ "$r" = 1 ] && [ "$sc" = touch ] && vm_ssh "$n" 'bin/guest-mem.sh balloon' < /dev/null > "$O/balloon-$arm.txt" 2>&1
      sleep 60
      sample idle 0 "\"boot_s\":$bt"
      if [ "$sc" = work ]; then
        python3 -I "$R/scripts/mem.py" "$PID" 600 > "$v/peak.json" & pk=$!
        e1="$(vm_ssh "$n" 'bin/guest-bench.sh build' < /dev/null 2>/dev/null | awk '/^elapsed/{print $2}')"
        e2="$(vm_ssh "$n" 'bin/guest-bench.sh npmci' < /dev/null 2>/dev/null | awk '/^elapsed/{print $2}')"
        t0="$(now)"; kill "$pk" 2>/dev/null; wait "$pk" 2>/dev/null
        sample end 0 "\"build_s\":${e1:-null},\"npmci_s\":${e2:-null},\"peak\":$(cat "$v/peak.json" 2>/dev/null || echo null)"
        [ "$arm" = avfballoon ] && echo "balloon 2048: $(vm_ctl "$n" 'balloon 2048')"
        for o in 10 30 60 180 300; do at "$t0" "$o"; sample idle "$o"; done
        vm_ssh "$n" 'bin/guest-mem.sh drop' < /dev/null; t1="$(now)"
        for o in 10 30 60; do at "$t1" "$o"; sample dropped "$o"; done
      else
        vm_ssh "$n" 'bin/guest-mem.sh touch 4 10' < /dev/null > "$v/touch.out" 2>&1 & tp=$!
        for _ in $(seq 600); do grep -q held "$v/touch.out" && break; sleep 0.1; done
        python3 -I "$R/scripts/mem.py" "$PID" 8 > "$v/peak.json"
        sample peak 0 "\"peak\":$(cat "$v/peak.json")"
        wait "$tp"; t0="$(now)"
        [ "$sc" = touchdrop ] && vm_ssh "$n" 'bin/guest-mem.sh drop' < /dev/null
        for o in 5 30 60 180; do
          at "$t0" "$o"; sample freed "$o"
          [ "$o" = 5 ] && [ "$arm" = avfballoon ] && echo "balloon 2048: $(vm_ctl "$n" 'balloon 2048')"
        done
      fi
      if [ "$arm" = avf ] || [ "$arm" = avfballoon ]; then
        ssh -O exit -o ControlPath="$v/cm.sock" x 2>/dev/null
        vm_ctl "$n" stop > /dev/null; for _ in $(seq 300); do kill -0 "$(vm_pid "$n")" 2>/dev/null || break; sleep 0.1; done
        kill -9 "$(vm_pid "$n")" 2>/dev/null
      else
        echo "r$r $arm $sc stop: $(vm_down "$n" 60)"
      fi
      lock_drop
      rm -rf "$v"
    done
  done
done
