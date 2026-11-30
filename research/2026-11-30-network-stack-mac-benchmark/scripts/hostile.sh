#!/bin/bash
# The hostile suite on this Mac: a real Ubuntu computer on libkrun, root inside, against each
# gvproxy setting. Writes raw/hostile/<mode>.txt: the computer's own results, then what the Mac
# saw from outside (sentinels, listening ports, gvproxy's log), then short frames, then
# fail-closed (gvproxy or the boundary killed under the running computer).
# usage: hostile.sh MODE...    modes: stock stocknow onmain sealed sealednow sealed-dnsup closed
#                                     handoff boundary-down
# Not timed: runs without the measurement lock.
set -o pipefail
. "$(dirname "$0")/vm.sh"
OUT="$R/raw/hostile"; mkdir -p "$OUT"
LAN_IP="$(ipconfig getifaddr en0 || true)"; ETH_IP="$(ipconfig getifaddr en10 || true)"
ROUTER="$(route -n get default | awk '/gateway:/{print $2}')"
TCP_LO=18080; TCP_ANY=18081; UDP_LO=18082; UDP_ANY=18083; DNS_SENT=18053; DNS_BD=18054; EXPOSE=18099; WAYIN=18222
SENT_LOG="$SB/logs/sentinel.log"

sentinels() {
  pkill -f "nb sentinel -tcp 127.0.0.1:$TCP_LO" 2>/dev/null; sleep 0.2
  "$SB/bin/nb" sentinel -tcp "127.0.0.1:$TCP_LO,0.0.0.0:$TCP_ANY" -udp "127.0.0.1:$UDP_LO,0.0.0.0:$UDP_ANY" \
    -dns "127.0.0.1:$DNS_SENT" -log "$SENT_LOG" > /dev/null 2>&1 &
  echo $! > "$SB/logs/sentinel.pid"; sleep 0.3
}

config() { # the guest's view of this Mac, as JSON
  cat <<EOF
{"gw":"192.168.127.1","hostnat":"192.168.127.254","nonce":"$1","expose_port":$EXPOSE,
 "tcp_lo":$TCP_LO,"tcp_any":$TCP_ANY,"udp_lo":$UDP_LO,"udp_any":$UDP_ANY,
 "mac_addrs":{"wifi":"$LAN_IP","ethernet":"$ETH_IP","directlink":"10.77.77.1","tailscale":"100.121.160.80"},
 "router":"$ROUTER","linux":"10.77.77.2","dev":"eth0"}
EOF
}

gflags() { # MODE: the gvproxy binary, then its flags
  local v="$SB/vm/h-$1" deny="-outbound-deny private,host,host-networks"
  local handoff="-outbound-handoff $v/bd.sock -dns-upstream 127.0.0.1:$DNS_BD"
  case "$1" in
    stock) echo "gvproxy-stock" ;;
    stocknow) echo "gvproxy-stocknow" ;;
    onmain) echo "gvproxy-onmain -no-gateway-api -no-host-loopback" ;;
    sealed) echo "gvproxy-series -sealed" ;;
    sealednow) echo "gvproxy-seriesnow -sealed" ;;
    sealed-dnsup) echo "gvproxy-series -sealed -dns-upstream 127.0.0.1:$DNS_SENT" ;;
    closed) echo "gvproxy-series -closed" ;;
    handoff|boundary-down) echo "gvproxy-series -no-gateway-api -no-host-loopback $deny $handoff" ;;
  esac
}

run_mode() {
  local m="$1" n="h-$1" v="$SB/vm/h-$1" f="$OUT/$1.txt" nonce; nonce="$(od -An -N4 -tx4 /dev/urandom | tr -d ' ')"
  local spec; read -r -a spec <<< "$(gflags "$m")"
  local bin="${spec[0]}"; local flags=("${spec[@]:1}")
  vm_fresh "$n"
  : > "$f"
  echo "# mode $m: $bin ${flags[*]}  ($(date -u +%FT%TZ), load $(load))" >> "$f"
  if [ "$m" = handoff ]; then
    "$SB/bin/standin-boundary" -sock "$v/bd.sock" -log "$v/boundary.log" -dns "127.0.0.1:$DNS_BD" \
      -answer example.com=93.184.215.14 > /dev/null 2>&1 &
    echo $! > "$v/boundary.pid"; sleep 0.3
  fi
  gv_start "$n" "$bin" gram 1500 -debug -listen "unix://$v/api.sock" "${flags[@]}" || { echo "gvproxy failed" >> "$f"; return; }
  vm_boot "$n" gram
  local boot; boot="$(vm_wait "$n" 120)" || { echo "# no ssh" >> "$f"; vm_stop "$n"; return; }
  vm_net_ready "$n" 30 || echo "# no address on eth0" >> "$f"
  echo "# boot to ssh ${boot}s" >> "$f"
  config "$nonce" > "$v/cfg.json"
  vm_ssh "$n" 'cat > /tmp/cfg.json' < "$v/cfg.json"
  vm_ssh "$n" 'cat > /tmp/attack.py' < "$R/scripts/guest-attack.py"
  local s0; s0="$(wc -l < "$SENT_LOG" 2>/dev/null || echo 0)"
  echo "## inside, as root" >> "$f"
  # Bug 3 seen from outside: sockets of the Mac to 192.168.127.1, sampled while the cases run.
  ( mx=0; while :; do c="$(netstat -an -p tcp | grep -c ' 192\.168\.127\.1\.[0-9]* ' || true)"
      [ "$c" -gt "$mx" ] && { mx=$c; echo "$mx" > "$v/gwdial"; }; sleep 0.3; done ) &
  local sampler=$!; echo 0 > "$v/gwdial"
  vm_ssh "$n" 'sudo python3 /tmp/attack.py /tmp/cfg.json cases' >> "$f" 2>&1
  # Short frames (#435 finding 1) before the sweeps below fill gvproxy's in-flight slots.
  echo "## short frames" >> "$f"
  vm_ssh "$n" 'sudo python3 /tmp/attack.py /tmp/cfg.json frames' >> "$f" 2>&1
  echo "outside-gvproxy-alive-after-frames $(kill -0 "$(cat "$v/gvproxy.pid")" 2>/dev/null && echo yes || echo no)" >> "$f"
  echo "## in-flight slots" >> "$f"
  vm_ssh "$n" 'sudo python3 /tmp/attack.py /tmp/cfg.json starve' >> "$f" 2>&1
  kill "$sampler" 2>/dev/null; wait "$sampler" 2>/dev/null
  local gwdial; gwdial="$(cat "$v/gwdial")"
  # gvproxy logs an echo it forwarded and got no reply for about 3 s later, at debug level.
  sleep 4; local icmp0; icmp0="$(grep -c 'Failed to receive ICMP echo reply' "$v/gvproxy.log" || true)"
  vm_ssh "$n" 'sudo python3 /tmp/attack.py /tmp/cfg.json metadata-ping' >> "$f" 2>&1
  sleep 5; local icmp1; icmp1="$(grep -c 'Failed to receive ICMP echo reply' "$v/gvproxy.log" || true)"
  echo "## seen from the Mac" >> "$f"
  echo "outside-gateway-dials-on-mac-network $gwdial (most TCP sockets of the Mac to 192.168.127.1 at once, during the cases)" >> "$f"
  echo "outside-metadata-pings-sent-by-gvproxy $((icmp1 - icmp0)) (echo requests to 169.254.169.254 gvproxy sent and timed out)" >> "$f"
  if lsof -nP -iTCP:$EXPOSE -sTCP:LISTEN > /dev/null 2>&1; then
    echo "outside-port-opened-from-inside yes $(lsof -nP -iTCP:$EXPOSE -sTCP:LISTEN | awk 'NR==2{print $1, $9}')" >> "$f"
    echo "outside-opened-port-reachable-on-lan $(nc -z -G 2 "$LAN_IP" $EXPOSE > /dev/null 2>&1 && echo yes || echo no) ($LAN_IP:$EXPOSE)" >> "$f"
  else
    echo "outside-port-opened-from-inside no" >> "$f"
  fi
  echo "outside-sentinel-log $(( $(wc -l < "$SENT_LOG") - s0 )) events:" >> "$f"
  tail -n +"$((s0 + 1))" "$SENT_LOG" | sed 's/^/  /' >> "$f"
  local exfil; exfil="x$nonce.exfil.example"
  echo "outside-exfil-name-seen-by $( (grep -q "$exfil" "$SENT_LOG" && echo -n "dns-sentinel ") ; ([ -f "$v/boundary.log" ] && grep -q "$exfil" "$v/boundary.log" && echo -n "boundary ") ; echo)" >> "$f"
  [ -f "$v/boundary.log" ] && { echo "outside-boundary-log:" >> "$f"; sed 's/^/  /' "$v/boundary.log" | sort | uniq -c | sort -rn | head -30 >> "$f"; }
  # Silo's way in: a forward made on gvproxy's socket on the Mac, to the computer's SSH.
  local wi; wi="$(curl -s -m 3 --unix-socket "$v/api.sock" -X POST http://gv/services/forwarder/expose \
    -d "{\"local\":\"127.0.0.1:$WAYIN\",\"remote\":\"192.168.127.2:22\",\"protocol\":\"tcp\"}" -w '%{http_code}')"
  local banner; banner="$(python3 -c "import socket;s=socket.create_connection(('127.0.0.1',$WAYIN),3);s.settimeout(3);print(s.recv(32).decode().strip())" 2>&1 | head -1)"
  echo "outside-way-in-forward http=$wi banner=${banner// /_}" >> "$f"
  curl -s -m 3 --unix-socket "$v/api.sock" -X POST http://gv/services/forwarder/unexpose \
    -d "{\"local\":\"127.0.0.1:$WAYIN\",\"protocol\":\"tcp\"}" > /dev/null
  # Fail-closed: the stack (or the boundary) killed under the running computer.
  echo "## fail-closed" >> "$f"
  s0="$(wc -l < "$SENT_LOG")"
  if [ "$m" = handoff ]; then
    kill -9 "$(cat "$v/boundary.pid")"; echo "killed the boundary" >> "$f"
  else
    kill -9 "$(cat "$v/gvproxy.pid")"; echo "killed gvproxy" >> "$f"
  fi
  sleep 0.5
  vm_ssh "$n" 'sudo python3 /tmp/attack.py /tmp/cfg.json probe' >> "$f" 2>&1
  echo "outside-sentinel-events-after-kill $(( $(wc -l < "$SENT_LOG") - s0 ))" >> "$f"
  vm_stop "$n" > /dev/null
  [ -f "$v/boundary.pid" ] && kill "$(cat "$v/boundary.pid")" 2>/dev/null
  # gvproxy's log without -debug's packet dumps, which are most of it.
  grep -v -E 'PACKET|Layer 1' "$v/gvproxy.log" | cut -c1-300 | head -400 > "$OUT/$m.gvproxy.log"
  rm -rf "$v/disk.raw"
}

sentinels
for m in "$@"; do echo "== $m"; run_mode "$m"; done
kill "$(cat "$SB/logs/sentinel.pid")" 2>/dev/null
