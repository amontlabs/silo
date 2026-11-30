# shellcheck shell=bash
# The measurement lock other benchmark agents on this Mac share: only one timed loop at a time.
# lock_acquire waits for /tmp/silo-bench-measure.lock (an atomic mkdir), clears it when its owner's
# PID is gone, and writes "PID sb2" into it. lock_release removes it if it is ours.
LOCK=/tmp/silo-bench-measure.lock
lock_acquire() {
  local waited=0 owner pid
  while ! mkdir "$LOCK" 2> /dev/null; do
    owner="$(cat "$LOCK/owner" 2> /dev/null)"; pid="${owner%% *}"
    if [ -n "$pid" ] && ! kill -0 "$pid" 2> /dev/null; then
      echo "lock: clearing stale lock of $owner" >&2; rm -rf "$LOCK"; continue
    fi
    if [ -z "$owner" ] && [ -n "$(find "$LOCK" -maxdepth 0 -mmin +2 2> /dev/null)" ]; then
      echo "lock: clearing ownerless lock" >&2; rm -rf "$LOCK"; continue
    fi
    [ $((waited % 600)) -eq 0 ] && echo "lock: waiting for ${owner:-?} ($((waited / 10))s)" >&2
    sleep 0.1; waited=$((waited + 1))
  done
  echo "$$ sb2" > "$LOCK/owner"
  LOCK_WAITED=$((waited / 10))
}
lock_release() {
  [ "$(cut -d' ' -f1 "$LOCK/owner" 2> /dev/null)" = "$$" ] && rm -rf "$LOCK"
  return 0
}
