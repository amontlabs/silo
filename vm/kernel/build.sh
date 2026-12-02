#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 ]]; then
  echo "usage: $0 WORKDIR" >&2
  exit 64
fi

here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$1"
work=$(cd "$1" && pwd)
version=6.12.119
archive="linux-$version.tar.xz"
checksum=143b287965acb9e270095b95894e59e2eba306d7e1f6b260d4ba74fca70c0333
cd "$work"
if [[ ! -f "$archive" ]]; then
  curl -fsSL "https://cdn.kernel.org/pub/linux/kernel/v6.x/$archive" -o "$archive.download"
  mv "$archive.download" "$archive"
fi
printf '%s  %s\n' "$checksum" "$archive" | sha256sum -c -

build=$(mktemp -d "$work/build.XXXXXX")
trap 'rm -rf "$build"' EXIT
tar -C "$build" -xf "$archive"
source="$build/linux-$version"
for file in "$here"/patches/*.patch; do
  patch --batch --forward --fuzz=0 -s -d "$source" -p1 < "$file"
done

out="$build/out"
mkdir "$out"
make -C "$source" O="$out" ARCH=arm64 defconfig
(cd "$out" && "$source/scripts/kconfig/merge_config.sh" -m .config "$here/silo-arm64.config")
make -C "$source" O="$out" ARCH=arm64 olddefconfig
"$here/check-config.sh" "$out/.config"
make -C "$source" O="$out" ARCH=arm64 -j"${JOBS:-$(nproc)}" Image
mv "$out/arch/arm64/boot/Image" "$work/Image"
mv "$out/.config" "$work/config"
