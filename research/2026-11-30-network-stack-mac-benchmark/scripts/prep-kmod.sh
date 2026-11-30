#!/bin/bash
# Makes $SB/vm/kmodbase/disk.raw: the base disk with gcc, the kernel's headers and kmod/shortframe.ko
# built for the computer's kernel. Needs the internet (stock gvproxy, for apt).
set -e
. "$(dirname "$0")/vm.sh"
v="$SB/vm/kmodbase"; rm -rf "$v"; mkdir -p "$v"; cp -c "$SB/vm/base/disk.raw" "$v/disk.raw"
gv_start kmodbase gvproxy-stock gram 1500
vm_boot kmodbase gram; vm_wait kmodbase 60; vm_net_ready kmodbase 30
tar -C "$R/kmod" -cf - shortframe.c Makefile | vm_ssh kmodbase 'mkdir -p ~/kmod && tar -C ~/kmod -xf -'
vm_ssh kmodbase 'sudo DEBIAN_FRONTEND=noninteractive apt-get -qq install -y build-essential linux-headers-$(uname -r) > /dev/null && cd ~/kmod && make -s 2>&1 | tail -3; ls -la ~/kmod/shortframe.ko; sync'
vm_stop kmodbase || true
echo kmod-ready
