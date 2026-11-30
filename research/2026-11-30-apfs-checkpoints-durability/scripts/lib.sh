# shellcheck shell=bash
# Sourced by every script of this study. B is the scratch folder (img/, key/, bin/, vm/), R this
# research folder. Unix socket paths must stay under 104 bytes, hence a short B.
B="${B:-/tmp/sb4}"
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CK="$R/launcher/target/release/silo-ckpt"
LOCK=/tmp/silo-bench-measure.lock
LOCK_HELD=0
HEAVY="^$B/bin/fragbench (fill|frag) "

# --- the measuring lock: other agents time their loops on this Mac too ---------------------------
# lock_acquire WHAT: atomic mkdir; a lock whose owner PID is gone is taken over. Logs the wait and
# the load average to $LOCKLOG.
lock_acquire() {
  local t0 owner pid
  if [ "${NOLOCK:-0}" = 1 ]; then echo "$(date +%s) no lock taken (functional run) for $1" >> "${LOCKLOG:-/dev/null}"; return; fi
  t0=$(date +%s)
  while ! mkdir "$LOCK" 2>/dev/null; do
    owner="$(cat "$LOCK/owner" 2>/dev/null)"
    pid="$(printf '%s' "$owner" | grep -oE '[0-9]+' | head -1)"
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      echo "$(date +%s) stale lock of pid $pid ($owner) removed" >> "${LOCKLOG:-/dev/null}"
      rm -rf "$LOCK"
      continue
    fi
    sleep 0.05
  done
  echo "$$ sb4 $1" > "$LOCK/owner"
  LOCK_HELD=1
  # This study's own untimed heavy I/O (prep-levels.sh) stops while it measures.
  if pkill -STOP -f "$HEAVY" 2>/dev/null; then sleep 2; echo "$(date +%s) own fragmenting stopped" >> "${LOCKLOG:-/dev/null}"; fi
  echo "$(date +%s) acquired after $(( $(date +%s) - t0 )) s for $1, loadavg $(sysctl -n vm.loadavg)" >> "${LOCKLOG:-/dev/null}"
}
lock_release() {
  if [ "$LOCK_HELD" = 1 ]; then
    pkill -CONT -f "$HEAVY" 2>/dev/null
    rm -rf "$LOCK"
    LOCK_HELD=0
    echo "$(date +%s) released, loadavg $(sysctl -n vm.loadavg)" >> "${LOCKLOG:-/dev/null}"
  fi
}
loadavg() { sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1}'; }

# --- one computer: Ubuntu 26.04 arm64 on patched libkrun through silo-ckpt ------------------------
vm_seed() { # DIR: DIR/seed.iso, cloud-init's first boot: user silo with the key, sshd on vsock
  local d="$1" s; s="$(mktemp -d "$B/seed.XXXX")"
  cat > "$s/user-data" <<EOT
#cloud-config
users:
  - name: silo
    shell: /bin/bash
    lock_passwd: true
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    ssh_authorized_keys: ["$(cat "$B/key/id.pub")"]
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
  printf 'instance-id: sb4-%s\nlocal-hostname: sb4\n' "$(od -An -N4 -tx4 /dev/urandom | tr -d ' ')" > "$s/meta-data"
  rm -f "$d/seed.iso"
  hdiutil makehybrid -quiet -o "$d/seed.iso" -iso -joliet -default-volume-name cidata "$s"
  rm -rf "$s"
}

vm_net() { # NAME: gvproxy for it (its pid in gvproxy.pid)
  local v="$B/vm/$1"
  rm -f "$v/net.sock"
  "$B/bin/gvproxy" -listen-vfkit "unixgram://$v/net.sock" -mtu 1500 -ssh-port -1 -log-file "$v/gvproxy.log" > /dev/null 2>&1 &
  echo $! > "$v/gvproxy.pid"
  for _ in $(seq 50); do [ -S "$v/net.sock" ] && return 0; sleep 0.1; done
  return 1
}

vm_boot() { # NAME ARM [extra silo-ckpt args...]: start it in the background
  local name="$1" arm="$2"; shift 2
  local v="$B/vm/$name" seed="" net=""
  [ -f "$v/seed.iso" ] && seed="--seed $v/seed.iso"
  [ -S "$v/net.sock" ] && net="--net-sock $v/net.sock"
  rm -f "$v/ssh.sock" "$v/ctl.sock"
  mkdir -p "$v/out"
  # shellcheck disable=SC2086
  "$CK" --arm "$arm" --kernel "$B/img/Image" --initrd "$B/img/initrd" --disk "$v/disk.raw" $seed $net \
    --ssh-sock "$v/ssh.sock" --ctl-sock "$v/ctl.sock" --out "$v/out" --cpus "${VM_CPUS:-4}" --mem "${VM_MEM:-4096}" "$@" \
    > "$v/out/launcher.log" 2>&1 &
  echo $! > "$v/krun.pid"
}

vm_ssh() { # NAME cmd...
  local v="$B/vm/$1"; shift
  ssh -F /dev/null -q -i "$B/key/id" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o ServerAliveInterval=15 \
    -o ControlMaster=auto -o ControlPath="$v/cm.sock" -o ControlPersist=600 \
    -o ProxyCommand="nc -U $v/ssh.sock" silo@sb4 "$@"
}

vm_ssh_plain() { # NAME cmd...: an SSH connection of its own, no shared master
  local v="$B/vm/$1"; shift
  ssh -F /dev/null -q -i "$B/key/id" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o ServerAliveInterval=5 \
    -o ProxyCommand="nc -U $v/ssh.sock" silo@sb4 "$@"
}

vm_wait() { # NAME SECONDS: prints seconds to SSH
  local t0 now pid; t0=$(date +%s)
  pid="$(cat "$B/vm/$1/krun.pid" 2>/dev/null)"
  while :; do
    now=$(date +%s)
    [ $((now - t0)) -ge "$2" ] && return 1
    [ -n "$pid" ] && { kill -0 "$pid" 2>/dev/null || return 1; }
    vm_ssh "$1" true < /dev/null 2>/dev/null && { echo $((now - t0)); return 0; }
    sleep 1
  done
}

vm_ctl() { # NAME command...: one line to silo-ckpt's control socket, one line back
  python3 -I "$R/scripts/ctl.py" "$B/vm/$1/ctl.sock" "${@:2}"
}

vm_stop() { # NAME: power off and wait; kill after 60 s
  local v="$B/vm/$1" p; p="$(cat "$v/krun.pid" 2>/dev/null)"
  vm_ssh "$1" 'sudo systemctl poweroff' < /dev/null > /dev/null 2>&1 || true
  for _ in $(seq 120); do kill -0 "$p" 2>/dev/null || break; sleep 0.5; done
  kill -0 "$p" 2>/dev/null && { kill -9 "$p"; echo "killed"; }
  ssh -O exit -o ControlPath="$v/cm.sock" x 2>/dev/null
  [ -f "$v/gvproxy.pid" ] && kill "$(cat "$v/gvproxy.pid")" 2>/dev/null
  rm -f "$v/gvproxy.pid"
  return 0
}

alloc_bytes() { echo $(( $(stat -f %b "$1") * 512 )); } # what the file holds on the volume
