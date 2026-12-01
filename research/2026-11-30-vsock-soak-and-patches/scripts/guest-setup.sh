#!/bin/bash
# Runs once inside the base computer after cloud-init's first boot: a network configuration that
# does not depend on the MAC address (a fork with a new MAC still gets its address), the fork
# identity unit of 2026-11-30-libkrun-mac-benchmark (new SSH host keys when the kernel's command
# line carries a silo.fork= token the disk has not seen), only the ed25519 host key, background
# timers off, cloud-init off for later boots.
set -euo pipefail
sudo rm -f /etc/netplan/*.yaml
printf 'network:\n  version: 2\n  ethernets:\n    all:\n      match: {name: "en*"}\n      dhcp4: true\n' | sudo tee /etc/netplan/60-soak.yaml > /dev/null
sudo chmod 600 /etc/netplan/60-soak.yaml
sudo tee /usr/local/sbin/silo-fork-identity > /dev/null <<'S'
#!/bin/sh
f=$(sed -n 's/.*silo\.fork=\([0-9a-f]*\).*/\1/p' /proc/cmdline)
[ -n "$f" ] || exit 0
[ "$(cat /var/lib/silo-fork 2>/dev/null)" = "$f" ] && exit 0
rm -f /etc/ssh/ssh_host_*
ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
echo "$f" > /var/lib/silo-fork
S
sudo chmod 755 /usr/local/sbin/silo-fork-identity
sudo tee /etc/systemd/system/silo-fork-identity.service > /dev/null <<'U'
[Unit]
Description=New SSH host keys for a fork
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target ssh.service sshd-vsock.socket
ConditionKernelCommandLine=silo.fork
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/silo-fork-identity
[Install]
WantedBy=sysinit.target
U
sudo systemctl enable silo-fork-identity.service > /dev/null 2>&1
printf 'HostKey /etc/ssh/ssh_host_ed25519_key\n' | sudo tee /etc/ssh/sshd_config.d/10-soak.conf > /dev/null
sudo systemctl mask udisks2.service > /dev/null 2>&1 || true
for t in apt-daily.timer apt-daily-upgrade.timer man-db.timer motd-news.timer fstrim.timer e2scrub_all.timer update-notifier-download.timer update-notifier-motd.timer; do
  sudo systemctl disable --now "$t" > /dev/null 2>&1 || true
done
sudo touch /etc/cloud/cloud-init.disabled
systemctl is-enabled sshd-vsock.socket vsock-test.service
echo setup-done
