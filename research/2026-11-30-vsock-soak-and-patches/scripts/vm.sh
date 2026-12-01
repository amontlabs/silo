# shellcheck shell=bash
# One soak computer: Ubuntu 26.04 arm64 booted by soak-helper (libkrun's C interface) from
# B=/tmp/silo-r1-vsock. Sourced; needs R (this research folder). Each computer lives in
# $B/vm/NAME: disk.raw, seed.iso, ssh.sock, v5000.sock..v5004.sock, ctl.sock, net.sock,
# helper.log, helper.pid. HELPER picks the helper build (stock libkrun or Silo's stack).

B="${B:-/tmp/silo-r1-vsock}"
HELPER="${HELPER:-$B/soak-base/bin/soak-helper}"
GVPROXY="${GVPROXY:-$B/bin/gvproxy-stock}"
KEY="$B/key/id"

vm_seed() { # DIR: DIR/seed.iso for cloud-init's first boot
  local d="$1" s; s="$(mktemp -d "$B/seed.XXXX")"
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
  - path: /etc/systemd/logind.conf.d/silo.conf
    content: |
      [Login]
      HandleRebootKey=poweroff
  - path: /usr/local/bin/vsock-test-server
    permissions: "0755"
    encoding: b64
    content: $(base64 < "$R/scripts/guest-vsock-server.py" | tr -d '\n')
  - path: /etc/systemd/system/vsock-test.service
    content: |
      [Unit]
      Description=The raw vsock soak's guest server
      [Service]
      ExecStart=/usr/local/bin/vsock-test-server
      Restart=always
      [Install]
      WantedBy=multi-user.target
runcmd:
  - [systemctl, enable, --now, sshd-vsock.socket, vsock-test.service]
EOT
  printf 'instance-id: soak-%s\nlocal-hostname: soak\n' "$(od -An -N4 -tx4 /dev/urandom | tr -d ' ')" > "$s/meta-data"
  rm -f "$d/seed.iso"
  hdiutil makehybrid -quiet -o "$d/seed.iso" -iso -joliet -default-volume-name cidata "$s"
  rm -rf "$s"
}

vm_net() { # NAME: start gvproxy for it on a unixgram socket
  local v="$B/vm/$1"
  rm -f "$v/net.sock"
  "$GVPROXY" -listen-vfkit "unixgram://$v/net.sock" -mtu 1500 -ssh-port -1 -log-file "$v/gvproxy.log" > /dev/null 2>&1 &
  echo $! > "$v/gvproxy.pid"
  for _ in $(seq 50); do [ -S "$v/net.sock" ] && return 0; sleep 0.1; done
  return 1
}

vm_boot() { # NAME [extra soak-helper args...]: start it in the background
  local name="$1"; shift
  local v="$B/vm/$name" seed="" net="" p ports=""
  [ -f "$v/seed.iso" ] && seed="--seed $v/seed.iso"
  [ -S "$v/net.sock" ] && net="--net-sock $v/net.sock"
  rm -f "$v/ssh.sock" "$v/ctl.sock" "$v"/v50*.sock
  for p in 5000 5001 5002 5003 5004; do ports="$ports --vsock-port $p:$v/v$p.sock"; done
  # shellcheck disable=SC2086
  "$HELPER" --kernel "$B/img/Image" --initrd "$B/img/initrd" --disk "$v/disk.raw" $seed $net \
    --ssh-sock "$v/ssh.sock" $ports --ctl-sock "$v/ctl.sock" \
    --cpus "${VM_CPUS:-4}" --mem "${VM_MEM:-4096}" "$@" > "$v/helper.log" 2>&1 &
  echo $! > "$v/helper.pid"
}

vm_pid() { cat "$B/vm/$1/helper.pid"; }

vm_ssh() { # NAME cmd...: a fresh SSH connection over the vsock socket (no multiplexing)
  local v="$B/vm/$1"; shift
  ssh -F /dev/null -q -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o ServerAliveInterval=15 \
    -o ProxyCommand="nc -U $v/ssh.sock" silo@soak "$@"
}

vm_wait() { # NAME SECONDS: prints seconds to SSH
  local t0 now; t0=$(date +%s)
  while :; do
    now=$(date +%s)
    [ $((now - t0)) -ge "$2" ] && return 1
    kill -0 "$(vm_pid "$1")" 2>/dev/null || return 1
    vm_ssh "$1" true < /dev/null 2>/dev/null && { echo $((now - t0)); return 0; }
    sleep 0.5
  done
}

vm_ctl() { # NAME command: one line to the helper's control socket, prints its answer
  python3 -I -c 'import socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.sendall((sys.argv[2] + "\n").encode())
print(s.recv(256).decode().strip())' "$B/vm/$1/ctl.sock" "$2"
}

vm_down() { # NAME [SECONDS]: libkrun's orderly stop; prints the seconds the helper took, or "killed"
  local v="$B/vm/$1" p t0 t1; p="$(vm_pid "$1")"
  t0=$(python3 -c 'import time; print(time.monotonic())')
  vm_ctl "$1" shutdown > "$v/shutdown.answer" 2>&1
  for _ in $(seq $(( ${2:-60} * 10 ))); do kill -0 "$p" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$p" 2>/dev/null; then kill -9 "$p"; echo killed
  else t1=$(python3 -c 'import time; print(time.monotonic())'); python3 -c "print('%.2f' % ($t1 - $t0))"; fi
  [ -f "$v/gvproxy.pid" ] && kill "$(cat "$v/gvproxy.pid")" 2>/dev/null
  rm -f "$v/gvproxy.pid"
  return 0
}

vm_kill() { # NAME: power cut
  local v="$B/vm/$1"
  kill -9 "$(vm_pid "$1")" 2>/dev/null
  [ -f "$v/gvproxy.pid" ] && kill "$(cat "$v/gvproxy.pid")" 2>/dev/null
  rm -f "$v/gvproxy.pid"; return 0
}
