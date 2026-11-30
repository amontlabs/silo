# shellcheck shell=bash
# Helpers to run one benchmark computer: Ubuntu 26.04 arm64 on patched libkrun through
# silo-observe. Sourced; needs B (the scratch folder with img/, key/, bin/gvproxy) and R (this
# research folder). Each computer lives in $B/vm/NAME.

OBS="$R/observer/target/release/silo-observe"

vm_seed() { # DIR: DIR/seed.iso, cloud-init's first boot: user silo with the bench key, sshd on vsock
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
  - path: /etc/systemd/logind.conf.d/silo.conf
    content: |
      [Login]
      HandleRebootKey=poweroff
runcmd:
  - [systemctl, enable, --now, sshd-vsock.socket]
EOT
  printf 'instance-id: bench-%s\nlocal-hostname: bench\n' "$(od -An -N4 -tx4 /dev/urandom | tr -d ' ')" > "$s/meta-data"
  rm -f "$d/seed.iso"
  hdiutil makehybrid -quiet -o "$d/seed.iso" -iso -joliet -default-volume-name cidata "$s"
  rm -rf "$s"
}

vm_net() { # NAME: start gvproxy for it
  local v="$B/vm/$1"
  rm -f "$v/net.sock"
  "$B/bin/gvproxy" -listen-vfkit "unixgram://$v/net.sock" -mtu 1500 -ssh-port -1 -log-file "$v/gvproxy.log" > /dev/null 2>&1 &
  echo $! > "$v/gvproxy.pid"
  for _ in $(seq 50); do [ -S "$v/net.sock" ] && return 0; sleep 0.1; done
  return 1
}

vm_boot() { # NAME ARM [extra silo-observe args...]: start it in the background
  local name="$1" arm="$2"; shift 2
  local v="$B/vm/$name" seed="" net=""
  [ -f "$v/seed.iso" ] && seed="--seed $v/seed.iso"
  [ -S "$v/net.sock" ] && net="--net-sock $v/net.sock"
  rm -f "$v/ssh.sock" "$v/ctl.sock"
  mkdir -p "$v/out"
  # shellcheck disable=SC2086
  "$OBS" --arm "$arm" --kernel "$B/img/Image" --initrd "$B/img/initrd" --disk "$v/disk.raw" $seed $net \
    --ssh-sock "$v/ssh.sock" --ctl-sock "$v/ctl.sock" --out "$v/out" --cpus "${VM_CPUS:-8}" --mem "${VM_MEM:-8192}" "$@" \
    > "$v/out/observe.log" 2>&1 &
  echo $! > "$v/krun.pid"
}

vm_ssh() { # NAME cmd...
  local v="$B/vm/$1"; shift
  ssh -F /dev/null -q -i "$B/key/id" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o ServerAliveInterval=15 \
    -o ControlMaster=auto -o ControlPath="$v/cm.sock" -o ControlPersist=600 \
    -o ProxyCommand="nc -U $v/ssh.sock" silo@bench "$@"
}

vm_wait() { # NAME SECONDS: prints seconds to SSH
  local t0 now; t0=$(date +%s)
  while :; do
    now=$(date +%s)
    [ $((now - t0)) -ge "$2" ] && return 1
    kill -0 "$(cat "$B/vm/$1/krun.pid")" 2>/dev/null || return 1
    vm_ssh "$1" true < /dev/null 2>/dev/null && { echo $((now - t0)); return 0; }
    sleep 1
  done
}

vm_ctl() { # NAME command...: one line to silo-observe's control socket
  local s="$B/vm/$1/ctl.sock"; shift
  python3 -I -c 'import socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.sendall((" ".join(sys.argv[2:]) + "\n").encode())
out = b""
while not out.endswith(b"\n"):
    c = s.recv(1 << 20)
    if not c: break
    out += c
sys.stdout.write(out.decode())' "$s" "$@"
}

vm_stop() { # NAME: power off and wait; kill after 60 s
  local v="$B/vm/$1" p; p="$(cat "$v/krun.pid" 2>/dev/null)"
  vm_ssh "$1" 'sudo systemctl poweroff' < /dev/null > /dev/null 2>&1
  for _ in $(seq 120); do kill -0 "$p" 2>/dev/null || break; sleep 0.5; done
  kill -0 "$p" 2>/dev/null && { kill -9 "$p"; echo "killed"; }
  ssh -O exit -o ControlPath="$v/cm.sock" x 2>/dev/null
  [ -f "$v/gvproxy.pid" ] && kill "$(cat "$v/gvproxy.pid")" 2>/dev/null
  rm -f "$v/gvproxy.pid"
  return 0
}
