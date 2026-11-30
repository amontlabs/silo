# shellcheck shell=bash
# The measuring lock shared by the benchmark agents on this Mac: only one timed block runs at a
# time. Sourced. lock_take blocks until the lock is ours; lock_drop gives it back. A lock whose
# owner process is gone is taken over. Everything else (builds, boots for setup, functional
# checks) runs without it.

LOCK=/tmp/silo-bench-measure.lock
LOCK_TAG="${LOCK_TAG:-sb1}"

lock_take() { # [what]: blocks until held; prints how long it waited
  # The wait polls mkdir every 2 ms inside one Python process: another agent may release the lock
  # and take it again within milliseconds, and a poll that forks a process each time costs CPU
  # while others measure.
  local t0; t0=$(date +%s)
  python3 -I -c '
import os, sys, time
lock, owner = sys.argv[1], sys.argv[2]
last = 0
while True:
    try:
        os.mkdir(lock)
        break
    except FileExistsError:
        pass
    try:
        cur = open(os.path.join(lock, "owner")).read().strip()
    except OSError:
        cur = ""
    pid = cur.split(" ")[0] if cur else ""
    if pid.isdigit():
        try:
            os.kill(int(pid), 0)
        except ProcessLookupError:
            print("lock: owner %r is gone, taking it over" % cur, file=sys.stderr)
            os.system("rm -rf " + lock)
            continue
        except PermissionError:
            pass
    if time.monotonic() - last > 300:
        last = time.monotonic()
        print("lock: waiting for %r" % cur, file=sys.stderr, flush=True)
    time.sleep(0.002)
with open(os.path.join(lock, "owner"), "w") as f:
    f.write(owner + "\n")
' "$LOCK" "$$ $LOCK_TAG ${1:-}"
  LOCK_HELD=1
  echo "lock: taken after $(( $(date +%s) - t0 )) s for ${1:-}" >&2
}

lock_drop() {
  [ "${LOCK_HELD:-0}" = 1 ] || return 0
  # Only our own lock is removed.
  case "$(cat "$LOCK/owner" 2>/dev/null)" in "$$ $LOCK_TAG"*) rm -rf "$LOCK" ;; esac
  LOCK_HELD=0
  # Waiters poll once a second: give them the chance to take it before this script asks again.
  sleep 3
}

loadavg() { sysctl -n vm.loadavg | awk '{print $2}'; }
