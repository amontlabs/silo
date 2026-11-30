#!/bin/bash
# The base disk: Ubuntu 26.04's cloud image, grown to 24 GiB, first booted with its own kernel and
# a cloud-init seed, then the packages and material of the workloads (the 29 November benchmark's
# guest-prep.sh). Every computer of the benchmark starts from an APFS clone of it.
set -euo pipefail
export B=/tmp/sb3 R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
J="$R/../2026-11-29-jbd2-benchmark/scripts"
mkdir -p "$B/vm/base"
cp -c "$B/img/disk.raw" "$B/vm/base/disk.raw"
truncate -s 24G "$B/vm/base/disk.raw"
vm_seed "$B/vm/base"
vm_net base
vm_boot base ubuntu
t="$(vm_wait base 300)" || { echo "no ssh"; tail -30 "$B/vm/base/out/console.log"; exit 1; }
echo "ssh after $t s"
vm_ssh base 'cloud-init status --wait | tail -1; uname -r; df -h / | tail -1' < /dev/null
vm_ssh base 'sudo DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q docker.io build-essential zlib1g-dev nodejs npm zstd >/tmp/apt.log 2>&1 && echo apt-ok || { tail -20 /tmp/apt.log; exit 1; }' < /dev/null
vm_ssh base 'mkdir -p bin && cat > bin/guest-bench.sh && chmod +x bin/guest-bench.sh' < "$J/guest-bench.sh"
vm_ssh base 'bash -s' < "$J/guest-prep.sh"
vm_ssh base 'docker --version; node --version; gcc --version | head -1; systemctl is-system-running; cat /etc/fstab' < /dev/null
vm_stop base
rm -f "$B/vm/base/seed.iso"
echo base-ready
