#!/bin/bash
# The throwaway build computer: Ubuntu 26.04 from the cloud image with its own kernel, 10
# processors, the kernel's build tools. `kb.sh up` boots it; `kb.sh build NAME...` copies
# kernel/, the earlier benchmark's silo.config and the source tarball in, runs kernel/build.sh,
# and copies the Images, configs and build notes to $B/kern; `kb.sh down` stops it and deletes
# its disk.
set -euo pipefail
export B=/tmp/silo-r3-kernel R="$(cd "$(dirname "$0")/.." && pwd)"
export COPYFILE_DISABLE=1  # macOS's tar would add its extended attributes to what it sends
. "$R/scripts/vm.sh"
case "$1" in
  up)
    mkdir -p "$B/vm/kb"
    cp -c "$B/img/disk.raw" "$B/vm/kb/disk.raw"
    truncate -s 40G "$B/vm/kb/disk.raw"
    vm_seed "$B/vm/kb"
    vm_net kb
    VM_CPUS=10 VM_MEM=12288 vm_boot kb ubuntu
    t="$(vm_wait kb 300)" || { echo "no ssh"; tail -20 "$B/vm/kb/out/console.log"; exit 1; }
    echo "ssh after $t s"
    vm_ssh kb 'cloud-init status --wait | tail -1; sudo DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q build-essential flex bison bc libelf-dev libssl-dev dwarves curl xz-utils rsync >/tmp/apt.log 2>&1 && echo apt-ok || tail -5 /tmp/apt.log; gcc --version | head -1; pahole --version' < /dev/null
    ;;
  build)
    shift
    vm_ssh kb 'mkdir -p kit k && rm -rf kit/*' < /dev/null
    tar -C "$R/kernel" -cf - . | vm_ssh kb 'tar -C kit -xf -'
    vm_ssh kb 'cat > kit/silo.config' < "$R/../2026-11-30-silo-kernel-benchmark/kernel/silo.config"
    vm_ssh kb '[ -f k/linux-6.12.119.tar.xz ]' < /dev/null || vm_ssh kb 'cat > k/linux-6.12.119.tar.xz' < "$B/src/linux-6.12.119.tar.xz"
    vm_ssh kb "bash kit/build.sh \$HOME/k \$HOME/kit $*" < /dev/null
    mkdir -p "$B/kern"
    for n in "$@"; do
      vm_ssh kb "cat k/out/Image-$n" < /dev/null > "$B/kern/Image-$n.new" && [ -s "$B/kern/Image-$n.new" ] && mv "$B/kern/Image-$n.new" "$B/kern/Image-$n"
      for f in config build; do vm_ssh kb "cat k/out/$f-$n*" < /dev/null > "$B/kern/$f-$n.txt" || true; done
    done
    ls -la "$B/kern"
    ;;
  down)
    vm_stop kb
    rm -rf "$B/vm/kb"
    ;;
esac
