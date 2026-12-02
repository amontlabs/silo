"""ext4 for Probe B, written for this probe: this Mac has no e2fsprogs and no Linux to make one.

`Writer` makes an image and changes it the way a mounted ext4 does: each change goes to the jbd2
journal as a transaction, and reaches its home block only at a checkpoint. `Image` reads one:
the superblock, the group descriptors, the bitmaps and the journal. It replays the journal and
lists the runs of free blocks.

The image is ext4 with 4 KiB blocks, 256-byte inodes, extents, file types in directories and an
internal journal (version 2, with revoke records). It has no checksums, no flex_bg, no 64bit and
no inline data, so every bitmap is at a fixed place and is always written. `Image` refuses an
image with any other feature: a scrubber that does not know a feature must not punch.
"""
import os, struct

BS = 4096
BPG = 32768                        # blocks per group: the bits of one bitmap block
ISIZE = 256
JMAGIC = 0xC03B3998
HAS_JOURNAL = 0x4
FILETYPE, RECOVER, EXTENTS = 0x2, 0x4, 0x40
SPARSE_SUPER, LARGE_FILE, EXTRA_ISIZE = 0x1, 0x2, 0x40
EXTENTS_FL = 0x80000
ROOT, JOURNAL_INO, FIRST_INO = 2, 8, 11
J_DESCRIPTOR, J_COMMIT, J_SUPER, J_REVOKE = 1, 2, 4, 5
UUID = bytes.fromhex('51105110511051105110511051105110')


class Refused(Exception):
    """The image is not one this code may change."""


def has_super(g):
    """sparse_super: a copy of the superblock in groups 0, 1 and the powers of 3, 5 and 7."""
    if g < 2:
        return True
    for base in (3, 5, 7):
        n = base
        while n < g:
            n *= base
        if n == g:
            return True
    return False


class Layout:
    """Where everything is, from the image's size and the inodes per group."""

    def __init__(self, blocks, ipg):
        self.blocks, self.ipg = blocks, ipg
        self.groups = (blocks + BPG - 1) // BPG
        self.gdt_blocks = (self.groups * 32 + BS - 1) // BS
        self.itable_blocks = ipg * ISIZE // BS

    def base(self, g):
        return g * BPG

    def group_blocks(self, g):
        return min(BPG, self.blocks - g * BPG)

    def block_bitmap(self, g):
        return self.base(g) + (1 + self.gdt_blocks if has_super(g) else 0)

    def inode_bitmap(self, g):
        return self.block_bitmap(g) + 1

    def itable(self, g):
        return self.block_bitmap(g) + 2

    def first_data(self, g):
        return self.itable(g) + self.itable_blocks

    def inode_at(self, ino):
        g, i = divmod(ino - 1, self.ipg)
        return self.itable(g) + i * ISIZE // BS, i * ISIZE % BS


def runs_of_zero_bits(bitmap, nbits):
    """(first, length) of each run of clear bits among the first nbits of a bitmap."""
    value = int.from_bytes(bitmap, 'little') | (-1 << nbits)
    free = ~value & ((1 << nbits) - 1)
    out = []
    while free:
        start = (free & -free).bit_length() - 1
        after = free >> start
        length = (~after & (after + 1)).bit_length() - 1
        out.append((start, length))
        free &= ~(((1 << length) - 1) << start)
    return out


def extents_of(inode):
    """(logical block, physical block, length) from an inode whose extents fit in the inode."""
    magic, entries, _, depth = struct.unpack_from('<HHHH', inode, 0x28)
    if not struct.unpack_from('<I', inode, 0x20)[0] & EXTENTS_FL or magic != 0xF30A or depth:
        raise Refused('an inode without extents held in the inode itself')
    out = []
    for k in range(entries):
        lblk, length, hi, lo = struct.unpack_from('<IHHI', inode, 0x28 + 12 + 12 * k)
        out.append((lblk, lo | hi << 32, length))
    return out


class Image:
    """An ext4 image read from outside. `write` opens it for the scrubber."""

    def __init__(self, path, write=False):
        self.fd = os.open(path, os.O_RDWR if write else os.O_RDONLY)
        self.size = os.fstat(self.fd).st_size
        sb = self.sb = bytearray(os.pread(self.fd, 1024, 1024))
        if struct.unpack_from('<H', sb, 0x38)[0] != 0xEF53:
            raise Refused('not ext4')
        self.compat, self.incompat, self.ro_compat = struct.unpack_from('<III', sb, 0x5C)
        if self.incompat & ~(FILETYPE | RECOVER | EXTENTS) or not self.incompat & EXTENTS \
                or self.ro_compat & ~(SPARSE_SUPER | LARGE_FILE | EXTRA_ISIZE) \
                or not self.compat & HAS_JOURNAL or self.compat & ~HAS_JOURNAL:
            raise Refused('features %#x %#x %#x' % (self.compat, self.incompat, self.ro_compat))
        blocks, log_bs, bpg, ipg = (struct.unpack_from('<I', sb, o)[0] for o in (4, 24, 32, 40))
        if log_bs != 2 or bpg != BPG or struct.unpack_from('<H', sb, 0x58)[0] != ISIZE \
                or struct.unpack_from('<I', sb, 0x14)[0] != 0 or blocks * BS > self.size:
            raise Refused('geometry')
        self.lay = Layout(blocks, ipg)
        gdt = b''.join(self.block(1 + i) for i in range(self.lay.gdt_blocks))
        self.gd = [struct.unpack_from('<IIIHHH', gdt, g * 32) for g in range(self.lay.groups)]
        for g, d in enumerate(self.gd):
            if d[:3] != (self.lay.block_bitmap(g), self.lay.inode_bitmap(g), self.lay.itable(g)):
                raise Refused('group %d is not where this layout puts it' % g)
        if struct.unpack_from('<I', sb, 0xE0)[0] != JOURNAL_INO:
            raise Refused('journal inode')
        self.jextents = [(p, n) for _, p, n in extents_of(self.inode(JOURNAL_INO))]
        self.jmap = [p + k for p, n in self.jextents for k in range(n)]
        if not self.jmap or max(self.jmap) >= blocks:
            raise Refused('journal blocks')
        self.jset = set(self.jmap)

    def block(self, n):
        if not 0 <= n < self.lay.blocks:
            raise Refused('block %d is past the end' % n)
        return os.pread(self.fd, BS, n * BS)

    def inode(self, ino):
        blk, off = self.lay.inode_at(ino)
        return self.block(blk)[off:off + ISIZE]

    # --- the journal ---------------------------------------------------------------------------

    def journal_super(self):
        jsb = self.block(self.jmap[0])
        magic, kind = struct.unpack_from('>II', jsb, 0)
        bs, maxlen, first, seq, start = struct.unpack_from('>IIIII', jsb, 12)
        incompat = struct.unpack_from('>I', jsb, 0x28)[0]
        if magic != JMAGIC or kind != J_SUPER or bs != BS or maxlen != len(self.jmap) \
                or incompat & ~1 or not 1 <= first < maxlen or start >= maxlen:
            raise Refused('journal superblock')
        return maxlen, first, seq, start

    def journal_replay(self):
        """jbd2's three passes: find the committed transactions, collect the revoke records,
        then the blocks to write. Returns ({fs block: bytes}, the next transaction's number)."""
        maxlen, first, seq, start = self.journal_super()
        if start == 0:
            return {}, seq
        events, i, s, budget = [], start, seq, maxlen

        def after(i):
            return first if i + 1 >= maxlen else i + 1

        while budget > 0:
            b = self.block(self.jmap[i])
            magic, kind, sequence = struct.unpack_from('>III', b, 0)
            if magic != JMAGIC or sequence != s:
                break
            if kind == J_DESCRIPTOR:
                tags, o = [], 12
                while o + 8 <= BS:
                    blk, _, flags = struct.unpack_from('>IHH', b, o)
                    o += 8 if flags & 2 else 24          # a 16-byte UUID follows the first tag
                    i = after(i)
                    budget -= 1
                    data = self.block(self.jmap[i])
                    if flags & 1:                         # the block began with jbd2's magic
                        data = struct.pack('>I', JMAGIC) + data[4:]
                    tags.append((blk, data))
                    if flags & 8:
                        break
                events.append((s, 'blocks', tags))
            elif kind == J_COMMIT:
                events.append((s, 'commit', None))
                s += 1
            elif kind == J_REVOKE:
                count = struct.unpack_from('>I', b, 12)[0]
                if not 16 <= count <= BS:
                    raise Refused('revoke record')
                events.append((s, 'revoke', [struct.unpack_from('>I', b, o)[0]
                                             for o in range(16, count, 4)]))
            else:
                break
            i = after(i)
            budget -= 1
        committed = {s for s, kind, _ in events if kind == 'commit'}
        revoked = {}
        for s, kind, blks in events:
            if kind == 'revoke' and s in committed:
                for blk in blks:
                    revoked[blk] = max(revoked.get(blk, -1), s)
        out = {}
        for s, kind, tags in events:
            if kind == 'blocks' and s in committed:
                for blk, data in tags:
                    if revoked.get(blk, -1) < s:
                        if blk >= self.lay.blocks or blk in self.jset:
                            raise Refused('the journal names block %d' % blk)
                        out[blk] = data
        return out, (max(committed) + 1 if committed else seq)

    def apply_replay(self):
        """Write the journal's blocks home, mark the journal empty and clear needs_recovery.
        Returns how many blocks were written."""
        blocks, next_seq = self.journal_replay()
        for blk, data in blocks.items():
            os.pwrite(self.fd, data, blk * BS)
        os.fsync(self.fd)                                 # home blocks before the journal is reset
        jsb = bytearray(self.block(self.jmap[0]))
        struct.pack_into('>II', jsb, 24, next_seq, 0)
        os.pwrite(self.fd, jsb, self.jmap[0] * BS)
        self.sb = bytearray(os.pread(self.fd, 1024, 1024))
        self.incompat &= ~RECOVER
        struct.pack_into('<I', self.sb, 0x60, self.incompat)
        free_blocks = free_inodes = 0
        gdt = b''.join(self.block(1 + i) for i in range(self.lay.gdt_blocks))
        self.gd = [struct.unpack_from('<IIIHHH', gdt, g * 32) for g in range(self.lay.groups)]
        for d in self.gd:
            free_blocks += d[3]
            free_inodes += d[4]
        # the kernel sets both counts from the groups when it mounts
        struct.pack_into('<I', self.sb, 0x0C, free_blocks)
        struct.pack_into('<I', self.sb, 0x10, free_inodes)
        os.pwrite(self.fd, self.sb, 1024)
        return len(blocks)

    # --- free blocks -----------------------------------------------------------------------------

    def free_runs(self):
        """(first block, length) of every run of free blocks, joined across groups."""
        out = []
        for g in range(self.lay.groups):
            bitmap = self.block(self.lay.block_bitmap(g))
            for start, length in runs_of_zero_bits(bitmap, self.lay.group_blocks(g)):
                first = self.lay.base(g) + start
                if first < self.lay.first_data(g) or any(
                        first < p + n and p < first + length for p, n in self.jextents):
                    raise Refused('block %d is marked free and is not a data block' % first)
                if out and out[-1][0] + out[-1][1] == first:
                    out[-1] = (out[-1][0], out[-1][1] + length)
                else:
                    out.append((first, length))
        return out

    def close(self):
        os.close(self.fd)


class Writer:
    """Makes an ext4 image and changes it through its journal, as a mounted ext4 does.

    A transaction is the metadata blocks changed since the last commit. `commit` writes them to
    the journal: revoke records, a descriptor block of tags, the blocks, a commit block. They
    reach their home blocks at `checkpoint`. With data_journal, file data goes the same way
    (ext4's data=journal); otherwise it is written to its home block at once (data=ordered).
    """

    def __init__(self, path, size=None, journal_blocks=1024, ipg=8192, data_journal=False):
        self.data_journal = data_journal
        self.tx, self.pending, self.revokes = {}, {}, set()
        self.dirs, self.clock, self.generation = {}, 1764633600, 1
        if size is None:
            self.fd = os.open(path, os.O_RDWR)
            img = Image(path)
            if img.journal_super()[3] or img.incompat & RECOVER:
                raise Refused('replay the journal before writing')
            self.lay, self.jmap = img.lay, img.jmap
            _, _, self.tid, _ = img.journal_super()
            self.jhead = 1
            self.sb = bytearray(img.sb)
            self.gdt = bytearray(b''.join(img.block(1 + i) for i in range(self.lay.gdt_blocks)))
            img.close()
            self.mount()
            return
        self.fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600)
        os.ftruncate(self.fd, size)
        lay = self.lay = Layout(size // BS, ipg)
        self.tid, self.jhead = 2, 1
        sb = self.sb = bytearray(1024)
        struct.pack_into('<IIIIIIIIIII', sb, 0, lay.groups * ipg, lay.blocks, 0, 0, 0, 0, 2, 2,
                         BPG, BPG, ipg)
        struct.pack_into('<IIHHHHHHIIIIHH', sb, 0x2C, self.clock, self.clock, 0, 0xFFFF, 0xEF53,
                         1, 1, 0, self.clock, 0, 0, 1, 0, 0)
        struct.pack_into('<IHH', sb, 0x54, FIRST_INO, ISIZE, 0)
        struct.pack_into('<III', sb, 0x5C, HAS_JOURNAL, FILETYPE | EXTENTS,
                         SPARSE_SUPER | LARGE_FILE | EXTRA_ISIZE)
        sb[0x68:0x78] = UUID
        sb[0x78:0x84] = b'silo-probe-b'
        struct.pack_into('<I', sb, 0xE0, JOURNAL_INO)
        struct.pack_into('<I', sb, 0x108, self.clock)
        struct.pack_into('<HH', sb, 0x15C, 32, 32)
        self.gdt = bytearray(lay.gdt_blocks * BS)
        free_blocks = 0
        for g in range(lay.groups):
            used = lay.first_data(g) - lay.base(g)
            if lay.group_blocks(g) <= used:
                raise Refused('the last group has no room for its own tables')
            bitmap = bytearray(BS)
            for bit in range(used):
                bitmap[bit >> 3] |= 1 << (bit & 7)
            for bit in range(lay.group_blocks(g), BPG):
                bitmap[bit >> 3] |= 1 << (bit & 7)
            self.put(lay.block_bitmap(g), bitmap)
            ibitmap = bytearray(b'\xff' * BS)
            ibitmap[:ipg // 8] = bytes(ipg // 8)
            self.put(lay.inode_bitmap(g), ibitmap)
            struct.pack_into('<IIIHHH', self.gdt, g * 32, lay.block_bitmap(g), lay.inode_bitmap(g),
                             lay.itable(g), lay.group_blocks(g) - used, ipg, 0)
            free_blocks += lay.group_blocks(g) - used
        struct.pack_into('<II', sb, 0x0C, free_blocks, lay.groups * ipg)
        for ino in range(1, FIRST_INO):                    # the reserved inodes
            self.set_bit(lay.inode_bitmap(0), ino - 1, 1)
        self.count(0, inodes=-(FIRST_INO - 1))
        # the journal: one file of journal_blocks, right after group 0's tables. Like the inode
        # tables it is not written here: the image is sparse and reads as zeroes
        first = self.allocate(journal_blocks)
        self.jmap = list(range(first, first + journal_blocks))
        jsb = bytearray(BS)
        struct.pack_into('>IIIIIIII', jsb, 0, JMAGIC, J_SUPER, 0, BS, journal_blocks, 1, self.tid, 0)
        struct.pack_into('>III', jsb, 0x24, 0, 1, 0)       # incompat: revoke records
        jsb[0x30:0x40] = UUID
        struct.pack_into('>I', jsb, 0x40, 1)
        os.pwrite(self.fd, jsb, first * BS)
        inode = self.new_inode(0o100600, journal_blocks * BS, [(first, journal_blocks)], uid=0)
        self.put_inode(JOURNAL_INO, inode)
        sb[0x10C:0x10C + 60] = inode[0x28:0x28 + 60]       # the copy e2fsck keeps of the journal's map
        struct.pack_into('<II', sb, 0x10C + 60, 0, journal_blocks * BS)
        sb[0xFD] = 3
        self.make_dir(ROOT, ROOT, 0o755, 1, uid=0)
        self.dirs[ROOT] = None
        # mkfs writes straight to the home blocks: there is no journal to go through yet
        for blk, data in self.tx.items():
            os.pwrite(self.fd, data, blk * BS)
        self.tx = {}
        self.write_super()
        for g in range(1, lay.groups):
            if has_super(g):
                copy = bytearray(self.sb)
                struct.pack_into('<H', copy, 0x5A, g)
                os.pwrite(self.fd, bytes(copy) + bytes(BS - 1024) + bytes(self.gdt), lay.base(g) * BS)
        self.mount()
        self.mkdir(ROOT, b'lost+found', mode=0o700, uid=0)
        self.commit(checkpoint=True)

    # --- blocks, bitmaps and counts ----------------------------------------------------------------

    def get(self, blk):
        """A metadata block as the mounted filesystem sees it: this transaction's copy, else the
        last committed one, else the home block."""
        if blk not in self.tx:
            self.tx[blk] = bytearray(self.pending.get(blk) or os.pread(self.fd, BS, blk * BS))
        return self.tx[blk]

    def peek(self, blk):
        """The same block, read without making it part of this transaction."""
        return self.tx.get(blk) or self.pending.get(blk) or os.pread(self.fd, BS, blk * BS)

    def put(self, blk, data):
        self.tx[blk] = bytearray(data)

    def set_bit(self, blk, bit, value):
        b = self.get(blk)
        if bool(b[bit >> 3] & 1 << (bit & 7)) == bool(value):
            raise Refused('bit %d of block %d is already %d' % (bit, blk, value))
        b[bit >> 3] ^= 1 << (bit & 7)

    def count(self, g, blocks=0, inodes=0, dirs=0):
        """Add to a group's free blocks, free inodes and directories, and to the superblock's."""
        self.put_gdt()
        fb, fi, nd = struct.unpack_from('<HHH', self.gdt, g * 32 + 12)
        struct.pack_into('<HHH', self.gdt, g * 32 + 12, fb + blocks, fi + inodes, nd + dirs)
        tb, ti = struct.unpack_from('<II', self.sb, 0x0C)
        struct.pack_into('<II', self.sb, 0x0C, tb + blocks, ti + inodes)

    def put_gdt(self):
        for i in range(self.lay.gdt_blocks):
            self.tx[1 + i] = memoryview(self.gdt)[i * BS:(i + 1) * BS]

    def allocate(self, n):
        """The lowest run of n free blocks inside one group."""
        for g in range(self.lay.groups):
            if struct.unpack_from('<H', self.gdt, g * 32 + 12)[0] < n:
                continue
            bitmap = self.get(self.lay.block_bitmap(g))
            for start, length in runs_of_zero_bits(bitmap, self.lay.group_blocks(g)):
                if length >= n:
                    for bit in range(start, start + n):
                        bitmap[bit >> 3] |= 1 << (bit & 7)
                    self.count(g, blocks=-n)
                    return self.lay.base(g) + start
        raise Refused('no run of %d free blocks' % n)

    def free(self, first, n):
        g = first // BPG
        for bit in range(first - g * BPG, first - g * BPG + n):
            self.set_bit(self.lay.block_bitmap(g), bit, 0)
        self.count(g, blocks=n)
        # a block that an unfinished transaction still holds must not be written back at replay
        self.revokes.update(b for b in range(first, first + n) if b in self.pending)
        for b in range(first, first + n):
            self.tx.pop(b, None)

    # --- inodes --------------------------------------------------------------------------------------

    def new_inode(self, mode, size, extents, uid=1000, links=1):
        self.clock += 1
        inode = bytearray(ISIZE)
        blocks = sum(n for _, n in extents)
        struct.pack_into('<HHIIIIIHHII', inode, 0, mode, uid, size, self.clock, self.clock,
                         self.clock, 0, uid, links, blocks * 8, EXTENTS_FL)
        struct.pack_into('<HHHHI', inode, 0x28, 0xF30A, len(extents), 4, 0, 0)
        lblk = 0
        for k, (first, n) in enumerate(extents):
            struct.pack_into('<IHHI', inode, 0x28 + 12 + 12 * k, lblk, n, 0, first)
            lblk += n
        self.generation += 1
        struct.pack_into('<I', inode, 0x64, self.generation)
        struct.pack_into('<H', inode, 0x80, 32)
        struct.pack_into('<I', inode, 0x90, self.clock)
        return inode

    def read_inode(self, ino):
        blk, off = self.lay.inode_at(ino)
        return bytearray(self.peek(blk)[off:off + ISIZE])

    def put_inode(self, ino, inode):
        blk, off = self.lay.inode_at(ino)
        self.get(blk)[off:off + ISIZE] = inode

    def allocate_inode(self, is_dir):
        for g in range(self.lay.groups):
            if struct.unpack_from('<H', self.gdt, g * 32 + 14)[0]:
                bitmap = self.get(self.lay.inode_bitmap(g))
                start = runs_of_zero_bits(bitmap, self.lay.ipg)[0][0]
                bitmap[start >> 3] |= 1 << (start & 7)
                self.count(g, inodes=-1, dirs=1 if is_dir else 0)
                return g * self.lay.ipg + start + 1
        raise Refused('no free inode')

    def release(self, ino):
        """The last name of an inode is gone: free its blocks and the inode, as ext4 does."""
        inode = self.read_inode(ino)
        is_dir = struct.unpack_from('<H', inode, 0)[0] & 0xF000 == 0x4000
        for _, first, n in extents_of(inode):
            self.free(first, n)
        self.clock += 1
        struct.pack_into('<I', inode, 4, 0)                 # size
        struct.pack_into('<I', inode, 0x14, self.clock)     # deletion time
        struct.pack_into('<HI', inode, 0x1A, 0, 0)          # links, blocks
        inode[0x28 + 12:0x28 + 60] = bytes(48)              # the extents; the header stays
        struct.pack_into('<H', inode, 0x28 + 2, 0)
        self.put_inode(ino, inode)
        g, i = divmod(ino - 1, self.lay.ipg)
        self.set_bit(self.lay.inode_bitmap(g), i, 0)
        self.count(g, inodes=1, dirs=-1 if is_dir else 0)

    # --- directories ---------------------------------------------------------------------------------

    def dir_blocks(self, ino):
        return [p + k for _, p, n in extents_of(self.read_inode(ino)) for k in range(n)]

    def entries(self, blk):
        """(offset, inode, record length, name) of each record of a directory block."""
        b, o = self.peek(blk), 0
        while o < BS:
            ino, rec_len, name_len = struct.unpack_from('<IHB', b, o)
            yield o, ino, rec_len, bytes(b[o + 8:o + 8 + name_len])
            o += rec_len

    def names(self, dir_ino):
        """name -> (block, offset, inode) of a directory, read once and kept."""
        if self.dirs.get(dir_ino) is None:
            self.dirs[dir_ino] = {name: (blk, o, ino) for blk in self.dir_blocks(dir_ino)
                                  for o, ino, _, name in self.entries(blk) if ino}
        return self.dirs[dir_ino]

    def add_name(self, dir_ino, name, ino, kind):
        need = (8 + len(name) + 3) & ~3
        for blk in reversed(self.dir_blocks(dir_ino)):
            for o, used_by, rec_len, old in list(self.entries(blk)):
                taken = (8 + len(old) + 3) & ~3 if used_by else 0
                if rec_len - taken >= need:
                    b = self.get(blk)
                    if used_by:
                        struct.pack_into('<H', b, o + 4, taken)
                    struct.pack_into('<IHBB', b, o + taken, ino, rec_len - taken, len(name), kind)
                    b[o + taken + 8:o + taken + 8 + len(name)] = name
                    self.names(dir_ino)[name] = (blk, o + taken, ino)
                    return
        raise Refused('directory %d is full' % dir_ino)

    def drop_name(self, dir_ino, name):
        blk, at, ino = self.names(dir_ino).pop(name)
        b, before = self.get(blk), None
        for o, _, rec_len, _ in self.entries(blk):
            if o == at:
                if before is None:
                    struct.pack_into('<I', b, o, 0)          # first record of the block: no inode
                else:                                        # else the record before takes its room
                    struct.pack_into('<H', b, before[0] + 4, before[1] + rec_len)
                return ino
            before = (o, rec_len)

    def make_dir(self, ino, parent, mode, blocks, uid=1000):
        first = self.allocate(blocks)
        for k in range(blocks):
            b = bytearray(BS)
            if k == 0:
                struct.pack_into('<IHBB', b, 0, ino, 12, 1, 2)
                b[8:9] = b'.'
                struct.pack_into('<IHBB', b, 12, parent, BS - 12, 2, 2)
                b[20:22] = b'..'
            else:
                struct.pack_into('<IHBB', b, 0, 0, BS, 0, 0)
            self.put(first + k, b)
        if ino == ROOT:
            self.count(0, dirs=1)                            # its inode is one of the reserved ones
        self.put_inode(ino, self.new_inode(0o040000 | mode, blocks * BS, [(first, blocks)], uid, 2))

    # --- what a program does ---------------------------------------------------------------------------

    def lookup(self, path):
        ino = ROOT
        for part in path.strip(b'/').split(b'/'):
            if part:
                ino = self.names(ino)[part][2]
        return ino

    def mkdir(self, parent, name, mode=0o755, blocks=1, uid=1000):
        ino = self.allocate_inode(True)
        self.make_dir(ino, parent, mode, blocks, uid)
        self.add_name(parent, name, ino, 2)
        p = self.read_inode(parent)
        struct.pack_into('<H', p, 0x1A, struct.unpack_from('<H', p, 0x1A)[0] + 1)
        self.put_inode(parent, p)
        return ino

    def create(self, parent, name, data, mode=0o644):
        n = (len(data) + BS - 1) // BS
        first = self.allocate(n)
        padded = data + bytes(n * BS - len(data))
        if self.data_journal:
            for k in range(n):
                self.put(first + k, padded[k * BS:(k + 1) * BS])
        else:
            os.pwrite(self.fd, padded, first * BS)
        ino = self.allocate_inode(False)
        self.put_inode(ino, self.new_inode(0o100000 | mode, len(data), [(first, n)]))
        self.add_name(parent, name, ino, 1)
        return ino

    def unlink(self, parent, name):
        self.release(self.drop_name(parent, name))

    def rename(self, parent, old, new):
        """Give the file `old` the name `new`. A file that had that name loses it and is freed."""
        names = self.names(parent)
        if new in names:
            blk, o, was = names[new]
            ino = self.drop_name(parent, old)
            struct.pack_into('<I', self.get(blk), o, ino)
            names[new] = (blk, o, ino)
            self.release(was)
        else:
            ino = self.drop_name(parent, old)
            self.add_name(parent, new, ino, 1)

    # --- the journal ---------------------------------------------------------------------------------

    def journal_write(self, kind, body=b''):
        if self.jhead >= len(self.jmap):
            raise Refused('the journal is full')
        block = struct.pack('>III', JMAGIC, kind, self.tid) + body
        os.pwrite(self.fd, block + bytes(BS - len(block)), self.jmap[self.jhead] * BS)
        self.jhead += 1

    def write_journal_super(self, start):
        jsb = bytearray(os.pread(self.fd, BS, self.jmap[0] * BS))
        struct.pack_into('>II', jsb, 24, self.tid, start)
        os.pwrite(self.fd, jsb, self.jmap[0] * BS)

    def write_super(self):
        os.pwrite(self.fd, self.sb, 1024)

    def mount(self):
        """What mounting read-write does to the superblock: needs_recovery on, "clean" off."""
        struct.pack_into('<I', self.sb, 0x60, struct.unpack_from('<I', self.sb, 0x60)[0] | RECOVER)
        struct.pack_into('<H', self.sb, 0x3A, 0)
        self.write_super()
        self.jstart = 0

    def commit(self, checkpoint=False):
        """Write this transaction to the journal. With checkpoint, also write every committed
        block home and move the journal's start past it."""
        blocks = sorted((blk, bytes(data)) for blk, data in self.tx.items())
        if blocks or self.revokes:
            need = len(blocks) + len(blocks) // 500 + len(self.revokes) // 1000 + 4
            if self.jhead + need >= len(self.jmap):
                self.checkpoint()
                self.jhead = 1
            if not self.jstart:
                self.jstart = self.jhead
                self.write_journal_super(self.jstart)
            revokes = sorted(self.revokes)
            for i in range(0, len(revokes), 1000):
                part = revokes[i:i + 1000]
                self.journal_write(J_REVOKE, struct.pack('>I', 16 + 4 * len(part)) +
                                   b''.join(struct.pack('>I', b) for b in part))
            for i in range(0, len(blocks), 500):
                part, tags = blocks[i:i + 500], b''
                for k, (blk, data) in enumerate(part):
                    flags = (1 if data[:4] == struct.pack('>I', JMAGIC) else 0) | (2 if k else 0) \
                        | (8 if k == len(part) - 1 else 0)
                    tags += struct.pack('>IHH', blk, 0, flags) + (b'' if k else UUID)
                self.journal_write(J_DESCRIPTOR, tags)
                for blk, data in part:
                    if data[:4] == struct.pack('>I', JMAGIC):
                        data = bytes(4) + data[4:]
                    os.pwrite(self.fd, data, self.jmap[self.jhead] * BS)
                    self.jhead += 1
            self.journal_write(J_COMMIT, bytes(36) + struct.pack('>QI', self.clock, 0))
            self.pending.update(blocks)
            for b in revokes:
                self.pending.pop(b, None)
            self.tx, self.revokes = {}, set()
            self.tid += 1
        if checkpoint:
            self.checkpoint()

    def checkpoint(self):
        for blk, data in self.pending.items():
            os.pwrite(self.fd, data, blk * BS)
        self.pending = {}
        self.jstart = 0
        self.write_journal_super(self.jhead)                # the log's start is its head: empty

    def close(self, clean):
        """clean: as after `umount`. Not clean: as the disk of a computer that is running, with
        the superblock on disk and the last transactions only in the journal."""
        self.commit()
        if clean:
            self.checkpoint()
            self.write_journal_super(0)
            struct.pack_into('<I', self.sb, 0x60,
                             struct.unpack_from('<I', self.sb, 0x60)[0] & ~RECOVER)
            struct.pack_into('<H', self.sb, 0x3A, 1)
        self.write_super()
        os.fsync(self.fd)
        os.close(self.fd)
