#!/bin/bash
# Where the time goes: macOS `sample` on gvproxy and on the VMM (sbnet: libkrun and the vCPUs)
# for 4 s in the middle of an 8 s bulk transfer each way, at MTU 1500 and 65520, over the
# datagram and the stream transport. Holds the measurement lock once, for all four computers. Writes raw/profile/<mtu>-<dir>-{gvproxy,vmm}.txt.gz and a
# summary of the heaviest frames.
set -o pipefail
. "$(dirname "$0")/vm.sh"
. "$(dirname "$0")/lock.sh"
OUT="$R/raw/profile"; mkdir -p "$OUT"
DENY=(-no-gateway-api -outbound-deny 10.0.0.0/8,172.16.0.0/12,100.64.0.0/10,169.254.0.0/16)
pgrep -f "nb serve -bulk 127.0.0.1:7001" > /dev/null || { "$SB/bin/nb" serve -bulk 127.0.0.1:7001 \
  -rr 127.0.0.1:7002 -conn 127.0.0.1:7003 -http 127.0.0.1:7004 > /dev/null 2>&1 & }
trap 'lock_release; vm_stop pf > /dev/null 2>&1; rm -rf "$SB/vm/pf"' EXIT
lock_acquire; echo "lock after ${LOCK_WAITED}s ($(date +%T))"
for tr in ${TRANSPORTS:-gram stream}; do
for mtu in 1500 65520; do
  vm_fresh pf; gv_start pf gvproxy-series "$tr" "$mtu" "${DENY[@]}"; vm_boot pf "$tr"
  vm_wait pf 90 > /dev/null; vm_net_ready pf 30; vm_ssh pf "sudo ip link set eth0 mtu $mtu" < /dev/null
  vm_ssh pf 'cat > /tmp/nb && chmod 755 /tmp/nb' < "$SB/bin/nb-linux"
  gp="$(cat "$SB/vm/pf/gvproxy.pid")"; kp="$(cat "$SB/vm/pf/krun.pid")"
  for dir in up down; do
    vm_ssh pf "/tmp/nb bulk -addr 192.168.127.254:7001 -dir $dir -t 8" < /dev/null > "$OUT/$tr-$mtu-$dir.bulk.json" &
    b=$!; sleep 2
    sample "$gp" 4 -mayDie -file "$OUT/$tr-$mtu-$dir-gvproxy.txt" > /dev/null 2>&1 &
    s1=$!
    sample "$kp" 4 -mayDie -file "$OUT/$tr-$mtu-$dir-vmm.txt" > /dev/null 2>&1 &
    s2=$!
    # Only these three: a bare wait would also wait for the bench server started above.
    wait "$b" "$s1" "$s2"
    echo "$tr mtu $mtu $dir: $(cut -c1-90 "$OUT/$tr-$mtu-$dir.bulk.json")"
  done
  vm_stop pf > /dev/null; rm -rf "$SB/vm/pf"
done
done
lock_release
for f in "$OUT"/*-gvproxy.txt "$OUT"/*-vmm.txt; do
  [ -f "$f" ] || continue
  { echo "== $(basename "$f")"; sed -n '/Sort by top of stack/,/Binary Images/p' "$f" | head -28; } >> "$OUT/top-of-stack.txt"
  gzip -f "$f"
done
