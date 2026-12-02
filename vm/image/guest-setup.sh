#!/bin/bash
# Runs once, as root, inside the base computer after cloud-init's first boot. It leaves a disk
# every computer can start from: a network setup that does not depend on the MAC address (a fork
# gets a new one), new SSH host keys for a fork (a silo.fork= token on the kernel's command line
# that the disk has not seen yet), only the ed25519 host key, background timers off, and
# cloud-init off for every later boot.
set -euo pipefail
rm -f /etc/netplan/*.yaml
printf 'network:\n  version: 2\n  ethernets:\n    all:\n      match: {name: "en*"}\n      dhcp4: true\n' > /etc/netplan/60-silo.yaml
chmod 600 /etc/netplan/60-silo.yaml

cat > /usr/local/sbin/silo-fork-identity <<'S'
#!/bin/sh
f=$(sed -n 's/.*silo\.fork=\([0-9a-f]*\).*/\1/p' /proc/cmdline)
[ -n "$f" ] || exit 0
[ "$(cat /var/lib/silo-fork 2>/dev/null)" = "$f" ] && exit 0
rm -f /etc/ssh/ssh_host_*
ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
echo "$f" > /var/lib/silo-fork
S
chmod 755 /usr/local/sbin/silo-fork-identity
cat > /etc/systemd/system/silo-fork-identity.service <<'U'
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
systemctl enable silo-fork-identity.service > /dev/null 2>&1
printf 'HostKey /etc/ssh/ssh_host_ed25519_key\n' > /etc/ssh/sshd_config.d/10-silo.conf

# Nothing in the image mounts or looks for the partitions the cloud image had.
systemctl mask udisks2.service > /dev/null 2>&1 || true
for t in apt-daily.timer apt-daily-upgrade.timer man-db.timer motd-news.timer fstrim.timer \
         e2scrub_all.timer update-notifier-download.timer update-notifier-motd.timer; do
  systemctl disable --now "$t" > /dev/null 2>&1 || true
done
touch /etc/cloud/cloud-init.disabled
systemctl is-enabled sshd-vsock.socket silo-fork-identity.service
echo setup-done
