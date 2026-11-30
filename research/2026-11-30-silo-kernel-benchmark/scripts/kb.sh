#!/bin/bash
# The throwaway build computer: Ubuntu 26.04 from the cloud image with its own kernel, 10
# processors, the kernel's build tools. `kb.sh up` boots it; `kb.sh build [base|lsm|both]` copies
# kernel/ and the source tarball in, runs kernel/build.sh, and copies the Images to $B/kern;
# `kb.sh down` stops it and deletes its disk.
set -euo pipefail
export B=/tmp/sb3 R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
case "$1" in
  up)
    mkdir -p "$B/vm/kb"
    cp -c "$B/img/disk.raw" "$B/vm/kb/disk.raw"
    truncate -s 40G "$B/vm/kb/disk.raw"
    vm_seed "$B/vm/kb"
    vm_net kb
    VM_CPUS=10 VM_MEM=12288 vm_boot kb ubuntu
    t="$(vm_wait kb 300)" || { echo "no ssh"; exit 1; }
    echo "ssh after $t s"
    vm_ssh kb 'cloud-init status --wait | tail -1; sudo DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q build-essential flex bison bc libelf-dev libssl-dev dwarves curl xz-utils >/tmp/apt.log 2>&1 && echo apt-ok; gcc --version | head -1; pahole --version' < /dev/null
    ;;
  build)
    vm_ssh kb 'mkdir -p kit k && rm -rf kit/*' < /dev/null
    tar -C "$R/kernel" -cf - . | vm_ssh kb 'tar -C kit -xf -'
    vm_ssh kb '[ -f k/linux-6.12.119.tar.xz ]' < /dev/null || vm_ssh kb 'cat > k/linux-6.12.119.tar.xz' < "$B/src/linux-6.12.119.tar.xz"
    vm_ssh kb "bash kit/build.sh \$HOME/k ${2:-both}" < /dev/null
    mkdir -p "$B/kern"
    for n in base lsm; do
      vm_ssh kb "[ -f k/out/Image-$n ] && cat k/out/Image-$n" < /dev/null > "$B/kern/Image-$n.new" && [ -s "$B/kern/Image-$n.new" ] && mv "$B/kern/Image-$n.new" "$B/kern/Image-$n" || rm -f "$B/kern/Image-$n.new"
      vm_ssh kb "[ -f k/out/config-$n ] && cat k/out/config-$n" < /dev/null > "$B/kern/config-$n" || rm -f "$B/kern/config-$n"
    done
    ls -la "$B/kern"; shasum -a 256 "$B"/kern/Image-*
    ;;
  down)
    vm_stop kb
    rm -rf "$B/vm/kb"
    ;;
esac
