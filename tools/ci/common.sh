# Sourced by check.sh. CI and the merge gate call check.sh, and it runs the same
# way on a developer machine.

set -uo pipefail

CI_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$CI_DIR/../.." && pwd)

failed=()

# step NAME COMMAND...: runs one check; a failure is recorded and the later
# checks still run.
step() {
  local name=$1
  shift
  local started=$SECONDS
  echo "== $name: $*"
  if "$@"; then
    echo "== $name: ok ($((SECONDS - started)) s)"
  else
    echo "== $name: FAILED ($((SECONDS - started)) s)" >&2
    failed+=("$name")
  fi
}

# finish: prints the failed checks and exits non-zero when there is one.
finish() {
  if [ "${#failed[@]}" -gt 0 ]; then
    echo "failed: ${failed[*]}" >&2
    exit 1
  fi
  echo "all checks passed"
}

die() {
  echo "error: $*" >&2
  exit 2
}

# npm_deps DIR: installs DIR's npm dependencies when they are missing or older
# than its package-lock.json.
npm_deps() {
  local dir=$1
  if [ ! -f "$dir/node_modules/.package-lock.json" ] || [ "$dir/package-lock.json" -nt "$dir/node_modules/.package-lock.json" ]; then
    (cd "$dir" && npm ci)
  fi
}

# Background jobs and temporary directories owned by the main gate shell, cleaned up on
# EXIT/INT/TERM before the RAM disk is unmounted.
SILO_BG_PIDS=()
SILO_TEMP_DIRS=()
SILO_RAMDISK_DEV=
SILO_RAMDISK_CONTAINER=
SILO_RAMDISK_MNT=

# descendants_of PID: prints every descendant PID of PID from a single ps snapshot.
descendants_of() {
  local root=$1
  ps -axo pid=,ppid= 2>/dev/null | awk -v root="$root" '
    {
      p = $1 + 0; pp = $2 + 0
      children[pp] = children[pp] " " p
    }
    function walk(id,    arr, n, i, c) {
      n = split(children[id], arr, " ")
      for (i = 1; i <= n; i++) {
        c = arr[i]
        if (c != "") {
          walk(c)
          print c
        }
      }
    }
    END { walk(root + 0) }
  '
}

# stop_bg_jobs: terminates every tracked background job's process group and full descendant tree,
# waits for them to exit (escalating to SIGKILL after 2 s), and reaps direct children.
stop_bg_jobs() {
  [ "${#SILO_BG_PIDS[@]}" -gt 0 ] || return 0
  local pid d all_pids=() alive=() next_alive=() tries=0 any_alive
  for pid in "${SILO_BG_PIDS[@]}"; do
    all_pids+=("$pid")
    while IFS= read -r d; do
      [ -n "$d" ] && all_pids+=("$d")
    done < <(descendants_of "$pid")
    kill -TERM -- "-$pid" 2>/dev/null || true
  done
  if [ "${#all_pids[@]}" -gt 0 ]; then
    kill -TERM "${all_pids[@]}" 2>/dev/null || true
    alive=("${all_pids[@]}")
  fi
  while [ "$tries" -lt 20 ]; do
    any_alive=0
    next_alive=()
    if [ "${#alive[@]}" -gt 0 ]; then
      for pid in "${alive[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then
          next_alive+=("$pid")
          any_alive=1
        fi
      done
    fi
    if [ "${#next_alive[@]}" -gt 0 ]; then
      alive=("${next_alive[@]}")
    else
      alive=()
    fi
    for pid in "${SILO_BG_PIDS[@]}"; do
      if kill -0 -- "-$pid" 2>/dev/null; then
        any_alive=1
        # If the leader exited while members of its process group remain (e.g. spawned inside a
        # TERM handler), signal the group again so late children exit promptly.
        if ! kill -0 "$pid" 2>/dev/null; then
          kill -TERM -- "-$pid" 2>/dev/null || true
        fi
      fi
    done
    [ "$any_alive" -eq 0 ] && break
    sleep 0.1
    tries=$((tries + 1))
  done
  for pid in "${SILO_BG_PIDS[@]}"; do
    if kill -0 -- "-$pid" 2>/dev/null; then
      kill -KILL -- "-$pid" 2>/dev/null || true
    fi
    while IFS= read -r d; do
      [ -n "$d" ] && kill -0 "$d" 2>/dev/null && alive+=("$d")
    done < <(descendants_of "$pid")
  done
  if [ "${#alive[@]}" -gt 0 ]; then
    kill -KILL "${alive[@]}" 2>/dev/null || true
  fi
  for pid in "${SILO_BG_PIDS[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
  SILO_BG_PIDS=()
}

# cleanup_temp_dirs: removes tracked temporary directories owned by the main gate shell.
cleanup_temp_dirs() {
  [ "${#SILO_TEMP_DIRS[@]}" -gt 0 ] || return 0
  local dir
  for dir in "${SILO_TEMP_DIRS[@]}"; do
    [ -n "$dir" ] && rm -rf "$dir" 2>/dev/null || true
  done
  SILO_TEMP_DIRS=()
}

# prefer_direct_git: on macOS, /usr/bin/git is an xcrun shim that adds process-launch overhead
# to every git call. When git resolves to /usr/bin/git, symlink only git into a temporary bin
# directory on PATH so no other Xcode toolchain binary is pulled ahead of the user's PATH.
prefer_direct_git() {
  [ "$(uname -s)" = "Darwin" ] || return 0
  [ "$(command -v git 2>/dev/null || true)" = "/usr/bin/git" ] || return 0
  command -v xcrun >/dev/null 2>&1 || return 0
  local real_git bin_dir
  real_git=$(xcrun -f git 2>/dev/null) || return 0
  [ -x "$real_git" ] || return 0
  bin_dir=$(mktemp -d /tmp/silo-git-bin.XXXXXX 2>/dev/null) || return 0
  if ln -s "$real_git" "$bin_dir/git" 2>/dev/null; then
    SILO_TEMP_DIRS+=("$bin_dir")
    export PATH="$bin_dir:$PATH"
  else
    rmdir "$bin_dir" >/dev/null 2>&1 || true
  fi
}

# APFS RAM disk on macOS: keeps temporary test directories on a real APFS volume in RAM so
# F_FULLFSYNC and clonefile run without NVMe flush latency, while keeping a short /tmp mount path
# for Unix domain sockets. Falls back silently to the caller's TMPDIR/ATELIER_TMP on non-macOS,
# when SILO_NO_RAMDISK=1, or when hdiutil/diskutil is unavailable (e.g. inside a restricted sandbox).

# reclaim_stale_ramdisks: detaches leftover SiloRam-<pid> virtual disk images whose owning PID
# is no longer alive (e.g. after SIGKILL or a crashed terminal session). Only volumes that already
# carry the SiloRam-<pid> name are touched; unnamed RAM disks are intentionally left alone.
reclaim_stale_ramdisks() {
  diskutil list 2>/dev/null | grep -q 'SiloRam' || return 0
  local pid cdev pdev mnt
  while IFS=$'\t' read -r pid cdev pdev mnt; do
    [ -n "$pid" ] && [ -n "$pdev" ] || continue
    [ "$pid" = "$$" ] && continue
    # Skip any RAM disk whose owning process is still alive (concurrent runs).
    ps -p "$pid" >/dev/null 2>&1 && continue
    # Safety belt: only detach virtual Disk Image backing disks, never physical drives.
    diskutil info "/dev/$pdev" 2>/dev/null | grep -q 'Protocol:.*Disk Image' || continue
    case "$mnt" in
      /tmp/sr-* | /private/tmp/sr-*)
        diskutil unmount force "$mnt" >/dev/null 2>&1 || true
        ;;
    esac
    if hdiutil detach -force "/dev/$pdev" >/dev/null 2>&1 ||
      { [ -n "$cdev" ] && hdiutil detach -force "/dev/$cdev" >/dev/null 2>&1; }; then
      case "$mnt" in
        /tmp/sr-* | /private/tmp/sr-*)
          rmdir "$mnt" >/dev/null 2>&1 || true
          ;;
      esac
      echo "reclaimed stale RAM disk SiloRam-$pid (/dev/$pdev)" >&2
    else
      echo "warning: failed to reclaim stale RAM disk SiloRam-$pid (/dev/$pdev)" >&2
    fi
  done < <(
    diskutil apfs list 2>/dev/null | awk '
      function flush_vol() {
        if (vpid != "" && pdev ~ /^disk[0-9]+$/) {
          print vpid "\t" cdev "\t" pdev "\t" vmnt
        }
        vpid = ""; vmnt = ""
      }
      /APFS Container Reference:/ {
        flush_vol()
        cdev = $NF; pdev = ""
        next
      }
      /APFS Physical Store Disk:/ {
        pdev = $NF
        next
      }
      /APFS Volume Disk \(Role\):/ {
        flush_vol()
        next
      }
      /Name:/ {
        line = $0
        sub(/^.*Name:[[:space:]]*/, "", line)
        sub(/[[:space:]]*\(.*$/, "", line)
        if (line ~ /^SiloRam-?[0-9]+$/) {
          vpid = line
          sub(/^SiloRam-?/, "", vpid)
        }
        next
      }
      /Mount Point:/ {
        if (vpid != "") {
          line = $0
          sub(/^.*Mount Point:[[:space:]]*/, "", line)
          if (line != "Not Mounted") vmnt = line
        }
        next
      }
      END { flush_vol() }
    '
  )
}

# cleanup_ramdisk: unmounts, detaches, and removes the active RAM disk mount point.
# Leaves any resource whose teardown failed recorded in its variable, warns on stderr, and
# returns non-zero so a later exit trap can retry and callers see the failure.
cleanup_ramdisk() {
  local rc=0 unmount_ok=1
  if [ -n "$SILO_RAMDISK_MNT" ]; then
    if ! diskutil unmount force "$SILO_RAMDISK_MNT" >/dev/null 2>&1; then
      unmount_ok=0
    fi
  fi
  if [ -n "$SILO_RAMDISK_DEV" ]; then
    if hdiutil detach -force "$SILO_RAMDISK_DEV" >/dev/null 2>&1; then
      SILO_RAMDISK_DEV=
      if [ -n "$SILO_RAMDISK_CONTAINER" ] && [ ! -e "$SILO_RAMDISK_CONTAINER" ]; then
        SILO_RAMDISK_CONTAINER=
      fi
    elif [ -n "$SILO_RAMDISK_CONTAINER" ] && hdiutil detach -force "$SILO_RAMDISK_CONTAINER" >/dev/null 2>&1; then
      SILO_RAMDISK_CONTAINER=
      if [ ! -e "$SILO_RAMDISK_DEV" ] || hdiutil detach -force "$SILO_RAMDISK_DEV" >/dev/null 2>&1; then
        SILO_RAMDISK_DEV=
      fi
    fi
    if [ -n "$SILO_RAMDISK_DEV" ]; then
      echo "warning: failed to detach RAM disk $SILO_RAMDISK_DEV" >&2
      rc=1
    fi
  fi
  if [ -n "$SILO_RAMDISK_CONTAINER" ]; then
    if hdiutil detach -force "$SILO_RAMDISK_CONTAINER" >/dev/null 2>&1; then
      SILO_RAMDISK_CONTAINER=
    else
      echo "warning: failed to detach APFS container $SILO_RAMDISK_CONTAINER" >&2
      rc=1
    fi
  fi
  if [ -n "$SILO_RAMDISK_MNT" ]; then
    # Remove the mount directory only after unmount or detach succeeded, so a failed unmount
    # whose detach also failed keeps SILO_RAMDISK_MNT for an exit-trap retry.
    if [ "$unmount_ok" -eq 1 ] || { [ -z "$SILO_RAMDISK_DEV" ] && [ -z "$SILO_RAMDISK_CONTAINER" ]; }; then
      if [ ! -d "$SILO_RAMDISK_MNT" ] || rmdir "$SILO_RAMDISK_MNT" >/dev/null 2>&1; then
        SILO_RAMDISK_MNT=
      else
        echo "warning: failed to remove RAM disk mount $SILO_RAMDISK_MNT" >&2
        rc=1
      fi
    else
      echo "warning: failed to unmount RAM disk $SILO_RAMDISK_MNT" >&2
      rc=1
    fi
  fi
  return "$rc"
}

cleanup_all() {
  stop_bg_jobs
  cleanup_temp_dirs
  if [ -n "$SILO_RAMDISK_MNT" ] || [ -n "$SILO_RAMDISK_CONTAINER" ] || [ -n "$SILO_RAMDISK_DEV" ]; then
    cleanup_ramdisk || true
  fi
}

trap 'cleanup_all' EXIT
trap 'cleanup_all; exit 130' INT
trap 'cleanup_all; exit 143' TERM

setup_ramdisk() {
  [ "$(uname -s)" = "Darwin" ] || return 0
  [ "${SILO_NO_RAMDISK:-0}" != "1" ] || return 0
  [ -z "${SILO_RAMDISK_MNT:-}" ] || return 0
  command -v hdiutil >/dev/null 2>&1 && command -v diskutil >/dev/null 2>&1 || return 0
  reclaim_stale_ramdisks
  local dev cdev_name cdev vol_name vdev_name vdev mnt
  # 1 GiB (2097152 * 512 B) APFS RAM disk.
  dev=$(hdiutil attach -nomount ram://2097152 2>/dev/null | awk '{print $1; exit}') || return 0
  [ -n "$dev" ] || return 0
  SILO_RAMDISK_DEV=$dev
  cdev_name=$(diskutil apfs createContainer "$dev" 2>/dev/null | awk '/^Disk from APFS operation:/ { print $NF }') || { cleanup_ramdisk || true; return 0; }
  [ -n "$cdev_name" ] || { cleanup_ramdisk || true; return 0; }
  cdev="/dev/$cdev_name"
  SILO_RAMDISK_CONTAINER=$cdev
  vol_name="SiloRam-$$"
  vdev_name=$(diskutil apfs addVolume "$cdev" APFS "$vol_name" -nomount 2>/dev/null | awk '/^Disk from APFS operation:/ { print $NF }') || { cleanup_ramdisk || true; return 0; }
  [ -n "$vdev_name" ] || { cleanup_ramdisk || true; return 0; }
  vdev="/dev/$vdev_name"
  mnt=$(mktemp -d /tmp/sr-XXXXXX 2>/dev/null) || { cleanup_ramdisk || true; return 0; }
  SILO_RAMDISK_MNT=$mnt
  if ! diskutil mount nobrowse -mountPoint "$mnt" "$vdev" >/dev/null 2>&1; then
    cleanup_ramdisk || true
    return 0
  fi
  export TMPDIR="$mnt"
  export ATELIER_TMP="$mnt"
}
