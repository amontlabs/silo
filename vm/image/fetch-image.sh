#!/bin/bash
# Downloads Ubuntu 26.04's arm64 cloud image into DIR, checks it against Ubuntu's SHA256SUMS, and
# leaves DIR/rootfs.raw: the image's root filesystem alone, ext4 on the whole disk with no
# partition table, its /etc/fstab mounting only /. Silo boots it as /dev/vda with its own kernel,
# no initrd, so Ubuntu's kernel and initrd are not fetched.
#
#   fetch-image.sh DIR
#
# Needs curl, shasum and python3. Re-running it reuses a download whose sum still matches.
set -euo pipefail
[ $# -eq 1 ] || { echo "usage: $0 DIR" >&2; exit 64; }
D="$1"
HERE="$(cd "$(dirname "$0")" && pwd)"
URL="${UBUNTU_URL:-https://cloud-images.ubuntu.com/releases/26.04/release}"
IMG=ubuntu-26.04-server-cloudimg-arm64.img

mkdir -p "$D"
cd "$D"
curl -fsSL -o SHA256SUMS.part "$URL/SHA256SUMS"
mv SHA256SUMS.part SHA256SUMS

want="$(awk -v n="$IMG" '$2 == n || $2 == "*" n { print $1 }' SHA256SUMS)"
[ "$(printf '%s\n' "$want" | grep -c .)" -eq 1 ] || { echo "$IMG: not listed once in SHA256SUMS" >&2; exit 1; }
sum() { shasum -a 256 "$1" | awk '{print $1}'; }
if [ ! -f "$IMG" ] || [ "$(sum "$IMG")" != "$want" ]; then
  rm -f "$IMG"
  curl -fSL --retry 2 -o "$IMG.part" "$URL/$IMG"
  mv "$IMG.part" "$IMG"
fi
have="$(sum "$IMG")"
[ "$have" = "$want" ] || { echo "$IMG: sha256 $have, SHA256SUMS says $want" >&2; rm -f "$IMG"; exit 1; }
echo "$IMG sha256 ok $have"

trap 'rm -f disk.raw rootfs.raw.part' EXIT
python3 -I "$HERE/diskprep.py" qcow2raw "$IMG" disk.raw
python3 -I "$HERE/diskprep.py" rootfs disk.raw rootfs.raw.part
rm -f disk.raw
python3 -I "$HERE/diskprep.py" fstab rootfs.raw.part > fstab.txt
python3 -I "$HERE/diskprep.py" check rootfs.raw.part
mv rootfs.raw.part rootfs.raw
echo "$have  $IMG" > rootfs.raw.source
ls -ls rootfs.raw
