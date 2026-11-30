#!/bin/bash
# Downloads Ubuntu 26.04's arm64 cloud image, kernel and initrd into $1, checks them against
# Ubuntu's SHA256SUMS, and converts them for libkrun with the Mac kit's helpers.
set -euo pipefail
D="$1"; KIT="$(cd "$(dirname "$0")/../../mac-test-kit" && pwd)"
URL=https://cloud-images.ubuntu.com/releases/26.04/release
IMG=ubuntu-26.04-server-cloudimg-arm64.img
VMLINUZ=ubuntu-26.04-server-cloudimg-arm64-vmlinuz-generic
INITRD=ubuntu-26.04-server-cloudimg-arm64-initrd-generic
mkdir -p "$D"; cd "$D"
curl -fsSL -o SHA256SUMS "$URL/SHA256SUMS"
curl -fsSL -o SHA256SUMS.unpacked "$URL/unpacked/SHA256SUMS"
get() { # base sums name
  [ -f "$3" ] || { curl -fSL --retry 2 -o "$3.part" "$1/$3"; mv "$3.part" "$3"; }
  want="$(grep " \*\{0,1\}$3\$" "$2" | awk '{print $1}')"
  have="$(shasum -a 256 "$3" | awk '{print $1}')"
  [ "$want" = "$have" ] || { echo "$3: sha256 mismatch"; rm -f "$3"; exit 1; }
  echo "$3 sha256 ok $have"
}
get "$URL" SHA256SUMS "$IMG"
get "$URL/unpacked" SHA256SUMS.unpacked "$VMLINUZ"
get "$URL/unpacked" SHA256SUMS.unpacked "$INITRD"
python3 -I "$KIT/py/linuxmain/qcow2raw.py" "$IMG" disk.raw
# 26.04's vmlinuz is a PE stub whose .linux section is the zstd zboot image; the kit's kernel.py
# reads zboot, and zstd needs Python 3.14 (Homebrew's python@3.14).
python3 -I "$(dirname "$0")/linux-section.py" "$VMLINUZ" zboot.efi
"${PY314:-/opt/homebrew/bin/python3.14}" -I "$KIT/py/linuxmain/kernel.py" zboot.efi Image
mv "$INITRD" initrd
rm -f "$IMG" "$VMLINUZ" zboot.efi
ls -la
