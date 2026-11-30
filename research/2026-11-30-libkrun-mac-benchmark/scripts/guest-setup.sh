#!/bin/bash
# Runs once inside the base computer, with the network: the packages the workloads need, a
# network configuration that does not depend on the MAC address (so a fork with a new MAC gets
# its address), the fork identity unit, then the jbd2 benchmark's guest-prep.sh (the workloads'
# material, background jobs off, commit=5).
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -q > /dev/null
sudo apt-get install -y -q docker.io build-essential git nodejs npm python3 zlib1g-dev > /tmp/apt.log 2>&1 || { tail -20 /tmp/apt.log; exit 1; }
echo "docker $(docker --version 2>/dev/null | cut -d' ' -f3) node $(node --version) npm $(npm --version) gcc $(gcc -dumpversion)"

# Match every Ethernet link by name, not cloud-init's MAC of the first boot.
sudo rm -f /etc/netplan/*.yaml
printf 'network:\n  version: 2\n  ethernets:\n    all:\n      match: {name: "en*"}\n      dhcp4: true\n' | sudo tee /etc/netplan/60-bench.yaml > /dev/null
sudo chmod 600 /etc/netplan/60-bench.yaml

# A fork's identity at boot: machine-id and hostname come from the kernel's command line
# (systemd.machine_id=, systemd.hostname=); this unit makes new SSH host keys when the command
# line carries a silo.fork= token the disk has not seen, before sshd can answer.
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
# Only the ed25519 host key is kept, so sshd does not look for the others.
printf 'HostKey /etc/ssh/ssh_host_ed25519_key\n' | sudo tee /etc/ssh/sshd_config.d/10-bench.conf > /dev/null
echo setup-done
