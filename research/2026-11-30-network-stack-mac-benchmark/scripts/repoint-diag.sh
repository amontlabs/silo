#!/bin/bash
# Why re-pointing libkrun's datagram socket at a new gvproxy does not bring the link back on this
# Mac: one restart under the helper's "repoint" way, with gvproxy logging every frame (-debug) and
# tcpdump in the computer, then which side still sees the other's frames. Not timed.
. "$(dirname "$0")/vm.sh"
OUT="$R/raw/restart/repoint-diag.txt"; v="$SB/vm/rd"
vm_fresh rd
python3 "$R/scripts/linkhelper.py" repoint "$v" "$SB/bin/gvproxy-series" 1500 -- -debug \
  -no-gateway-api -outbound-deny 10.0.0.0/8,172.16.0.0/12,100.64.0.0/10,169.254.0.0/16 -- \
  "$SB/bin/sbnet" --kernel "$SB/img/Image" --initrd "$SB/img/initrd" --cpus 4 --mem 4096 --disk "$v/disk.raw" \
  --console "$v/console.log" --vsock "22:$v/ssh.sock:listen" > "$v/helper.log" 2>&1 &
echo $! > "$v/helper.pid"; sleep 0.5
vm_wait rd 90 > /dev/null; vm_net_ready rd 30
{
  echo "# before: $(vm_ssh rd 'ping -c 2 -W 1 192.168.127.1 | grep received' < /dev/null)"
  vm_ssh rd 'sudo sh -c "tcpdump -i eth0 -nn -c 400 -w /tmp/r.pcap > /dev/null 2>&1 &"' < /dev/null
  echo restart > "$v/ctl"; sleep 3
  n0="$(grep -c 'SrcMAC=5a:94:ef:e4:0c:ee' "$v/gvproxy.log")"
  echo "# after the re-point: $(vm_ssh rd 'ping -c 3 -W 1 192.168.127.1 2>&1 | grep -E "received|Unreachable" | head -1' < /dev/null)"
  sleep 1; n1="$(grep -c 'SrcMAC=5a:94:ef:e4:0c:ee' "$v/gvproxy.log")"
  echo "frames from the computer logged by the new gvproxy during the pings: $((n1 - n0))"
  echo "frames from gvproxy (src 5a:94:ef:e4:0c:dd) the computer received after the restart: $(vm_ssh rd 'sudo pkill tcpdump; sleep 0.5; sudo tcpdump -nn -e -r /tmp/r.pcap 2>/dev/null | grep -c "5a:94:ef:e4:0c:dd >"' < /dev/null)"
  echo "frames the computer sent after the restart: $(vm_ssh rd 'sudo tcpdump -nn -e -r /tmp/r.pcap 2>/dev/null | grep -c "5a:94:ef:e4:0c:ee >"' < /dev/null)"
  echo "computer's eth0 counters: $(vm_ssh rd 'ip -s link show eth0 | tr -s " " | tr "\n" " "' < /dev/null)"
  echo "helper: $(tr '\n' ' ' < "$v/link.log")"
  grep -v -E 'PACKET|Layer' "$v/gvproxy.log" | tail -5 | cut -c1-200
} > "$OUT" 2>&1
kill "$(cat "$v/helper.pid")" 2> /dev/null; sleep 0.5; vm_stop rd > /dev/null; rm -rf "$v"
cat "$OUT"
