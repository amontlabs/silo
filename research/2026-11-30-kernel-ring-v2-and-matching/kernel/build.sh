#!/bin/bash
# Builds Silo's arm64 kernels on an arm64 Linux machine (here a throwaway Ubuntu 26.04 computer on
# libkrun, scripts/kb.sh): Linux 6.12.119 checked against kernel.org's SHA-256, with
# 0001-security-silo-report-ring-v2.patch, the arm64 defconfig and fragments merged over it:
#   base-full  silo.config (2026-11-30-silo-kernel-benchmark's fragment), the ring compiled out
#   v2-full    silo.config + silo-lsm.config
#   base-slim  silo.config + slim.config
#   v2-slim    silo.config + slim.config + silo-lsm.config
# Each build starts from an empty output folder, so its time is a clean build's.
# Needs gcc, make, flex, bison, bc, libelf-dev, libssl-dev, pahole (dwarves), curl, rsync.
# Run: build.sh WORKDIR KIT NAME...   (KIT holds this folder's files and silo.config).
# Leaves WORKDIR/out/Image-NAME, config-NAME, build-NAME.txt (time, sizes, SHA-256) and
# make-NAME.log.
set -euo pipefail
VERSION=6.12.119
SHA256=143b287965acb9e270095b95894e59e2eba306d7e1f6b260d4ba74fca70c0333
w=$1 kit=$2; shift 2
mkdir -p "$w/out"; cd "$w"
[ -f "linux-$VERSION.tar.xz" ] || curl -fsSLO "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$VERSION.tar.xz"
echo "$SHA256  linux-$VERSION.tar.xz" | sha256sum -c -
# Whenever the patch changed: a fresh patched tree, copied over the last one by content, so that
# only the files that differ get a new time and an incremental build stays correct.
want=$(sha256sum < "$kit/0001-security-silo-report-ring-v2.patch" | cut -d' ' -f1)
if [ "$(cat "linux-$VERSION/.silo-patch" 2>/dev/null)" != "$want" ]; then
  rm -rf fresh && mkdir fresh
  tar -C fresh -xf "linux-$VERSION.tar.xz"
  patch -s -d "fresh/linux-$VERSION" -p1 < "$kit/0001-security-silo-report-ring-v2.patch"
  echo "$want" > "fresh/linux-$VERSION/.silo-patch"
  mkdir -p "linux-$VERSION"
  rsync -rlc --delete "fresh/linux-$VERSION/" "linux-$VERSION/"
  rm -rf fresh
fi
echo "patch sha256 $want"
export KBUILD_BUILD_TIMESTAMP='2026-11-30' KBUILD_BUILD_USER=silo KBUILD_BUILD_HOST=kit KBUILD_BUILD_VERSION=1

# Every line of the fragments must hold in the result, the last line about a symbol winning: a
# value kconfig dropped (a dependency left off) is a failure.
check() { # CONFIG FRAGMENTS...
  local c=$1; shift
  cat "$@" | grep -E '^(CONFIG_|# CONFIG_)' | awk '{ s = ($1 == "#") ? $2 : substr($1, 1, index($1, "=") - 1); last[s] = $0; order[s] = NR }
    END { for (s in last) print order[s] "\t" last[s] }' | sort -n | cut -f2- | while read -r line; do
    case "$line" in
      "# CONFIG_"*) s=${line#\# }; s=${s%% *}; grep -qE "^$s=[ym]" "$c" && echo "$line" || true ;;
      *) grep -qxF "$line" "$c" || echo "$line" ;;
    esac
  done
}

build() { # NAME FRAGMENTS...
  local name=$1 o="$w/build-$1"; shift
  rm -rf "$o"; mkdir -p "$o"
  make -s -C "linux-$VERSION" O="$o" ARCH=arm64 defconfig
  (cd "$o" && "$w/linux-$VERSION/scripts/kconfig/merge_config.sh" -m .config "$@" > /dev/null)
  make -s -C "linux-$VERSION" O="$o" ARCH=arm64 olddefconfig
  local missing; missing=$(check "$o/.config" "$@")
  [ -z "$missing" ] || { echo "$name: not as the fragments say:"; echo "$missing"; exit 1; }
  local t0; t0=$(date +%s.%N)
  make -s -C "linux-$VERSION" O="$o" ARCH=arm64 -j"$(nproc)" Image > "$w/out/make-$name.log" 2>&1 ||
    { grep -E -A3 'error|Error' "$w/out/make-$name.log" | head -60; exit 1; }
  grep -E 'warning:' "$w/out/make-$name.log" | grep -E 'silo|fsnotify|sync\.c|fops\.c|virtio_net|tcp_output|cgroup\.c' | head -20 || true
  local t1; t1=$(date +%s.%N)
  cp "$o/arch/arm64/boot/Image" "$w/out/Image-$name"
  cp "$o/.config" "$w/out/config-$name"
  { echo "name $name"; echo "seconds $(echo "$t1 - $t0" | bc)"; echo "jobs $(nproc)";
    echo "image_bytes $(stat -c %s "$o/arch/arm64/boot/Image")"; echo "vmlinux_bytes $(stat -c %s "$o/vmlinux")";
    echo "sha256 $(sha256sum "$o/arch/arm64/boot/Image" | cut -d' ' -f1)"; gcc --version | head -1; } > "$w/out/build-$name.txt"
  cat "$w/out/build-$name.txt"
}

for name in "$@"; do
  case $name in
    base-full) build "$name" "$kit/silo.config" ;;
    v2-full) build "$name" "$kit/silo.config" "$kit/silo-lsm.config" ;;
    base-slim) build "$name" "$kit/silo.config" "$kit/slim.config" ;;
    v2-slim) build "$name" "$kit/silo.config" "$kit/slim.config" "$kit/silo-lsm.config" ;;
    *) echo "unknown kernel $name"; exit 2 ;;
  esac
done
