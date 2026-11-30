#!/bin/bash
# The base computer: Ubuntu 26.04's arm64 cloud image (scripts/fetch-image.sh of
# research/2026-11-29-jbd2-benchmark into $B/img) on a 24 GiB sparse disk.raw, first boot with
# cloud-init and the network, the packages and material of four of that study's workloads (build,
# checkout, npmci, smallfiles; Docker left out), background jobs off. Every later computer starts
# from an APFS clone of $B/vm/base/disk.raw.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
V=base; D="$B/vm/$V"
mkdir -p "$D"
[ -f "$D/disk.raw" ] || { cp -c "$B/img/disk.raw" "$D/disk.raw"; truncate -s 24G "$D/disk.raw"; }
vm_seed "$D"
vm_net "$V"
VM_CPUS=8 VM_MEM=8192 vm_boot "$V" off
echo "ssh after $(vm_wait "$V" 600) s"
vm_ssh "$V" 'cloud-init status --wait > /dev/null 2>&1; uname -r; df -h / | tail -1; grep cloudimg-rootfs /etc/fstab'
vm_ssh "$V" 'sudo DEBIAN_FRONTEND=noninteractive apt-get -qq update && sudo DEBIAN_FRONTEND=noninteractive apt-get -qq install -y git build-essential npm > /tmp/apt.log 2>&1; echo apt $?; git --version; node --version; npm --version'
vm_ssh "$V" bash -s <<'EOS'
set -euo pipefail
for u in apt-daily.timer apt-daily-upgrade.timer fstrim.timer man-db.timer motd-news.timer e2scrub_all.timer \
         dpkg-db-backup.timer logrotate.timer sysstat-collect.timer update-notifier-download.timer \
         ua-timer.timer snapd.service snapd.socket unattended-upgrades.service systemd-tmpfiles-clean.timer; do
  sudo systemctl disable --now "$u" >/dev/null 2>&1 || true
  sudo systemctl mask "$u" >/dev/null 2>&1 || true
done
sudo touch /etc/cloud/cloud-init.disabled
sudo sed -i 's/commit=30/commit=5/' /etc/fstab
grep cloudimg-rootfs /etc/fstab
cd ~
[ -d git ] || git clone -q https://github.com/git/git
cd git && git checkout -q v2.47.0 && cd ~
[ -d gitco ] || (cd git && git worktree add -q ../gitco v2.0.0)
mkdir -p npmproj && cd npmproj
cat > package.json <<'J'
{"name":"bench","version":"1.0.0","private":true,
 "dependencies":{"react":"18.3.1","react-dom":"18.3.1","express":"4.21.2","axios":"1.7.9","lodash":"4.17.21",
  "@mui/material":"6.3.0","@mui/icons-material":"6.3.0","@emotion/react":"11.14.0","@emotion/styled":"11.14.0",
  "date-fns":"4.1.0","rxjs":"7.8.1","aws-sdk":"2.1692.0","core-js":"3.39.0"},
 "devDependencies":{"typescript":"5.7.3","eslint":"8.57.1","jest":"29.7.0","webpack":"5.97.1","webpack-cli":"5.1.4",
  "@babel/core":"7.26.0","@babel/preset-env":"7.26.0","babel-loader":"9.2.1","prettier":"3.4.2","ts-jest":"29.2.5"}}
J
npm install --no-audit --no-fund --loglevel=error > /dev/null
rm -rf node_modules
npm ci --offline --no-audit --no-fund --loglevel=error > /dev/null && rm -rf node_modules
sync
echo prep-done
EOS
scp -F /dev/null -q -i "$B/key/id" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o ProxyCommand="nc -U $D/ssh.sock" "$R/../2026-11-29-jbd2-benchmark/scripts/guest-bench.sh" "$R/scripts/guest-writer.py" silo@sb4:
vm_ssh "$V" 'chmod +x guest-bench.sh; sudo fstrim -v / ; sync'
vm_stop "$V"
rm -f "$D/seed.iso"
echo "base: $(alloc_bytes "$D/disk.raw") bytes held of $(stat -f %z "$D/disk.raw")"
