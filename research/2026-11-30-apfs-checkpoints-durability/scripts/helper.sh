#!/bin/bash
# helper.sh VMDIR silo-ckpt-args...: one computer's helper as Silo would start it, detached from
# the engine: its gvproxy (pid in VMDIR/gvproxy.pid), then silo-ckpt in place of this shell.
v="$1"; shift
rm -f "$v/net.sock"
/tmp/sb4/bin/gvproxy -listen-vfkit "unixgram://$v/net.sock" -mtu 1500 -ssh-port -1 -log-file "$v/gvproxy.log" > /dev/null 2>&1 &
echo $! > "$v/gvproxy.pid"
for _ in $(seq 50); do [ -S "$v/net.sock" ] && break; sleep 0.1; done
exec "$@" --net-sock "$v/net.sock"
