#!/bin/bash
# The head-to-head on this Mac. Each round runs every cell once, in an order that rotates by one
# cell each round, holding the measurement lock for the round (see LOCK_SCOPE). A cell boots a
# fresh computer, then measures: bulk TCP each way, 1-byte round trips, HTTP keep-alive requests,
# new connections one after the other, a burst of connections, and a download plus small fetches.
# Appends one JSON line per test to raw/bench/runs.jsonl.
# usage: bench.sh ROUNDS [CELL...]     cells: see cell() below; default: all of them
set -o pipefail
. "$(dirname "$0")/vm.sh"
. "$(dirname "$0")/lock.sh"
# NOLOCK=1: a functional smoke run, not a measurement; it takes no lock.
[ -n "$NOLOCK" ] && { lock_acquire() { LOCK_WAITED=0; }; lock_release() { :; }; }
ROUNDS="${1:-5}"; shift
ALL=(native A-stock-1500 A-stock-65520 A-1500 A-4096 A-9000 A-16384 A-65520 B-1500 B-65520 C-1500 C-65520 D F-65520 T-65520
     N-1500 S-1500 S-65520 G-65520 Q-1500 Q-65520 H-1500 H-65520)
CELLS=("${@:-${ALL[@]}}"); [ $# -eq 0 ] && CELLS=("${ALL[@]}")
OUT="$R/raw/${BENCH_OUT:-bench}"; mkdir -p "$OUT"
BULK_S="${BULK_S:-5}"
# The series with its deny-list filter on, minus loopback, so the bench server on this Mac's
# 127.0.0.1 is reached through gvproxy's default NAT (192.168.127.254). -sealed itself refuses
# every address of the Mac (host-networks holds 127.0.0.0/8).
BENCHDENY=(-no-gateway-api -outbound-deny 10.0.0.0/8,172.16.0.0/12,100.64.0.0/10,169.254.0.0/16)
SEALED_HANDOFF=(-no-gateway-api -no-host-loopback -outbound-deny private,host,host-networks)

server() {
  pkill -f "nb serve -bulk 127.0.0.1:7001" 2> /dev/null; sleep 0.2
  "$SB/bin/nb" serve -bulk 127.0.0.1:7001 -rr 127.0.0.1:7002 -conn 127.0.0.1:7003 -http 127.0.0.1:7004 \
    > "$SB/logs/bench-server.log" 2>&1 &
  echo $! > "$SB/logs/bench-server.pid"; sleep 0.3
}

# cell NAME: sets up gvproxy and boots the computer; sets TARGET, PROXY, MTU, GVPID.
cell() {
  local c="$1" v="$SB/vm/b"; TARGET=192.168.127.254; PROXY=""; MTU=""; BOOT=""; GVPID=""
  [ "$c" = native ] && { TARGET=127.0.0.1; return 0; }
  vm_fresh b
  case "$c" in
    A-stock-*) MTU="${c#A-stock-}"; gv_start b gvproxy-stock gram "$MTU" || return 1; vm_boot b gram ;;
    A-*) MTU="${c#A-}"; gv_start b gvproxy-series gram "$MTU" "${BENCHDENY[@]}" || return 1; vm_boot b gram ;;
    N-*) MTU="${c#N-}"  # A with no offload offered to the computer: checksums only, no TSO/UFO
      gv_start b gvproxy-series gram "$MTU" "${BENCHDENY[@]}" || return 1; vm_boot b gram --features 3 ;;
    S-*) MTU="${c#S-}"  # A with gVisor's TIME_WAIT 1 s, SACK, 8 MB buffers, receive auto-tuning
      SB_TIMEWAIT_MS=1000 SB_SACK=1 SB_BUF_MB=8 SB_MODERATE=1 gv_start b gvproxy-tune gram "$MTU" "${BENCHDENY[@]}" || return 1
      vm_boot b gram ;;
    Q-*) MTU="${c#Q-}"  # B with an 8 MB stream buffer on gvproxy's end (macOS default: 8 KB)
      SB_STREAM_BUF_MB=8 gv_start b gvproxy-tune stream "$MTU" "${BENCHDENY[@]}" || return 1; vm_boot b stream ;;
    V-*) MTU="${c#V-}"  # A with gvproxy's vfkit socket connected to the computer's once (send, not sendto)
      SB_VFKIT_CONNECT=1 gv_start b gvproxy-tune gram "$MTU" "${BENCHDENY[@]}" || return 1; vm_boot b gram ;;
    G-*) MTU="${c#G-}"  # A with Go's garbage collector at GOGC=400
      GOGC=400 gv_start b gvproxy-series gram "$MTU" "${BENCHDENY[@]}" || return 1; vm_boot b gram ;;
    T-*) MTU="${c#T-}"  # A with gVisor's TIME_WAIT at 1 s (patches/gvproxy-stack-options-env.patch)
      SB_TIMEWAIT_MS=1000 gv_start b gvproxy-tune gram "$MTU" "${BENCHDENY[@]}" || return 1; vm_boot b gram ;;
    B-*) MTU="${c#B-}"; gv_start b gvproxy-series stream "$MTU" "${BENCHDENY[@]}" || return 1; vm_boot b stream ;;
    C-*) MTU="${c#C-}"; TARGET=198.18.0.10
      "$SB/bin/standin-boundary" -sock "$v/bd.sock" -log /dev/null -remap 198.18.0.10=127.0.0.1 > /dev/null 2>&1 &
      echo $! > "$v/boundary.pid"; sleep 0.2
      gv_start b gvproxy-series gram "$MTU" "${SEALED_HANDOFF[@]}" -outbound-handoff "$v/bd.sock" || return 1
      vm_boot b gram ;;
    H-*) MTU="${c#H-}"; TARGET=198.18.0.10  # C with 8 MB buffers on both ends of the hand-off socket
      "$SB/bin/standin-boundary" -sock "$v/bd.sock" -log /dev/null -buf-mb 8 -remap 198.18.0.10=127.0.0.1 > /dev/null 2>&1 &
      echo $! > "$v/boundary.pid"; sleep 0.2
      SB_HANDOFF_BUF_MB=8 gv_start b gvproxy-tune gram "$MTU" "${SEALED_HANDOFF[@]}" -outbound-handoff "$v/bd.sock" || return 1
      vm_boot b gram ;;
    D) TARGET=127.0.0.1; PROXY="-proxy 127.0.0.1:3128"
      "$SB/bin/nb" cproxy -listen "unix:$v/proxy.sock" -log /dev/null > /dev/null 2>&1 &
      echo $! > "$v/cproxy.pid"; sleep 0.2
      vm_boot b none ;;
    F-*) MTU="${c#F-}"
      python3 "$R/scripts/linkhelper.py" pair "$v" "$SB/bin/gvproxy-series-fd" "$MTU" -- "${BENCHDENY[@]}" -- \
        "$SB/bin/sbnet" --kernel "$SB/img/Image" --initrd "$SB/img/initrd" --disk "$v/disk.raw" \
        --cpus "${VM_CPUS:-4}" --mem "${VM_MEM:-4096}" --console "$v/console.log" \
        --vsock "22:$v/ssh.sock:listen" --vsock "3128:$v/proxy.sock:connect" > "$v/helper.log" 2>&1 &
      echo $! > "$v/helper.pid"; sleep 0.5 ;;
    *) echo "cell $c" >&2; return 1 ;;
  esac
  BOOT="$(vm_wait b 120)" || return 1
  # The client of this run (nb-linux), beside the base disk's copy that runs #378's relay.
  vm_ssh b 'cat > /tmp/nb && chmod 755 /tmp/nb' < "$SB/bin/nb-linux" || return 1
  if [ -n "$MTU" ]; then
    vm_net_ready b 30 || return 1
    vm_ssh b "sudo ip link set eth0 mtu $MTU" < /dev/null || return 1
  fi
  GVPID="$(cat "$v/gvproxy.pid" 2> /dev/null)"
  return 0
}

uncell() {
  local v="$SB/vm/b"
  [ -f "$v/helper.pid" ] && { kill "$(cat "$v/helper.pid")" 2> /dev/null; sleep 0.3; }
  [ -d "$v" ] || return 0
  [ -f "$v/krun.pid" ] && vm_stop b > /dev/null
  for p in boundary cproxy; do [ -f "$v/$p.pid" ] && kill "$(cat "$v/$p.pid")" 2> /dev/null; done
  [ -f "$v/helper.pid" ] && kill -9 "$(cat "$v/helper.pid")" 2> /dev/null
  rm -rf "$v"
}

cpu() { # PID: CPU seconds so far, or 0
  [ -n "$1" ] || { echo 0; return; }
  ps -o time= -p "$1" 2> /dev/null | awk -F'[:.]' '{ if (NF==3) print $1*60+$2+$3/100; else print 0 }'
}

# run CELL ROUND NAME CMD...: one test, inside the computer (or on the Mac for native), one line
run() {
  local c="$1" r="$2" name="$3"; shift 3
  local g0 k0 g1 k1 out l0 l1 kpid t0 t1
  kpid="$(cat "$SB/vm/b/krun.pid" 2> /dev/null)"
  g0="$(cpu "$GVPID")"; k0="$(cpu "$kpid")"; l0="$(load)"
  t0="$(python3 -c 'import time; print(time.time())')"
  if [ "$c" = native ]; then out="$("$SB/bin/nb" "$@" 2>&1 | tail -1)"
  else out="$(vm_ssh b "/tmp/nb $*" < /dev/null 2>&1 | tail -1)"; fi
  t1="$(python3 -c 'import time; print(time.time())')"
  g1="$(cpu "$GVPID")"; k1="$(cpu "$kpid")"; l1="$(load)"
  python3 -I -c '
import json, sys
c, r, name, out, g0, g1, k0, k1, l0, l1, t0, t1, mtu, boot = sys.argv[1:]
try: d = json.loads(out)
except Exception: d = {"error": out[:300]}
d.update(cell=c, round=int(r), name=name, mtu=mtu, boot_s=boot, wall_s=round(float(t1) - float(t0), 3),
         load_before=float(l0), load_after=float(l1),
         gvproxy_cpu_s=round(float(g1) - float(g0), 2), vmm_cpu_s=round(float(k1) - float(k0), 2))
print(json.dumps(d))' "$c" "$r" "$name" "$out" "$g0" "$g1" "$k0" "$k1" "$l0" "$l1" "$t0" "$t1" "$MTU" "$BOOT" >> "$OUT/runs.jsonl"
  tail -1 "$OUT/runs.jsonl" | cut -c1-160
}

measure() { # CELL ROUND: the workload first, on a computer with no connection state yet
  local c="$1" r="$2" T="$TARGET"
  local m="${MEASURE:-all}"
  case "$c" in N-*|S-*|G-*|Q-*|H-*|V-*) m=bulk ;; esac
  if [ "$m" = bulk ]; then  # the diagnostic cells: throughput and round trips only
    run "$c" "$r" bulk-up bulk $PROXY -addr "$T:7001" -dir up -t "$BULK_S"
    run "$c" "$r" bulk-down bulk $PROXY -addr "$T:7001" -dir down -t "$BULK_S"
    run "$c" "$r" rr rr $PROXY -addr "$T:7002" -t 3
    return
  fi
  run "$c" "$r" workload workload $PROXY -base "http://$T:7004" -big 100 -small 500 -par 16
  run "$c" "$r" bulk-up bulk $PROXY -addr "$T:7001" -dir up -t "$BULK_S"
  run "$c" "$r" bulk-down bulk $PROXY -addr "$T:7001" -dir down -t "$BULK_S"
  run "$c" "$r" rr rr $PROXY -addr "$T:7002" -t 3
  run "$c" "$r" httprr httprr $PROXY -url "http://$T:7004/rr" -t 3
  run "$c" "$r" conn conn $PROXY -addr "$T:7003" -t 3 -timeout 5s
  run "$c" "$r" burst burst $PROXY -addr "$T:7003" -n 2000 -c 200 -timeout 5s
}

trap 'lock_release; uncell; kill "$(cat "$SB/logs/bench-server.pid" 2>/dev/null)" 2>/dev/null' EXIT
server
n=${#CELLS[@]}
# LOCK_SCOPE=round (the default): one hold of the lock per round, boots included, released between
# rounds. Other agents' phases held the lock for up to 8 minutes, so a wait per cell cost more than
# the measuring. LOCK_SCOPE=cell holds it only while each cell measures.
LOCK_SCOPE="${LOCK_SCOPE:-round}"
for r in $(seq 1 "$ROUNDS"); do
  [ "$LOCK_SCOPE" = round ] && { lock_acquire; echo "round $r: lock after ${LOCK_WAITED}s ($(date +%T))" >> "$OUT/progress.log"; }
  for i in $(seq 0 $((n - 1))); do
    c="${CELLS[$(( (i + r - 1) % n ))]}"
    echo "== round $r cell $c ($(date +%T), load $(load))" | tee -a "$OUT/progress.log"
    if ! cell "$c"; then
      echo "round $r cell $c: did not come up" | tee -a "$OUT/progress.log"
      echo "{\"cell\":\"$c\",\"round\":$r,\"name\":\"setup\",\"error\":\"did not come up\"}" >> "$OUT/runs.jsonl"
      uncell; continue
    fi
    [ "$LOCK_SCOPE" = cell ] && { lock_acquire; echo "  lock after ${LOCK_WAITED}s" >> "$OUT/progress.log"; }
    measure "$c" "$r" >> "$OUT/progress.log"
    [ "$LOCK_SCOPE" = cell ] && lock_release
    uncell
  done
  [ "$LOCK_SCOPE" = round ] && lock_release
done
