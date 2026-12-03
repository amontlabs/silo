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

# prefer_direct_git: on macOS, /usr/bin/git is an xcrun shim that adds process-launch overhead
# to every git call. When git resolves to /usr/bin/git, prepend the real binary's directory.
prefer_direct_git() {
  [ "$(uname -s)" = "Darwin" ] || return 0
  [ "$(command -v git 2>/dev/null || true)" = "/usr/bin/git" ] || return 0
  command -v xcrun >/dev/null 2>&1 || return 0
  local real_git dir
  real_git=$(xcrun -f git 2>/dev/null) || return 0
  dir=$(dirname "$real_git")
  if [ -x "$dir/git" ]; then
    export PATH="$dir:$PATH"
  fi
}

# APFS RAM disk on macOS: keeps temporary test directories on a real APFS volume in RAM so
# F_FULLFSYNC and clonefile run without NVMe flush latency, while keeping a short /tmp mount path
# for Unix domain sockets. Falls back silently to the caller's TMPDIR/ATELIER_TMP on non-macOS,
# when SILO_NO_RAMDISK=1, or when hdiutil/diskutil is unavailable (e.g. inside a restricted sandbox).
SILO_RAMDISK_DEV=
SILO_RAMDISK_CONTAINER=
SILO_RAMDISK_MNT=

cleanup_ramdisk() {
  local mnt=$SILO_RAMDISK_MNT cdev=$SILO_RAMDISK_CONTAINER dev=$SILO_RAMDISK_DEV
  SILO_RAMDISK_MNT=
  SILO_RAMDISK_CONTAINER=
  SILO_RAMDISK_DEV=
  if [ -n "$mnt" ]; then
    diskutil unmount force "$mnt" >/dev/null 2>&1 || true
    rmdir "$mnt" >/dev/null 2>&1 || true
  fi
  if [ -n "$cdev" ]; then
    hdiutil detach -force "$cdev" >/dev/null 2>&1 || true
  fi
  if [ -n "$dev" ]; then
    hdiutil detach -force "$dev" >/dev/null 2>&1 || true
  fi
}

setup_ramdisk() {
  [ "$(uname -s)" = "Darwin" ] || return 0
  [ "${SILO_NO_RAMDISK:-0}" != "1" ] || return 0
  [ -z "${SILO_RAMDISK_MNT:-}" ] || return 0
  command -v hdiutil >/dev/null 2>&1 && command -v diskutil >/dev/null 2>&1 || return 0
  local dev cdev_name cdev vol_name vdev_name vdev mnt
  # 1 GiB (2097152 * 512 B) APFS RAM disk.
  dev=$(hdiutil attach -nomount ram://2097152 2>/dev/null | awk '{print $1; exit}') || return 0
  [ -n "$dev" ] || return 0
  SILO_RAMDISK_DEV=$dev
  trap 'cleanup_ramdisk' EXIT
  trap 'cleanup_ramdisk; exit 130' INT
  trap 'cleanup_ramdisk; exit 143' TERM
  cdev_name=$(diskutil apfs createContainer "$dev" 2>/dev/null | awk '/^Disk from APFS operation:/ { print $NF }') || { cleanup_ramdisk; return 0; }
  [ -n "$cdev_name" ] || { cleanup_ramdisk; return 0; }
  cdev="/dev/$cdev_name"
  SILO_RAMDISK_CONTAINER=$cdev
  vol_name="SiloRam$$"
  vdev_name=$(diskutil apfs addVolume "$cdev" APFS "$vol_name" -nomount 2>/dev/null | awk '/^Disk from APFS operation:/ { print $NF }') || { cleanup_ramdisk; return 0; }
  [ -n "$vdev_name" ] || { cleanup_ramdisk; return 0; }
  vdev="/dev/$vdev_name"
  mnt=$(mktemp -d /tmp/sr-XXXXXX 2>/dev/null) || { cleanup_ramdisk; return 0; }
  SILO_RAMDISK_MNT=$mnt
  if ! diskutil mount nobrowse -mountPoint "$mnt" "$vdev" >/dev/null 2>&1; then
    cleanup_ramdisk
    return 0
  fi
  export TMPDIR="$mnt"
  export ATELIER_TMP="$mnt"
}
