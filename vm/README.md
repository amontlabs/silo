# Linux VM stack

Build the [arm64 kernel](kernel/README.md), then build [libkrun](libkrun/README.md) and
[gvproxy](gvproxy/README.md) from their pinned sources and patch stacks.

Run `image/fetch-image.sh IMGDIR` to fetch and check the Ubuntu arm64 base image and
extract its ext4 filesystem. Run `KERNEL=/path/to/Image HELPER=/path/to/helper
image/prep-base.sh IMGDIR OUT` to prepare `OUT/disk.raw`. The helper boots the disk offline
and checks that the guest mounts ext4 directly on `/dev/vda`. The whole-disk layout lets the
kernel refuse raw writes to the mounted block device.
