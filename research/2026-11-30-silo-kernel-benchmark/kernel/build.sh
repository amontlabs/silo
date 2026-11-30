#!/bin/bash
# Builds Silo's two arm64 kernels on an arm64 Linux machine (here a throwaway Ubuntu 26.04 computer
# on libkrun; see ../README.md): the 6.12 long-term release below, checked against kernel.org's
# SHA-256, with 0001-security-silo-report-ring.patch, the arm64 defconfig, silo.config merged
# over it, and for the second kernel silo-lsm.config as well.
#   base  CONFIG_SECURITY_SILO off: the patch's hooks compile to nothing
#   lsm   CONFIG_SECURITY_SILO on
# Needs gcc, make, flex, bison, bc, libelf-dev, libssl-dev, pahole (dwarves), curl, rsync.
# Run: build.sh WORKDIR [base|lsm|both]. Leaves WORKDIR/out/Image-{base,lsm} and their configs.
set -euo pipefail
VERSION=6.12.119
SHA256=143b287965acb9e270095b95894e59e2eba306d7e1f6b260d4ba74fca70c0333
here=$(cd "$(dirname "$0")" && pwd)
w=$1; which=${2:-both}
mkdir -p "$w/out"; cd "$w"
[ -f "linux-$VERSION.tar.xz" ] || curl -fsSLO "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$VERSION.tar.xz"
echo "$SHA256  linux-$VERSION.tar.xz" | sha256sum -c -
# Whenever the patch changed: a fresh patched tree, copied over the last one by content, so that
# only the files that differ get a new time and an incremental build stays correct.
want=$(sha256sum < "$here/0001-security-silo-report-ring.patch" | cut -d' ' -f1)
if [ "$(cat "linux-$VERSION/.silo-patch" 2>/dev/null)" != "$want" ]; then
  rm -rf fresh && mkdir fresh
  tar -C fresh -xf "linux-$VERSION.tar.xz"
  patch -s -d "fresh/linux-$VERSION" -p1 < "$here/0001-security-silo-report-ring.patch"
  echo "$want" > "fresh/linux-$VERSION/.silo-patch"
  mkdir -p "linux-$VERSION"
  rsync -rlc --delete "fresh/linux-$VERSION/" "linux-$VERSION/"
  rm -rf fresh
fi
echo "patch sha256 $want"
export KBUILD_BUILD_TIMESTAMP='2026-11-30' KBUILD_BUILD_USER=silo KBUILD_BUILD_HOST=kit KBUILD_BUILD_VERSION=1
build() { # NAME FRAGMENTS...
  local name=$1 o="$w/build-$1"; shift
  mkdir -p "$o"
  make -s -C "linux-$VERSION" O="$o" ARCH=arm64 defconfig
  (cd "$o" && "$w/linux-$VERSION/scripts/kconfig/merge_config.sh" -m .config "$@" > /dev/null)
  make -s -C "linux-$VERSION" O="$o" ARCH=arm64 olddefconfig
  # Every line of the fragments must have survived: a dependency kconfig dropped is a failure.
  local missing
  missing=$(cat "$@" | grep -E '^(CONFIG_|# CONFIG_)' | while read -r line; do grep -qxF "$line" "$o/.config" || echo "$line"; done)
  [ -z "$missing" ] || { echo "$name: dropped by kconfig:"; echo "$missing"; exit 1; }
  local t0=$SECONDS
  make -s -C "linux-$VERSION" O="$o" ARCH=arm64 -j"$(nproc)" Image
  echo "$name: built in $((SECONDS - t0)) s"
  cp "$o/arch/arm64/boot/Image" "$w/out/Image-$name"
  cp "$o/.config" "$w/out/config-$name"
  sha256sum "$w/out/Image-$name"
}
case $which in base|both) build base "$here/silo.config" ;; esac
case $which in lsm|both) build lsm "$here/silo.config" "$here/silo-lsm.config" ;; esac
gcc --version | head -1
