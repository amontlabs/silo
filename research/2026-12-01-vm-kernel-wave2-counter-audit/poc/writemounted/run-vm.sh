#!/bin/bash
# Does CONFIG_BLK_DEV_WRITE_MOUNTED=n keep root inside a computer from writing its mounted root
# filesystem? Boots a Linux kernel twice under QEMU/KVM, with bdev_allow_write_mounted=0 (what the
# config option sets) and =1, on two disks: vda with a GPT and ext4 in partition 1 (as Silo's
# computers boot from /dev/vda1), vdb with ext4 on the whole disk. The guest mounts both and tries
# to write each way.
#
#     run-vm.sh WORKDIR KERNEL QEMU_ROOT
#
# KERNEL: a bzImage with virtio-blk, ext4 and loop built in (Ubuntu 26.04's 7.0.0-43-generic was
# used). QEMU_ROOT: where qemu-system-x86, its libraries and seabios were unpacked with dpkg -x.
# Needs sudo for losetup, mkfs and /dev/kvm. Nothing is installed.
set -euo pipefail
W=$1 KERNEL=$2 Q=$3
mkdir -p "$W/ird/bin" "$W/ird/dev" "$W/ird/proc" "$W/ird/sys" "$W/ird/mnt"
cd "$W"
cp "$(command -v busybox)" ird/bin/
cat > ird/init <<"EOF"
#!/bin/busybox sh
/bin/busybox --install -s /bin; mkdir -p /tmp /mnt2
mount -t proc proc /proc; mount -t sysfs sysfs /sys; mount -t devtmpfs dev /dev
mount -t ext4 /dev/vda1 /mnt && echo "== /dev/vda1 mounted on /mnt"
t() { if dd if=/dev/zero of=$1 bs=4096 count=1 seek=$2 conv=notrunc,fsync 2>/tmp/e; then echo "WRITE $1 @block $2: ALLOWED"; else echo "WRITE $1 @block $2: REFUSED ($(tail -1 /tmp/e))"; fi; }
t /dev/vda1 100
t /dev/vda 2148
echo "== same bytes through the whole disk: vda1 starts at sector $(cat /sys/block/vda/vda1/start)"
mount -t ext4 /dev/vdb /mnt2 && echo "== /dev/vdb (no partition table) mounted"
t /dev/vdb 100
losetup -o $(( $(cat /sys/block/vda/vda1/start) * 512 )) /dev/loop0 /dev/vda 2>/tmp/e && echo "LOOP over /dev/vda at vda1 offset: ALLOWED" || echo "LOOP: REFUSED $(cat /tmp/e)"
t /dev/loop0 100
# busybox's losetup falls back to a read-only loop when it cannot open the file for writing.
losetup /dev/loop1 /dev/vdb 2>/tmp/e && echo "LOOP over /dev/vdb: set up (ro=$(cat /sys/block/loop1/ro))" || echo "LOOP over /dev/vdb: REFUSED ($(cat /tmp/e))"
t /dev/loop1 100
umount /mnt && echo "== umount /dev/vda1" && t /dev/vda1 100
echo o > /proc/sysrq-trigger
EOF
chmod +x ird/init
(cd ird && find . | cpio -o -H newc 2>/dev/null | gzip > ../ird.cpio.gz)
sudo cp "$KERNEL" vmlinuz
sudo chown "$USER" vmlinuz
rm -f disk.img disk2.img
truncate -s 64M disk.img
echo "start=2048, type=L" | sfdisk -q disk.img
LO=$(sudo losetup -fP --show disk.img)
sudo mkfs.ext4 -q "${LO}p1"
sudo losetup -d "$LO"
truncate -s 32M disk2.img
mkfs.ext4 -q -F disk2.img
L=$Q/usr/lib/x86_64-linux-gnu:$Q/lib/x86_64-linux-gnu
for A in "bdev_allow_write_mounted=0" "bdev_allow_write_mounted=1"; do
  echo "######## boot with: [$A]"
  sudo env LD_LIBRARY_PATH="$L" "$Q/usr/bin/qemu-system-x86_64" -L "$Q/usr/share/qemu" -nic none -enable-kvm \
    -m 512 -nographic -no-reboot -kernel vmlinuz -initrd ird.cpio.gz -append "console=ttyS0 panic=-1 quiet $A" \
    -drive file=disk.img,format=raw,if=virtio -drive file=disk2.img,format=raw,if=virtio > boot.log 2>&1 || true
  grep -E "^(==|WRITE|LOOP|BLKDISCARD)" boot.log | tr -d "\r"
done
