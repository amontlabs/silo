#!/bin/bash
# Makes $SB/vm/base/disk.raw: Ubuntu 26.04's cloud image, first booted on stock gvproxy (for apt),
# with nb, ping, dig and tcpdump installed, #378's relay as a service, and background jobs off.
# usage: prep-base.sh      after build-gvproxy.sh, build-launcher.sh, nb built into $SB/bin.
set -euo pipefail
. "$(dirname "$0")/vm.sh"
mkdir -p "$SB/key"; [ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -f "$KEY"
v="$SB/vm/base"; rm -rf "$v"; mkdir -p "$v"
cp -c "$SB/img/disk.raw" "$v/disk.raw"; truncate -s 10g "$v/disk.raw"
vm_seed "$v"
gv_start base gvproxy-stock gram 1500
vm_boot base gram
echo "ssh after $(vm_wait base 300) s"
vm_net_ready base 60
cat "$SB/bin/nb-linux" | vm_ssh base 'sudo tee /usr/local/bin/nb > /dev/null && sudo chmod 755 /usr/local/bin/nb'
vm_ssh base 'sudo bash -s' <<'EOS'
set -e
export DEBIAN_FRONTEND=noninteractive
apt-get -qq update
apt-get -qq install -y iputils-ping bind9-dnsutils tcpdump ethtool > /dev/null
for u in apt-daily.timer apt-daily-upgrade.timer fstrim.timer man-db.timer motd-news.timer e2scrub_all.timer \
         dpkg-db-backup.timer logrotate.timer sysstat-collect.timer update-notifier-download.timer \
         ua-timer.timer snapd.service snapd.socket unattended-upgrades.service systemd-tmpfiles-clean.timer; do
  systemctl disable --now "$u" > /dev/null 2>&1 || true; systemctl mask "$u" > /dev/null 2>&1 || true
done
cat > /etc/systemd/system/nb-relay.service <<'U'
[Unit]
Description=#378's relay: 127.0.0.1:3128 to vsock 3128 on the Mac
[Service]
ExecStart=/usr/local/bin/nb relay -listen 127.0.0.1:3128 -vsock 3128
Restart=always
[Install]
WantedBy=multi-user.target
U
systemctl enable nb-relay.service > /dev/null 2>&1
touch /etc/cloud/cloud-init.disabled
ip -o link; ip -4 -o addr; ip route; cat /etc/netplan/*.yaml
uname -r; nb 2>&1 | head -1 || true
sync
EOS
vm_stop base
rm -f "$v/seed.iso"
echo prep-done
