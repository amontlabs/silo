#!/bin/bash
# Makes OUT/disk.raw, the prepared base disk every computer starts from as an APFS clone: the
# whole-disk ext4 of fetch-image.sh, grown to SIZE, booted once with Silo's kernel so cloud-init
# creates the user and grows the filesystem, then set up and stopped in order through the helper.
# Beside it: OUT/id_ed25519, the key the user signs in with, and OUT/ssh_host_ed25519_key.pub,
# the guest's host key, which a computer set up from the disk is pinned to.
#
#   prep-base.sh IMGDIR OUT
#
# Environment:
#   KERNEL   Silo's arm64 Image (vm/kernel/build.sh); no initrd
#   HELPER   a helper with the CLI of research/2026-11-30-vsock-soak-and-patches/helper
#            (--kernel --cmdline --disk --seed --ssh-sock --ctl-sock), linked with vm/libkrun
#   SIZE     the disk's size, default 8G
#
# The first boot runs without a network: nothing in it needs one. Before it stops, the guest is
# asked to prove the disk's layout: / is /dev/vda itself, no partition exists, and opening
# /dev/vda for writing is refused while it is mounted (CONFIG_BLK_DEV_WRITE_MOUNTED=n).
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: $0 IMGDIR OUT" >&2; exit 64; }
IMGDIR="$(cd "$1" && pwd)"
mkdir -p "$2"
OUT="$(cd "$2" && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
: "${KERNEL:?KERNEL must name the Silo arm64 Image}"
: "${HELPER:?HELPER must name the helper binary}"
SIZE="${SIZE:-8G}"
CMDLINE="root=/dev/vda rw rootfstype=ext4 rootwait console=hvc0 lockdown=integrity"

[ -f "$IMGDIR/rootfs.raw" ] || { echo "$IMGDIR/rootfs.raw: run fetch-image.sh first" >&2; exit 1; }
python3 -I "$HERE/diskprep.py" check "$IMGDIR/rootfs.raw"

W="$(mktemp -d "$OUT/prep.XXXXXX")"
pid=""
cleanup() {
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then kill -9 "$pid"; fi
  rm -rf "$W"
}
trap cleanup EXIT

KEY="$OUT/id_ed25519"
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -C silo-base -f "$KEY"

cp -c "$IMGDIR/rootfs.raw" "$W/disk.raw" 2>/dev/null || cp "$IMGDIR/rootfs.raw" "$W/disk.raw"
truncate -s "$SIZE" "$W/disk.raw"

mkdir "$W/seed"
cat > "$W/seed/user-data" <<EOT
#cloud-config
users:
  - name: silo
    shell: /bin/bash
    lock_passwd: true
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    ssh_authorized_keys: ["$(cat "$KEY.pub")"]
ssh_pwauth: false
growpart: {mode: "off"}
resize_rootfs: true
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
printf 'instance-id: silo-base-%s\nlocal-hostname: silo\n' "$(od -An -N8 -tx8 /dev/urandom | tr -d ' ')" > "$W/seed/meta-data"
hdiutil makehybrid -quiet -o "$W/seed.iso" -iso -joliet -default-volume-name cidata "$W/seed"

"$HELPER" --kernel "$KERNEL" --cmdline "$CMDLINE" --disk "$W/disk.raw" --seed "$W/seed.iso" \
  --ssh-sock "$W/ssh.sock" --ctl-sock "$W/ctl.sock" --cpus 4 --mem 4096 > "$W/helper.log" 2>&1 &
pid=$!

guest() {
  ssh -F /dev/null -q -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o ProxyCommand="nc -U $W/ssh.sock" \
    silo@silo "$@"
}

t0=$(date +%s)
until guest true < /dev/null 2>/dev/null; do
  kill -0 "$pid" 2>/dev/null || { echo "the helper exited before SSH came up" >&2; tail -30 "$W/helper.log" >&2; exit 1; }
  [ $(( $(date +%s) - t0 )) -lt 300 ] || { echo "no SSH in 300 s" >&2; tail -30 "$W/helper.log" >&2; exit 1; }
  sleep 1
done
echo "first boot to SSH: $(( $(date +%s) - t0 )) s"
guest 'cloud-init status --wait' < /dev/null || true

guest 'sudo bash -s' < "$HERE/guest-setup.sh"

# The layout this disk exists for, checked by the kernel that will run it.
guest 'bash -s' <<'G'
set -u
fail=0
src="$(findmnt -no SOURCE /)"
[ "$src" = /dev/vda ] || { echo "layout: / is on $src, not /dev/vda"; fail=1; }
if ls /sys/block/vda/ | grep -q '^vda[0-9]'; then echo "layout: /dev/vda has partitions"; fail=1; fi
if sudo sh -c 'exec 3>>/dev/vda' 2>/dev/null; then
  echo "layout: /dev/vda opened for writing while mounted"; fail=1
fi
if sudo losetup -f --show /dev/vda > /dev/null 2>&1; then echo "layout: a loop device over /dev/vda"; fail=1; fi
[ -e /proc/config.gz ] && zcat /proc/config.gz | grep -q '^CONFIG_BLK_DEV_WRITE_MOUNTED=y' && { echo "layout: kernel allows writes to mounted disks"; fail=1; }
df -h / | tail -1
[ $fail -eq 0 ] && echo "layout ok: / on the whole of /dev/vda, writes to it refused"
exit $fail
G

# The host key guest-setup.sh made, saved beside the disk: the engine pins it in each computer's
# known_hosts at setup, for the managed SSH entry's strict check.
guest 'cat /etc/ssh/ssh_host_ed25519_key.pub' < /dev/null > "$W/host.pub"
case "$(head -c 12 "$W/host.pub")" in
  "ssh-ed25519 ") mv "$W/host.pub" "$OUT/ssh_host_ed25519_key.pub" ;;
  *) echo "the guest's host key is not an ssh-ed25519 key" >&2; exit 1 ;;
esac

guest 'sudo sync' < /dev/null
python3 -I -c 'import socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.sendall(b"shutdown\n")
print("shutdown:", s.recv(256).decode().strip())' "$W/ctl.sock"
for _ in $(seq 900); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
if kill -0 "$pid" 2>/dev/null; then echo "the helper did not stop in 90 s" >&2; exit 1; fi
wait "$pid" || true
pid=""

python3 -I "$HERE/diskprep.py" check "$W/disk.raw"
mv "$W/disk.raw" "$OUT/disk.raw"
ls -ls "$OUT/disk.raw"
