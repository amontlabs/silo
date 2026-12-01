#!/bin/bash
# Makes $B/vm/base/disk.raw, the prepared disk every soak boot starts from as an APFS clone:
# first boot with the seed and the network, guest-setup.sh, then an orderly stop through
# libkrun's shutdown request. Needs $B/img (the jbd2 study's fetch-image.sh), $GVPROXY, $HELPER.
set -uo pipefail
R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
mkdir -p "$B/key" "$B/vm/base"
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -f "$KEY"
v="$B/vm/base"
cp -c "$B/img/disk.raw" "$v/disk.raw" && truncate -s 8G "$v/disk.raw"
vm_seed "$v"
vm_net base || { echo "gvproxy did not start"; exit 1; }
vm_boot base --balloon replace --sync full
first="$(vm_wait base 300)" || { echo "no SSH in 300 s"; tail -30 "$v/helper.log"; exit 1; }
echo "first boot to SSH: $first s"
vm_ssh base 'cloud-init status --wait' < /dev/null
vm_ssh base 'cat > /tmp/guest-setup.sh && chmod +x /tmp/guest-setup.sh' < "$R/scripts/guest-setup.sh"
vm_ssh base '/tmp/guest-setup.sh' < /dev/null || { echo "guest-setup failed"; exit 1; }
vm_ssh base 'uname -r; systemctl is-active vsock-test.service sshd-vsock.socket; sync' < /dev/null
echo "stop: $(vm_down base 90)"
rm -f "$v/seed.iso"
ls -ls "$v/disk.raw"
