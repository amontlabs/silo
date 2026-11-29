#!/bin/bash
# Runs once inside the base computer: the workloads' material, and nothing left running in the
# background that would add noise to the measures. Needs the network.
set -euo pipefail
sudo usermod -aG docker silo
# Background jobs off: apt timers, upgrades, trim, man-db, motd, snapd, cloud-init after this boot.
for u in apt-daily.timer apt-daily-upgrade.timer fstrim.timer man-db.timer motd-news.timer e2scrub_all.timer \
         dpkg-db-backup.timer logrotate.timer sysstat-collect.timer update-notifier-download.timer \
         ua-timer.timer snapd.service snapd.socket unattended-upgrades.service systemd-tmpfiles-clean.timer; do
  sudo systemctl disable --now "$u" >/dev/null 2>&1 || true
  sudo systemctl mask "$u" >/dev/null 2>&1 || true
done
sudo touch /etc/cloud/cloud-init.disabled
# The kernel's default commit interval, which the decision's latencies assume (Ubuntu ships 30).
sudo sed -i 's/commit=30/commit=5/' /etc/fstab
grep cloudimg-rootfs /etc/fstab
# Git: the sources to build, and a second worktree to switch between releases.
cd ~
[ -d git ] || git clone -q https://github.com/git/git
cd git && git checkout -q v2.47.0 && cd ~
[ -d gitco ] || (cd git && git worktree add -q ../gitco v2.0.0)
# npm: a typical project's dependencies, the lock written once and the cache warmed.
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
echo "npm packages: $(ls -d node_modules/* node_modules/@*/* 2>/dev/null | grep -vc '/@[^/]*$'), files: $(find node_modules -type f | wc -l), dirs: $(find node_modules -type d | wc -l), MB: $(du -sm node_modules | cut -f1)"
rm -rf node_modules
npm ci --offline --no-audit --no-fund --loglevel=error > /dev/null && rm -rf node_modules
cd ~
# Docker: a base image pulled once, and a build context of Git's sources.
sudo docker pull -q alpine:3.20 > /dev/null
mkdir -p dockerctx && rm -rf dockerctx/src && cp -a gitco dockerctx/src && rm -rf dockerctx/src/.git
cat > dockerctx/Dockerfile <<'D'
FROM alpine:3.20
COPY src /src
RUN cp -a /src /src-copy && tar -cf /src.tar -C / src-copy && rm -rf /src-copy
RUN find /src -name '*.c' -exec cat {} + | wc -c > /csize
D
echo "docker context files: $(find dockerctx -type f | wc -l)"
sync
echo prep-done
