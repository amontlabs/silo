#!/bin/bash
# The largest MTU that works end to end on this Mac, per transport: gvproxy -mtu N, the computer's
# eth0 set to N, a ping of N-28 bytes with don't-fragment to the gateway, and 2 s of bulk TCP each
# way. Functional, not timed. Writes raw/mtu/results.txt.
. "$(dirname "$0")/vm.sh"
OUT="$R/raw/mtu"; mkdir -p "$OUT"; F="$OUT/results.txt"; : > "$F"
DENY=(-no-gateway-api -outbound-deny 10.0.0.0/8,172.16.0.0/12,100.64.0.0/10,169.254.0.0/16)
for tr in gram stream; do
  for mtu in 16384 65520 65535 65536; do
    vm_fresh mt
    if ! gv_start mt gvproxy-series "$tr" "$mtu" "${DENY[@]}" 2> "$SB/vm/mt/err"; then
      echo "$tr $mtu: gvproxy refused: $(head -c 160 "$SB/vm/mt/gvproxy.out")" >> "$F"; rm -rf "$SB/vm/mt"; continue
    fi
    vm_boot mt "$tr"; vm_wait mt 90 > /dev/null; vm_net_ready mt 30
    vm_ssh mt 'cat > /tmp/nb && chmod 755 /tmp/nb' < "$SB/bin/nb-linux"
    r="$(vm_ssh mt "ip link show eth0 | grep -o 'mtu [0-9]*' | head -1; sudo ip link set eth0 mtu $mtu 2>&1 && ip link show eth0 | grep -o 'mtu [0-9]*' | head -1; ping -c 2 -W 2 -M do -s $((mtu - 28)) 192.168.127.1 2>&1 | grep -E 'received|error|too long' | head -1; timeout 15 /tmp/nb bulk -addr 192.168.127.254:7001 -dir up -t 2 | cut -c1-60; timeout 15 /tmp/nb bulk -addr 192.168.127.254:7001 -dir down -t 2 | cut -c1-60" < /dev/null 2>&1 | tr '\n' ' ')"
    echo "$tr $mtu: $r" >> "$F"
    vm_stop mt > /dev/null; rm -rf "$SB/vm/mt"
  done
done
cat "$F"
