# shellcheck shell=bash
# Helpers for one benchmark computer: Ubuntu 26.04 arm64 on libkrun 715c1c98 through sbnet, with
# its network card on gvproxy (any build, any transport) or on nothing. Sourced. Each computer
# lives in $SB/vm/NAME (paths stay short: macOS Unix socket paths must stay under 104 bytes).
SB="${SB:-/tmp/sb2}"
R="${R:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
export TMPDIR="$SB/t"; mkdir -p "$TMPDIR"
KEY="$SB/key/id"

vm_seed() { # DIR: DIR/seed.iso, cloud-init's first boot: user silo with the key, sshd on vsock 22
  local d="$1" s; s="$(mktemp -d "$SB/seed.XXXX")"
  cat > "$s/user-data" <<EOT
#cloud-config
users:
  - name: silo
    shell: /bin/bash
    lock_passwd: true
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    ssh_authorized_keys: ["$(cat "$KEY.pub")"]
ssh_pwauth: false
growpart: {mode: auto, devices: ["/"]}
write_files:
  - path: /etc/systemd/system/sshd-vsock.socket
    content: |
      [Socket]
      ListenStream=vsock::22
      Accept=yes
      [Install]
      WantedBy=sockets.target
  - path: /etc/systemd/system/sshd-vsock@.service
    content: |
      [Service]
      ExecStart=-/usr/sbin/sshd -i
      StandardInput=socket
runcmd:
  - [systemctl, enable, --now, sshd-vsock.socket]
EOT
  printf 'instance-id: nb-%s\nlocal-hostname: nb\n' "$(od -An -N4 -tx4 /dev/urandom | tr -d ' ')" > "$s/meta-data"
  rm -f "$d/seed.iso"
  hdiutil makehybrid -quiet -o "$d/seed.iso" -iso -joliet -default-volume-name cidata "$s"
  rm -rf "$s"
}

# gv_start NAME BIN TRANSPORT MTU [gvproxy flags...]: start gvproxy for computer NAME.
# TRANSPORT: gram (-listen-vfkit unixgram://), stream (-listen-qemu unix://), or fd:N (inherited).
gv_start() {
  local name="$1" bin="$2" tr="$3" mtu="$4"; shift 4
  local v="$SB/vm/$name" l
  mkdir -p "$v"; rm -f "$v/gv.sock"
  case "$tr" in
    gram) l=(-listen-vfkit "unixgram://$v/gv.sock") ;;
    stream) l=(-listen-qemu "unix://$v/gv.sock") ;;
    *) echo "gv_start: transport $tr" >&2; return 1 ;;
  esac
  "$SB/bin/$bin" "${l[@]}" -mtu "$mtu" -ssh-port -1 -log-file "$v/gvproxy.log" "$@" > "$v/gvproxy.out" 2>&1 &
  echo $! > "$v/gvproxy.pid"
  for _ in $(seq 100); do [ -S "$v/gv.sock" ] && return 0; sleep 0.05; done
  echo "gv_start: no socket; $(tail -2 "$v/gvproxy.out")" >&2; return 1
}

gv_stop() { # NAME
  local v="$SB/vm/$1" p
  p="$(cat "$v/gvproxy.pid" 2>/dev/null)" || return 0
  kill "$p" 2>/dev/null; for _ in $(seq 40); do kill -0 "$p" 2>/dev/null || break; sleep 0.05; done
  kill -9 "$p" 2>/dev/null; rm -f "$v/gvproxy.pid"
}

# vm_boot NAME NETSPEC [sbnet args...]: start the computer in the background. NETSPEC is sbnet's
# --net value with the socket relative to the computer's folder (gram, stream), "none", or a
# full sbnet value (gramfd:N). vsock 22 is SSH in; vsock 3128 out is #378's proxy.
vm_boot() {
  local name="$1" net="$2"; shift 2
  local v="$SB/vm/$name" n=()
  case "$net" in
    none) ;;
    gram|stream|gram-raw) n=(--net "$net:$v/gv.sock") ;;
    *) n=(--net "$net") ;;
  esac
  rm -f "$v/ssh.sock"
  local seed=(); [ -f "$v/seed.iso" ] && seed=(--seed "$v/seed.iso")
  "$SB/bin/sbnet" --kernel "$SB/img/Image" --initrd "$SB/img/initrd" --disk "$v/disk.raw" "${seed[@]}" \
    --cpus "${VM_CPUS:-4}" --mem "${VM_MEM:-4096}" --console "$v/console.log" \
    --vsock "22:$v/ssh.sock:listen" --vsock "3128:$v/proxy.sock:connect" "${n[@]}" "$@" > "$v/sbnet.log" 2>&1 &
  echo $! > "$v/krun.pid"
}

vm_ssh() { # NAME cmd...: as silo, over vsock
  local v="$SB/vm/$1"; shift
  ssh -F /dev/null -q -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o ServerAliveInterval=15 -o LogLevel=ERROR \
    -o ControlMaster=auto -o ControlPath="$v/cm.sock" -o ControlPersist=600 \
    -o ProxyCommand="nc -U $v/ssh.sock" silo@nb "$@"
}

vm_wait() { # NAME SECONDS: prints seconds to SSH
  local t0 now; t0=$(python3 -c 'import time; print(time.time())')
  while :; do
    now=$(python3 -c 'import time; print(time.time())')
    python3 -c "import sys; sys.exit(0 if $now - $t0 < $2 else 1)" || return 1
    kill -0 "$(cat "$SB/vm/$1/krun.pid")" 2>/dev/null || return 1
    vm_ssh "$1" true < /dev/null 2>/dev/null && { python3 -c "print(round($now - $t0, 2))"; return 0; }
    sleep 0.3
  done
}

vm_net_ready() { # NAME SECONDS: wait until the computer has an IPv4 address on its card
  local t=0
  while [ "$t" -lt "$(( $2 * 5 ))" ]; do
    vm_ssh "$1" "ip -4 -o addr show scope global | grep -q inet" < /dev/null 2>/dev/null && return 0
    sleep 0.2; t=$((t + 1))
  done
  return 1
}

vm_stop() { # NAME: power off and wait; kill after 30 s; stop its gvproxy
  local v="$SB/vm/$1" p; p="$(cat "$v/krun.pid" 2>/dev/null)"
  vm_ssh "$1" 'sudo systemctl poweroff' < /dev/null > /dev/null 2>&1 || true
  for _ in $(seq 60); do kill -0 "$p" 2>/dev/null || break; sleep 0.5; done
  kill -0 "$p" 2>/dev/null && { kill -9 "$p"; echo "killed $1"; }
  ssh -O exit -o ControlPath="$v/cm.sock" x 2>/dev/null
  gv_stop "$1"
  return 0
}

vm_fresh() { # NAME: a new computer folder with an APFS clone of the prepared base disk
  local v="$SB/vm/$1"
  rm -rf "$v"; mkdir -p "$v"
  cp -c "$SB/vm/base/disk.raw" "$v/disk.raw"
}

load() { sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1}'; }
