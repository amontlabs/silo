#!/usr/bin/env python3
"""Turns Ubuntu's arm64 cloud image into a whole-disk ext4 root filesystem for Silo, from outside,
with no mount and no tool beyond Python's standard library.

  diskprep.py qcow2raw IN.qcow2 OUT.raw   the qcow2 image as a raw disk (GPT, partitions)
  diskprep.py rootfs DISK.raw OUT.raw     the partition labelled cloudimg-rootfs, alone
  diskprep.py fstab ROOTFS.raw            comments out every /etc/fstab line but the root's
  diskprep.py check ROOTFS.raw            refuses anything but ext4 on the whole disk

Silo's root filesystem sits on the whole of /dev/vda, with no partition table. The kernel's
CONFIG_BLK_DEV_WRITE_MOUNTED=n then refuses every write open of the disk while it is mounted, and a
loop device over it can only read. With root in a partition, the same option leaves /dev/vda and a
loop device over it writable, and root in the computer could write the journal behind the kernel.
"""
import os, struct, sys, zlib

class Refused(Exception):
    """The input is not the shape this script expects; nothing usable was written."""

def u16(b, o): return struct.unpack_from('<H', b, o)[0]
def u32(b, o): return struct.unpack_from('<I', b, o)[0]
def u64(b, o): return struct.unpack_from('<Q', b, o)[0]

COPY_CHUNK = 8 << 20

# --- qcow2 ---------------------------------------------------------------------------------------

def qcow2raw(src, dst):
    """Version 3 only, no backing file, no encryption, no snapshots, deflate compression."""
    f = open(src, 'rb')
    h = f.read(112)
    if h[:4] != b'QFI\xfb':
        raise Refused('qcow2: magic')
    (version, backing_off, backing_len, cluster_bits, size, crypt, l1_size, l1_off, _rt_off,
     _rt_clusters, nsnap, _snap_off) = struct.unpack('>IQIIQIIQQIIQ', h[4:72])
    incompat, _compat, _autoclear, _refbits, hdr_len = struct.unpack('>QQQII', h[72:104])
    if version != 3: raise Refused('qcow2: version')
    if backing_off or backing_len: raise Refused('qcow2: backing file')
    if crypt: raise Refused('qcow2: encrypted')
    if nsnap: raise Refused('qcow2: snapshots')
    if incompat & ~0x1:                       # bit 0, "dirty", changes nothing for a reader
        raise Refused(f'qcow2: incompatible features {incompat:#x}')
    if hdr_len > 104 and h[104] != 0:
        raise Refused('qcow2: compression other than deflate')
    if not 9 <= cluster_bits <= 21: raise Refused('qcow2: cluster bits')
    cs = 1 << cluster_bits
    per_l2 = cs // 8
    if l1_size * per_l2 * cs < size: raise Refused('qcow2: L1 table too small')
    flen = os.fstat(f.fileno()).st_size
    f.seek(l1_off)
    l1 = struct.unpack(f'>{l1_size}Q', f.read(8 * l1_size))
    with open(dst, 'wb') as out:
        out.truncate(size)
        for i, e1 in enumerate(l1):
            l2_off = e1 & 0x00FFFFFFFFFFFE00
            if not l2_off:
                continue
            if l2_off + cs > flen: raise Refused('qcow2: L2 table past end')
            f.seek(l2_off)
            l2 = struct.unpack(f'>{per_l2}Q', f.read(cs))
            for j, e2 in enumerate(l2):
                vaddr = (i * per_l2 + j) * cs
                if vaddr >= size:
                    break
                if e2 & (1 << 62):            # compressed cluster
                    x = 62 - (cluster_bits - 8)
                    off = e2 & ((1 << x) - 1)
                    nsec = ((e2 >> x) & ((1 << (62 - x)) - 1)) + 1
                    f.seek(off)
                    data = zlib.decompressobj(-12).decompress(f.read(nsec * 512 - (off & 511)), cs)
                    if len(data) != cs: raise Refused('qcow2: compressed cluster size')
                elif e2 & 1:                  # reads as zeroes; the sparse output already does
                    continue
                else:
                    off = e2 & 0x00FFFFFFFFFFFE00
                    if not off:
                        continue
                    if off + cs > flen: raise Refused('qcow2: cluster past end')
                    f.seek(off)
                    data = f.read(cs)
                out.seek(vaddr)
                out.write(data[:size - vaddr])
    print(f'raw disk: {size} bytes')

# --- GPT -----------------------------------------------------------------------------------------

def rootfs(disk, dst, label='cloudimg-rootfs'):
    """Copies the one GPT partition named LABEL into DST, so the filesystem starts at byte 0."""
    with open(disk, 'rb') as f:
        f.seek(512)
        hdr = f.read(92)
        if hdr[:8] != b'EFI PART':
            raise Refused('gpt: no header at LBA 1')
        entries_lba, n, esize = u64(hdr, 72), u32(hdr, 80), u32(hdr, 84)
        if esize < 128 or n > 1024:
            raise Refused('gpt: entry size or count')
        f.seek(entries_lba * 512)
        table = f.read(n * esize)
        found = []
        for k in range(n):
            e = table[k * esize:(k + 1) * esize]
            if e[:16] == b'\0' * 16:
                continue
            name = e[56:128].decode('utf-16-le').rstrip('\0')
            if name == label:
                found.append((u64(e, 32), u64(e, 40)))
        if len(found) != 1:
            raise Refused(f'gpt: {len(found)} partitions named {label}')
        first, last = found[0]
        start, length = first * 512, (last - first + 1) * 512
        f.seek(start + 1024)
        sb = f.read(1024)
        if u16(sb, 56) != 0xEF53:
            raise Refused('rootfs: partition is not ext4')
        f.seek(start)
        with open(dst, 'wb') as out:
            left = length
            while left:
                b = f.read(min(COPY_CHUNK, left))
                if not b:
                    raise Refused('rootfs: partition past end of disk')
                if b.count(0) == len(b):
                    out.seek(len(b), 1)       # keep the copy sparse
                else:
                    out.write(b)
                left -= len(b)
            out.truncate(length)
    print(f'rootfs: {length} bytes from sector {first}')

# --- ext4, read in place, one data edit ----------------------------------------------------------

INCOMPAT_RECOVER, INCOMPAT_EXTENTS, INCOMPAT_64BIT, INCOMPAT_INLINE = 0x4, 0x40, 0x80, 0x8000

class Ext4:
    def __init__(self, path, write=False):
        self.f = open(path, 'r+b' if write else 'rb')
        sb = self.raw(1024, 1024)
        if u16(sb, 56) != 0xEF53:
            raise Refused('ext4: no superblock at byte 1024')
        self.bs = 1024 << u32(sb, 24)
        incompat = u32(sb, 0x60)
        if incompat & INCOMPAT_RECOVER:
            raise Refused('ext4: journal needs recovery')
        if incompat & INCOMPAT_INLINE:
            raise Refused('ext4: inline data')
        self.ipg = u32(sb, 40)
        self.isize = u16(sb, 88) if u32(sb, 76) >= 1 else 128
        self.first_data = u32(sb, 20)
        self.desc_size = u16(sb, 0xFE) if incompat & INCOMPAT_64BIT else 32
        self.blocks = u32(sb, 4) | ((u32(sb, 0x150) << 32) if incompat & INCOMPAT_64BIT else 0)
        self.sb = sb

    def raw(self, off, n):
        self.f.seek(off)
        b = self.f.read(n)
        if len(b) != n:
            raise Refused('ext4: short read')
        return b

    def inode(self, ino):
        g, i = divmod(ino - 1, self.ipg)
        doff = (self.first_data + 1) * self.bs + g * self.desc_size
        d = self.raw(doff, self.desc_size)
        table = u32(d, 8) | ((u32(d, 0x28) << 32) if self.desc_size >= 64 else 0)
        return self.raw(table * self.bs + i * self.isize, self.isize)

    def extents(self, ino_bytes):
        if not u32(ino_bytes, 32) & 0x80000:
            raise Refused('ext4: file without extents')
        out = []
        def node(b, depth_left):
            if u16(b, 0) != 0xF30A or depth_left == 0:
                raise Refused('ext4: extent tree')
            entries, depth = u16(b, 2), u16(b, 6)
            for k in range(entries):
                e = 12 + 12 * k
                if depth == 0:
                    lblk, ln, hi, lo = u32(b, e), u16(b, e + 4), u16(b, e + 6), u32(b, e + 8)
                    if ln > 32768:
                        raise Refused('ext4: unwritten extent')
                    out.append((lblk, lo | (hi << 32), ln))
                else:
                    node(self.raw((u32(b, e + 4) | (u16(b, e + 8) << 32)) * self.bs, self.bs),
                         depth_left - 1)
        node(ino_bytes[40:100], 5)
        return sorted(out)

    def lookup(self, path):
        ino = 2
        for name in path.strip('/').split('/'):
            node = self.inode(ino)
            if u16(node, 0) & 0xF000 != 0x4000:
                raise Refused(f'ext4: {name}: parent is not a directory')
            nxt = None
            for _l, pblk, ln in self.extents(node):
                for blk in range(pblk, pblk + ln):
                    b = self.raw(blk * self.bs, self.bs)
                    o = 0
                    while o < self.bs:
                        dino, rec, nlen = u32(b, o), u16(b, o + 4), b[o + 6]
                        if rec < 8 or o + rec > self.bs:
                            raise Refused('ext4: directory entry')
                        if dino and b[o + 8:o + 8 + nlen] == name.encode():
                            nxt = dino
                        o += rec
            if nxt is None:
                raise Refused(f'ext4: {path}: not found')
            ino = nxt
        return ino

    def regular_file(self, path):
        """(size, [(byte offset on disk, length)]) of a regular file's data."""
        node = self.inode(self.lookup(path))
        if u16(node, 0) & 0xF000 != 0x8000:
            raise Refused(f'ext4: {path}: not a regular file')
        size = u32(node, 4) | (u32(node, 108) << 32)
        pieces, want = [], 0
        for lblk, pblk, ln in self.extents(node):
            if lblk * self.bs != want:
                raise Refused(f'ext4: {path}: hole in file')
            n = min(ln * self.bs, size - want)
            if n <= 0:
                break
            pieces.append((pblk * self.bs, n))
            want += n
        if want != size:
            raise Refused(f'ext4: {path}: extents do not cover its size')
        return size, pieces

def fstab(img):
    """Comments out, in place and at the same length, every /etc/fstab entry but the root's.

    The cloud image mounts /boot and /boot/efi from partitions that a whole-disk root does not
    have, and a missing mount drops systemd into emergency mode. Silo boots its own kernel from
    the Mac, so neither is needed. File data is outside ext4's metadata checksums, so changing its
    bytes without changing its size leaves the filesystem consistent."""
    fs = Ext4(img, write=True)
    size, pieces = fs.regular_file('/etc/fstab')
    data = b''.join(fs.raw(off, n) for off, n in pieces)
    lines, out, kept = data.split(b'\n'), [], 0
    for line in lines:
        fields = line.split()
        if fields and not fields[0].startswith(b'#') and len(fields) >= 2:
            if fields[1] == b'/':
                kept += 1
            else:
                line = b'#' + line[1:]
        out.append(line)
    if kept != 1:
        raise Refused(f'fstab: {kept} root entries')
    new = b'\n'.join(out)
    assert len(new) == size
    o = 0
    for off, n in pieces:
        fs.f.seek(off)
        fs.f.write(new[o:o + n])
        o += n
    fs.f.close()
    sys.stdout.write(new.decode(errors='replace'))

def check(img):
    """The image is ext4 from byte 0, with nothing a partition table would leave."""
    with open(img, 'rb') as f:
        head = f.read(2048)
    if head[510:512] == b'\x55\xaa':
        raise Refused('check: an MBR signature at byte 510')
    if head[512:520] == b'EFI PART':
        raise Refused('check: a GPT header at byte 512')
    fs = Ext4(img)
    if not u32(fs.sb, 0x60) & INCOMPAT_EXTENTS:
        raise Refused('check: ext4 without extents')
    if fs.blocks * fs.bs > os.path.getsize(img):
        raise Refused('check: filesystem larger than the image')
    label = fs.sb[0x78:0x88].rstrip(b'\0').decode(errors='replace')
    print(f'whole-disk ext4: {fs.blocks} blocks of {fs.bs}, label {label!r}')

def main(argv):
    cmds = {'qcow2raw': (qcow2raw, 2), 'rootfs': (rootfs, 2), 'fstab': (fstab, 1), 'check': (check, 1)}
    if len(argv) < 2 or argv[1] not in cmds or len(argv) - 2 != cmds[argv[1]][1]:
        sys.stderr.write(__doc__)
        return 64
    try:
        cmds[argv[1]][0](*argv[2:])
    except Refused as e:
        print(f'refused: {e}', file=sys.stderr)
        return 2
    return 0

if __name__ == '__main__':
    sys.exit(main(sys.argv))
