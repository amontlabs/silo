#!/bin/bash
# Makes $B/vm/base/disk.raw, the prepared disk every later boot starts from as an APFS clone:
# first boot with the seed and the network, guest-setup.sh, the jbd2 benchmark's guest-prep.sh,
# the workloads copied in, then an orderly stop through libkrun's shutdown request.
# Needs $B/img (fetch-image.sh), $B/bin/gvproxy, $B/helper-out/bin/bench-helper.
set -uo pipefail
R="$(cd "$(dirname "$0")/.." && pwd)"; J="$R/../2026-11-29-jbd2-benchmark/scripts"
export B=/tmp/sb1
. "$R/scripts/vm.sh"
mkdir -p "$B/key" "$B/vm/base"
[ -f "$B/key/id" ] || ssh-keygen -q -t ed25519 -N '' -f "$B/key/id"
v="$B/vm/base"
cp -c "$B/img/disk.raw" "$v/disk.raw" && truncate -s 24G "$v/disk.raw"
vm_seed "$v"
vm_net base || { echo "gvproxy did not start"; exit 1; }
vm_boot base --balloon replace --sync full
first="$(vm_wait base 300)" || { echo "no SSH in 300 s"; tail -30 "$v/console.log"; exit 1; }
echo "first boot to SSH: $first s"
vm_ssh base 'cloud-init status --wait' < /dev/null
vm_ssh base 'mkdir -p bin' < /dev/null
for f in "$R/scripts/guest-setup.sh" "$J/guest-prep.sh" "$J/guest-bench.sh" "$R/scripts/disk.py" "$R/scripts/guest-mem.sh"; do
  vm_ssh base "cat > bin/$(basename "$f") && chmod +x bin/$(basename "$f")" < "$f"
done
vm_ssh base 'bin/guest-setup.sh' < /dev/null || { echo "guest-setup failed"; exit 1; }
vm_ssh base 'bin/guest-prep.sh' < /dev/null || { echo "guest-prep failed"; exit 1; }
vm_ssh base 'sudo touch /etc/cloud/cloud-init.disabled; sync' < /dev/null
echo "stop: $(vm_down base 90)"
rm -f "$v/seed.iso"
ls -ls "$v/disk.raw"
