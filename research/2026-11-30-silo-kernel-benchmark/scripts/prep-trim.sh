#!/bin/bash
# The trimmed disk, for how fast a cold boot can get: a clone of the base disk on which
# network-online.target no longer waits for DHCP, and the Ubuntu units a Silo computer does not
# need are masked. Everything else, Docker included, still starts.
set -euo pipefail
export B=/tmp/sb3 R="$(cd "$(dirname "$0")/.." && pwd)"
. "$R/scripts/vm.sh"
vm_clone trim
vm_boot trim base
vm_wait trim 120 > /dev/null
vm_ssh trim 'sudo systemctl mask systemd-networkd-wait-online.service e2scrub_reap.service grub2-common.service apport.service ModemManager.service udisks2.service networkd-dispatcher.service multipathd.service multipathd.socket rsyslog.service grub-common.service secureboot-db.service >/dev/null 2>&1; systemctl list-unit-files --state=masked --no-legend | wc -l; sync' < /dev/null
vm_stop trim
rm -f "$B/vm/trim/"*.sock "$B/vm/trim/krun.pid"
echo trim-ready
