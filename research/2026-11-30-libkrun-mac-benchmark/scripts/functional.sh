#!/bin/bash
# functional.sh OUT: linux-vm-engine's measurement 1 on this Mac. A fresh clone of the base disk
# boots through bench-helper (libkrun's C interface) with every device Silo's helper attaches;
# then: systemd's state, the devices the guest sees, Docker build and run with bridged container
# networking, pause and resume, and the orderly stop through krun_vmm_handle_shutdown, read back
# from the guest's journal at the next boot. Prints everything to OUT/functional.txt.
set -u
R="$(cd "$(dirname "$0")/.." && pwd)"
export B=/tmp/sb1
. "$R/scripts/vm.sh"
O="$1"; mkdir -p "$O"; exec > >(tee "$O/functional.txt") 2>&1
n=func; v="$B/vm/$n"
rm -rf "$v"; mkdir -p "$v"; cp -c "$B/vm/base/disk.raw" "$v/disk.raw"
step() { echo; echo "== $*"; }
g() { vm_ssh "$n" "$@" < /dev/null 2>&1; }

step "boot with network, balloon (replace), sync full"
vm_net "$n"
vm_boot "$n" --balloon replace --sync full --mac 5a:94:ef:e4:0c:42
echo "boot to SSH: $(vm_wait "$n" 180 || echo FAILED) s"
grep 'built:' "$v/helper.log"
step "systemctl is-system-running --wait"
g 'systemctl is-system-running --wait'
step "failed units"
g 'systemctl --failed --no-legend --plain; echo "count: $(systemctl --failed --no-legend --plain | wc -l)"'
step "guest"
g 'uname -r; cat /proc/cmdline; nproc; grep MemTotal /proc/meminfo; ls /sys/class/net; ip -br addr; cat /sys/class/net/enp*/address 2>/dev/null'
g 'ls -l /sys/bus/virtio/devices/ | sed 1d | wc -l; for d in /sys/bus/virtio/devices/*; do echo "$(basename $d) device=$(cat $d/device) driver=$(basename $(readlink $d/driver) 2>/dev/null)"; done'
g 'bin/guest-mem.sh balloon'
g 'lsblk -o NAME,SIZE,RO,TYPE,MOUNTPOINTS; findmnt -no OPTIONS /'
g 'cat /sys/block/vda/queue/fua /sys/block/vda/queue/write_cache 2>/dev/null'
g 'ss -lx | grep -c vsock; systemctl is-active sshd-vsock.socket; ls /dev/gpiochip* 2>/dev/null; grep -i -E "gpio|keys" /proc/bus/input/devices | head -4'
step "docker build (RUN reaches the internet through the bridge)"
g 'cd $(mktemp -d) && printf "FROM alpine:3.20\nRUN wget -q -O /dev/null http://deb.debian.org/ && echo built-with-net > /ok\n" > Dockerfile && sudo docker build -q -t func-net . && echo "docker build: ok"'
step "docker run on the default bridge"
g 'sudo docker run --rm func-net cat /ok; sudo docker run --rm alpine:3.20 sh -c "ip -4 addr show eth0 | grep inet; ip route | head -1; wget -q -O - http://deb.debian.org/ | head -c 60; echo"'
g 'sudo docker run -d --name web -p 8080:80 alpine:3.20 sh -c "while true; do printf \"HTTP/1.0 200 OK\\r\\n\\r\\nhello-from-container\\n\" | nc -l -p 80; done" > /dev/null; sleep 2; echo "published port: $(curl -s -m 5 http://127.0.0.1:8080/ || echo "curl failed $?")"; sudo docker rm -f web > /dev/null'
g 'sudo docker info --format "{{.Driver}} {{.CgroupDriver}} cgroup v{{.CgroupVersion}} {{.KernelVersion}}"; ip -br link show docker0'
step "pause and resume"
echo "pause: $(vm_ctl "$n" pause)"
python3 -I -c 'import subprocess, sys
try:
    subprocess.run(sys.argv[1:], timeout=4, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); print("SSH answered while paused (unexpected)")
except subprocess.TimeoutExpired:
    print("SSH did not answer within 4 s while paused")' ssh -F /dev/null -q -i "$B/key/id" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ProxyCommand="nc -U $v/ssh.sock" silo@bench true
echo "resume: $(vm_ctl "$n" resume)"
g 'echo "answers after resume"; date -u +%T'; date -u +%T
step "orderly stop: krun_vmm_handle_shutdown"
s="$(vm_down "$n" 60)"; echo "helper exited after: $s s (answer: $(cat "$v/shutdown.answer"))"
step "next boot: the journal of the stopped boot"
rm -f "$v/net.sock"; vm_net "$n"
vm_boot "$n" --balloon replace --sync full
echo "boot to SSH: $(vm_wait "$n" 180 || echo FAILED) s"
g 'sudo journalctl -b -1 --no-pager -o short-monotonic | grep -iE "key pressed|power(ing)? off|will power off|Reached target.*Power|reboot" | tail -6'
g 'sudo journalctl -b 0 --no-pager -k | grep -iE "EXT4-fs.*(recover|mounted)" | head -3'
g 'systemctl is-system-running --wait'
echo "stop: $(vm_down "$n" 60)"
rm -rf "$v"
