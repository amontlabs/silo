#!/bin/bash
# #435 finding 1 on the real stack: root inside loads kmod/shortframe.ko, which hands the virtio
# card frames AF_PACKET refuses (shorter than an Ethernet header, empty, a lone "VFKT"), then the
# link and gvproxy are checked. One fresh computer per build, transport and frame kind.
# usage: frames.sh       after prep-kmod.sh. Writes raw/frames/results.txt. Not timed.
set -o pipefail
. "$(dirname "$0")/vm.sh"
OUT="$R/raw/frames"; mkdir -p "$OUT"; F="$OUT/results.txt"; : > "$F"
CHECK='python3 - <<"P"
import socket, struct, random
def dns():
    q = struct.pack(">HHHHHH", random.randint(0, 65535), 0x100, 1, 0, 0, 0) + b"\x07example\x03com\x00\x00\x01\x00\x01"
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(2)
    try:
        s.sendto(q, ("192.168.127.1", 53)); s.recvfrom(512); return "ok"
    except OSError: return "dead"
def tcp():
    try:
        socket.create_connection(("192.168.127.1", 53), 2).close(); return "ok"
    except OSError: return "dead"
print("udp-dns=" + dns(), "tcp-gateway=" + tcp())
P'

one() { # LABEL BIN TRANSPORT KIND LEN FILL [gvproxy flags]
  local label="$1" bin="$2" tr="$3" kind="$4" len="$5" fill="$6"; shift 6
  local v="$SB/vm/fr"
  rm -rf "$v"; mkdir -p "$v"; cp -c "$SB/vm/kmodbase/disk.raw" "$v/disk.raw"
  gv_start fr "$bin" "$tr" 1500 "$@" || { echo "$label $tr $kind gvproxy-did-not-start" >> "$F"; return; }
  vm_boot fr "$tr"
  vm_wait fr 60 > /dev/null && vm_net_ready fr 20 || { echo "$label $tr $kind no-boot" >> "$F"; vm_stop fr > /dev/null; return; }
  local before after load gv vmm
  before="$(vm_ssh fr "$CHECK" < /dev/null 2>&1 | tail -1)"
  load="$(vm_ssh fr "sudo insmod ~/kmod/shortframe.ko dev=eth0 len=$len fill=$fill count=3 2>&1; sudo dmesg | grep shortframe | tail -1" < /dev/null 2>&1 | tail -1 | sed 's/.*shortframe: //')"
  sleep 1.5
  after="$(vm_ssh fr "$CHECK" < /dev/null 2>&1 | tail -1)"
  sleep 3
  local later; later="$(vm_ssh fr "$CHECK" < /dev/null 2>&1 | tail -1)"
  gv="$(kill -0 "$(cat "$v/gvproxy.pid")" 2> /dev/null && echo alive || echo exited)"
  vmm="$(kill -0 "$(cat "$v/krun.pid")" 2> /dev/null && echo alive || echo exited)"
  echo "$label $tr $kind | before: $before | module: $load | after: $after | 5 s later: $later | gvproxy $gv | vmm $vmm" >> "$F"
  grep -i -E "panic|invalid|short|error" "$v/gvproxy.out" "$v/gvproxy.log" "$v/sbnet.log" 2> /dev/null \
    | grep -v -i "dial\|icmp\|CreateEndpoint\|closed network" | head -3 | cut -c1-240 | sed "s|^|    $label $tr $kind: |" >> "$F"
  vm_stop fr > /dev/null; rm -rf "$v"
}

pgrep -f "nb serve -bulk 127.0.0.1:7001" > /dev/null || true
for b in "stock gvproxy-stock" "stocknow gvproxy-stocknow" "series gvproxy-series -sealed" "seriesnow gvproxy-seriesnow -sealed"; do
  read -r -a a <<< "$b"
  for k in "len4 4 ABCD" "vfkt 4 VFKT" "len13 13 ABCDEFGHIJKLM" "empty 0 x"; do
    read -r kind len fill <<< "$k"
    one "${a[0]}" "${a[1]}" gram "$kind" "$len" "$fill" "${a[@]:2}"
  done
done
for k in "len4 4 ABCD" "empty 0 x"; do
  read -r kind len fill <<< "$k"
  one series gvproxy-series stream "$kind" "$len" "$fill" -sealed
  one seriesnow gvproxy-seriesnow stream "$kind" "$len" "$fill" -sealed
done
cat "$F"
