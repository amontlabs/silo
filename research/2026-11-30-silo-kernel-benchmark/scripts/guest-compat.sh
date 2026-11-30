#!/bin/bash
# Runs inside the computer: systemd's state, cgroups, and Docker with a fresh build, a container
# on the default bridge with a published port and a way out through NAT, and systemd scopes.
set -u
say() { echo; echo "== $*"; }
say kernel; uname -r; cat /proc/cmdline
say systemd; systemctl is-system-running --wait; systemctl --failed --no-legend --plain; systemd-analyze
say "critical chain"; systemd-analyze critical-chain --no-pager 2>/dev/null | head -25
say "blame, top 12"; systemd-analyze blame --no-pager 2>/dev/null | head -12
say cgroups; stat -fc %T /sys/fs/cgroup; cat /sys/fs/cgroup/cgroup.controllers
say "docker info"; sudo docker info --format 'server {{.ServerVersion}} storage {{.Driver}} cgroup driver {{.CgroupDriver}} cgroup v{{.CgroupVersion}} security {{.SecurityOptions}}'
sudo docker info 2>&1 | grep -iE "warn" || echo "no warnings"
say "docker check-config (missing items only)"
f=$(ls /usr/share/docker.io/contrib/check-config.sh 2>/dev/null)
if [ -n "$f" ]; then sudo bash "$f" 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -E "missing|^Generally|^Optional|^Limits|^- Storage|^- Network" ; else echo "check-config.sh not shipped"; fi
say "docker build --no-cache, with the network inside the build"
mkdir -p /tmp/cb
printf 'FROM alpine:3.20\nRUN wget -q -T 20 -O /tmp/index https://dl-cdn.alpinelinux.org/alpine/v3.20/main/aarch64/APKINDEX.tar.gz && ls -l /tmp/index | cut -c1-60\nRUN echo built > /built\n' > /tmp/cb/Dockerfile
sudo docker build --no-cache -t cb /tmp/cb 2>&1 | tail -6; echo "rc=${PIPESTATUS[0]}"
say "docker run on the bridge, port 18080 published"
sudo docker rm -f web >/dev/null 2>&1
sudo docker run -d --name web -p 18080:8080 alpine:3.20 sh -c 'while true; do printf "HTTP/1.0 200 OK\r\n\r\nhello from a container\n" | nc -l -p 8080; done' >/dev/null
sleep 2
curl -sS -m 5 http://127.0.0.1:18080/ | tail -1; echo "curl rc=$?"
sudo docker exec web ip -4 addr show eth0 | grep inet
sudo docker exec web wget -q -T 10 -O - http://example.com 2>&1 | grep -o "<title>.*</title>"; echo "egress rc=$?"
cid=$(sudo docker inspect -f '{{.Id}}' web); pid=$(sudo docker inspect -f '{{.State.Pid}}' web)
echo "container cgroup: $(cat /proc/$pid/cgroup)"
systemctl show "docker-$cid.scope" -p ActiveState -p MemoryCurrent -p CPUUsageNSec -p TasksCurrent --no-pager
say "overlay2 mounts"; mount | grep -c "overlay on /var/lib/docker"
say "nat rules"; sudo iptables -t nat -S 2>&1 | head -8; sudo iptables -V
say "bridge netfilter"; sysctl net.bridge.bridge-nf-call-iptables 2>&1
sudo docker rm -f web >/dev/null; sudo docker rmi -f cb >/dev/null 2>&1
say done
