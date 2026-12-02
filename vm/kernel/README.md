# Silo's arm64 Linux kernel

Run `./build.sh WORKDIR` on arm64 Linux with a kernel build toolchain, curl, patch and xz.
The script checks the Linux 6.12.119 archive by SHA-256, applies `patches/` in numeric
order, and merges `silo-arm64.config` over arm64 defconfig. It checks the resolved
configuration before building `WORKDIR/Image` and saving `WORKDIR/config`.

Boot the image with `root=/dev/vda rw rootfstype=ext4 rootwait console=hvc0`.
The disk holds one ext4 filesystem on the device itself. The kernel builds in the
root disk driver and ext4 and disables initrd and writes to mounted block devices.

The report ring is outside guest RAM. The host changes the ring's generation while
vCPUs are stopped during restore or fork. Readers must use the format in the patch
stack, including the sequence and drop fields, and treat a generation change as a
boundary between report streams.
