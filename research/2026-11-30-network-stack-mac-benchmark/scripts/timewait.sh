#!/bin/bash
# gVisor's TIME_WAIT under gvproxy's forwarder: a guest that reuses a source port within 60 s of a
# connection gVisor closed first gets no answer to its SYN. Counts failed connections of nb conn
# and nb burst, and the guest's SYN retransmits, for each gvproxy setting given.
# usage: timewait.sh LABEL GVBIN [ENV=VALUE...]      not timed: failures are counted, not speed
. "$(dirname "$0")/vm.sh"
label="$1" bin="$2"; shift 2
out="$R/raw/timewait/$label.txt"; mkdir -p "$R/raw/timewait"
vm_fresh tw
env "$@" bash -c ". '$R/scripts/vm.sh'; gv_start tw $bin gram 1500 -no-gateway-api -outbound-deny 10.0.0.0/8,172.16.0.0/12,100.64.0.0/10,169.254.0.0/16"
vm_boot tw gram; vm_wait tw 60 > /dev/null; vm_net_ready tw 20
{ echo "# $label: $bin $* ($(date -u +%FT%TZ), load $(load))"
  vm_ssh tw 'nb conn -addr 192.168.127.254:7003 -t 3; nb burst -addr 192.168.127.254:7003 -n 2000 -c 200; nb conn -addr 192.168.127.254:7003 -t 3; nstat -az TcpActiveOpens TcpExtTCPSynRetrans | tail -2' < /dev/null
} > "$out" 2>&1
vm_stop tw > /dev/null; rm -rf "$SB/vm/tw"
cat "$out"
