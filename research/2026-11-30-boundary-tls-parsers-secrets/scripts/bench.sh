#!/bin/sh
# Runs the in-process benchmark while holding the lock the benchmark agents of this Mac share,
# so that no two of them time at once. usage: bench.sh <boundary-bench> [rounds]
LOCK=/tmp/silo-bench-measure.lock
while ! mkdir "$LOCK" 2>/dev/null; do
  owner=$(cut -d' ' -f1 "$LOCK/owner" 2>/dev/null)
  if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$LOCK"; fi
  sleep 0.01
done
echo "$$ r2b boundary-bench" > "$LOCK/owner"
trap 'rm -rf "$LOCK"' EXIT
echo "load average before: $(sysctl -n vm.loadavg)"
"$1" "${2:-9}"
echo "load average after: $(sysctl -n vm.loadavg)"
