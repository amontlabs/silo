#!/bin/bash
# gvproxy killed (SIGKILL) and started again 1 s later, three times, under a running computer, for
# each way of holding the computer's end of the link. The computer probes all along
# (guest-probe.py). Writes raw/restart/<way>.jsonl: the probe's lines and the Mac's kill and start
# times, all epoch seconds.
# usage: restart.sh WAY...   ways: direct-gram direct-stream pair repoint pair-nobufs
# Not timed against other cells: an outage is measured in hundreds of milliseconds.
set -o pipefail
. "$(dirname "$0")/vm.sh"
OUT="$R/raw/restart"; mkdir -p "$OUT"
DENY=(-no-gateway-api -outbound-deny 10.0.0.0/8,172.16.0.0/12,100.64.0.0/10,169.254.0.0/16)
now() { python3 -c 'import time; print(f"{time.time():.3f}")'; }
SBARGS=("$SB/bin/sbnet" --kernel "$SB/img/Image" --initrd "$SB/img/initrd" --cpus 4 --mem 4096)

one() {
  local way="$1" v="$SB/vm/rs" f="$OUT/$1.jsonl"
  vm_fresh rs; : > "$f"
  case "$way" in
    direct-gram) gv_start rs gvproxy-series gram 1500 "${DENY[@]}"; vm_boot rs gram ;;
    direct-stream) gv_start rs gvproxy-series stream 1500 "${DENY[@]}"; vm_boot rs stream ;;
    pair|repoint|pair-nobufs)
      local mode="${way%-nobufs}" bin=gvproxy-series nob=()
      [ "$mode" = pair ] && bin=gvproxy-series-fd
      [ "$way" = pair-nobufs ] && nob=(--no-bufs)
      python3 "$R/scripts/linkhelper.py" "$mode" "$v" "$SB/bin/$bin" 1500 "${nob[@]}" -- "${DENY[@]}" -- \
        "${SBARGS[@]}" --disk "$v/disk.raw" --console "$v/console.log" \
        --vsock "22:$v/ssh.sock:listen" > "$v/helper.log" 2>&1 &
      echo $! > "$v/helper.pid"; sleep 0.5 ;;
  esac
  vm_wait rs 90 > /dev/null || { echo '{"error":"no ssh"}' >> "$f"; return; }
  vm_net_ready rs 30 || echo '{"error":"no address"}' >> "$f"
  vm_ssh rs 'cat > /tmp/probe.py' < "$R/scripts/guest-probe.py"
  vm_ssh rs 'python3 /tmp/probe.py 192.168.127.254 7003 7002 44' > "$v/probe.out" 2>&1 &
  local sp=$!
  sleep 5
  for i in 1 2 3; do
    echo "{\"kind\":\"mac\",\"event\":\"kill\",\"n\":$i,\"t\":$(now)}" >> "$f"
    if [ -f "$v/helper.pid" ]; then
      echo restart > "$v/ctl"   # the helper kills gvproxy, waits 1 s, starts it again
      sleep 1.2
    else
      kill -9 "$(cat "$v/gvproxy.pid")"; sleep 1
      local p; p="$(cat "$v/gvproxy.pid")"
      case "$way" in
        direct-gram) gv_start rs gvproxy-series gram 1500 "${DENY[@]}" ;;
        direct-stream) gv_start rs gvproxy-series stream 1500 "${DENY[@]}" ;;
      esac
    fi
    echo "{\"kind\":\"mac\",\"event\":\"started\",\"n\":$i,\"t\":$(now)}" >> "$f"
    sleep 11
  done
  wait "$sp"
  cat "$v/probe.out" >> "$f"
  # After the restarts: does the link still carry bulk traffic (frames up to 64 KB with TSO)?
  vm_ssh rs 'cat > /tmp/nb && chmod 755 /tmp/nb' < "$SB/bin/nb-linux"
  for dir in up down; do
    echo "{\"kind\":\"bulk-after\",\"dir\":\"$dir\",\"r\":$(vm_ssh rs "timeout 20 /tmp/nb bulk -addr 192.168.127.254:7001 -dir $dir -t 2" < /dev/null 2>&1 | tail -1 | python3 -c 'import json,sys; l=sys.stdin.read().strip(); print(json.dumps(l[:200]))')}" >> "$f"
  done
  [ -f "$v/link.log" ] && sed 's/^/# helper: /' "$v/link.log" >> "$f"
  grep -i -E "error|panic|warn" "$v/sbnet.log" "$v/helper.log" 2>/dev/null | sort | uniq -c | sort -rn | head -5 | sed 's/^/# vmm: /' >> "$f"
  if [ -f "$v/helper.pid" ]; then kill "$(cat "$v/helper.pid")" 2>/dev/null; sleep 0.5; fi
  vm_stop rs > /dev/null
  rm -rf "$v"
}

pgrep -f "nb serve -bulk 127.0.0.1:7001" > /dev/null || { "$SB/bin/nb" serve -bulk 127.0.0.1:7001 \
  -rr 127.0.0.1:7002 -conn 127.0.0.1:7003 -http 127.0.0.1:7004 > /dev/null 2>&1 & }
for w in "$@"; do echo "== $w"; one "$w"; done
