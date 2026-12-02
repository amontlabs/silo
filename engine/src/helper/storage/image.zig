//! A small ext4 filesystem with a jbd2 journal, built in memory: the disk of the tests, of the
//! fuzzers' seeds and of `storage-sim`'s guest. One group, 4 KiB blocks:
//!
//! | block    | holds                                                 |
//! |----------|-------------------------------------------------------|
//! | 0        | the superblock, at byte 1024                          |
//! | 1        | the group descriptors                                 |
//! | 2        | the block bitmap                                      |
//! | 3        | the inode bitmap                                      |
//! | 4..8     | the inode table: 64 inodes of 256 bytes               |
//! | 8..24    | the journal, inode 8: its superblock, then 15 blocks  |
//! | 24       | the root directory, inode 2                           |
//! | 25..     | data                                                  |
//!
//! Metadata goes through the journal as the kernel writes it: a descriptor, the blocks' copies and
//! a commit; a checkpoint writes the blocks in place and marks the journal empty.

const std = @import("std");
const ext4 = @import("ext4.zig");
const jbd2 = @import("jbd2.zig");
const meta_csum = @import("csum.zig");

pub const block_size = ext4.block_size;
pub const sb_block = 0;
pub const gdt_block = 1;
pub const bbitmap_block = 2;
pub const ibitmap_block = 3;
pub const itable_block = 4;
pub const itable_blocks = 4;
pub const journal_block = 8;
pub const journal_blocks = 16;
pub const root_block = 24;
pub const first_data = 25;
pub const inodes = 64;
pub const inode_size = 256;
pub const root_ino = 2;
pub const journal_ino = 8;
pub const first_ino = 11;

pub const Error = error{ TooSmall, JournalFull, DirectoryFull, NoInode };

fn block(img: []u8, b: u64) *[block_size]u8 {
    return img[@intCast(b * block_size)..][0..block_size];
}

fn put16(b: []u8, o: usize, v: u16) void {
    std.mem.writeInt(u16, b[o..][0..2], v, .little);
}
fn put32(b: []u8, o: usize, v: u32) void {
    std.mem.writeInt(u32, b[o..][0..4], v, .little);
}
fn putBe32(b: []u8, o: usize, v: u32) void {
    std.mem.writeInt(u32, b[o..][0..4], v, .big);
}

/// Formats `img`, a whole number of blocks, as the filesystem above, with checksums in the
/// journal when `csum`.
pub fn format(img: []u8, csum: bool) Error!void {
    if (img.len % block_size != 0 or img.len / block_size < first_data + 8) return error.TooSmall;
    const blocks: u32 = @intCast(img.len / block_size);
    @memset(img, 0);
    const sb = img[1024..2048];
    put32(sb, 0, inodes);
    put32(sb, 4, blocks);
    put32(sb, 20, 0);
    put32(sb, 24, 2);
    put32(sb, 32, 32768);
    put32(sb, 40, inodes);
    put16(sb, 56, 0xEF53);
    put32(sb, 76, 1);
    put16(sb, 88, inode_size);
    put32(sb, 0x5C, ext4.compat_has_journal);
    put32(sb, 0x60, ext4.incompat_filetype | ext4.incompat_extents);
    put32(sb, 0x64, ext4.ro_sparse_super);
    @memcpy(sb[0x68..0x78], "silo-test-uuid-0");
    put32(sb, 0xE0, journal_ino);
    const gd = block(img, gdt_block);
    put32(gd, 0, bbitmap_block);
    put32(gd, 4, ibitmap_block);
    put32(gd, 8, itable_block);
    for (0..first_data) |b| setBlockUsed(img, b, true);
    // Bits past the end of the filesystem are set, as mke2fs sets them.
    for (blocks..block_size * 8) |b| setBlockUsed(img, b, true);
    for (1..first_ino) |i| setInodeUsed(img, @intCast(i), true);
    writeInode(img, root_ino, 0x41ED, block_size, 2, root_block, 1, 1);
    writeInode(img, journal_ino, 0x8180, journal_blocks * block_size, 1, journal_block, journal_blocks, 1);
    const root = block(img, root_block);
    put32(root, 0, root_ino);
    put16(root, 4, 12);
    root[6] = 1;
    root[7] = 2;
    root[8] = '.';
    put32(root, 12, root_ino);
    put16(root, 16, block_size - 12);
    root[18] = 2;
    root[19] = 2;
    root[20] = '.';
    root[21] = '.';
    const js = block(img, journal_block);
    putBe32(js, 0, jbd2.magic);
    putBe32(js, 4, jbd2.block_super_v2);
    putBe32(js, 0xC, block_size);
    putBe32(js, 0x10, journal_blocks);
    putBe32(js, 0x14, 1);
    putBe32(js, 0x18, 1);
    putBe32(js, 0x1C, 0);
    putBe32(js, 0x28, if (csum) jbd2.incompat_csum_v3 | jbd2.incompat_revoke else jbd2.incompat_revoke);
    @memcpy(js[0x30..0x40], "silo-test-uuid-0");
}

pub fn setBlockUsed(img: []u8, b: u64, used: bool) void {
    const bm = block(img, bbitmap_block);
    const byte = &bm[@intCast(b / 8)];
    const bit: u8 = @as(u8, 1) << @intCast(b % 8);
    byte.* = if (used) byte.* | bit else byte.* & ~bit;
}

pub fn blockUsed(img: []const u8, b: u64) bool {
    const bm = img[bbitmap_block * block_size ..][0..block_size];
    return bm[@intCast(b / 8)] & (@as(u8, 1) << @intCast(b % 8)) != 0;
}

pub fn setInodeUsed(img: []u8, ino: u32, used: bool) void {
    const bm = block(img, ibitmap_block);
    const i = ino - 1;
    const byte = &bm[i / 8];
    const bit: u8 = @as(u8, 1) << @intCast(i % 8);
    byte.* = if (used) byte.* | bit else byte.* & ~bit;
}

/// The block of the inode table that holds `ino`.
pub fn inodeBlock(ino: u32) u64 {
    return itable_block + (ino - 1) / (block_size / inode_size);
}

/// Writes inode `ino` with one extent of `len` blocks at `start`, or none when `len` is 0.
pub fn writeInode(img: []u8, ino: u32, mode: u16, size: u64, links: u16, start: u64, len: u16, gen: u32) void {
    const off = (ino - 1) * inode_size;
    const b = img[itable_block * block_size + off ..][0..inode_size];
    @memset(b, 0);
    put16(b, 0, mode);
    put32(b, 4, @truncate(size));
    put32(b, 108, @truncate(size >> 32));
    put16(b, 26, links);
    put32(b, 16, gen);
    put32(b, 32, ext4.extents_flag);
    put16(b, 128, 32);
    const h = b[40..100];
    put16(h, 0, 0xF30A);
    put16(h, 2, if (len > 0) 1 else 0);
    put16(h, 4, 4);
    put16(h, 6, 0);
    if (len > 0) {
        put32(h, 12, 0);
        put16(h, 16, len);
        put16(h, 18, @truncate(start >> 32));
        put32(h, 20, @truncate(start));
    }
    put32(b, 100, gen);
}

/// Frees inode `ino`: no mode, no link, a deletion time.
pub fn clearInode(img: []u8, ino: u32) void {
    const off = (ino - 1) * inode_size;
    const b = img[itable_block * block_size + off ..][0..inode_size];
    @memset(b, 0);
    put32(b, 20, 1);
}

/// Adds an entry to the directory block `dir`, splitting the last record.
pub fn addEntry(img: []u8, dir: u64, ino: u32, name: []const u8, file_type: u8) Error!void {
    const b = block(img, dir);
    var at: usize = 0;
    for (0..block_size / 8) |_| {
        const rec = std.mem.readInt(u16, b[at + 4 ..][0..2], .little);
        if (rec == 0) return error.DirectoryFull;
        const used = std.mem.alignForward(usize, 8 + b[at + 6], 4);
        const need = std.mem.alignForward(usize, 8 + name.len, 4);
        if (at + rec == block_size) {
            if (rec < used + need) return error.DirectoryFull;
            put16(b, at + 4, @intCast(used));
            const n = at + used;
            put32(b, n, ino);
            put16(b, n + 4, @intCast(block_size - n));
            b[n + 6] = @intCast(name.len);
            b[n + 7] = file_type;
            @memcpy(b[n + 8 ..][0..name.len], name);
            return;
        }
        at += rec;
    }
    return error.DirectoryFull;
}

/// Removes the entry named `name` from `dir`, folding its record into the one before.
pub fn removeEntry(img: []u8, dir: u64, name: []const u8) void {
    const b = block(img, dir);
    var at: usize = 0;
    var prev: ?usize = null;
    for (0..block_size / 8) |_| {
        if (at + 8 > block_size) return;
        const rec = std.mem.readInt(u16, b[at + 4 ..][0..2], .little);
        if (rec < 8) return;
        const nl = b[at + 6];
        if (std.mem.eql(u8, b[at + 8 ..][0..nl], name)) {
            if (prev) |p| {
                const prec = std.mem.readInt(u16, b[p + 4 ..][0..2], .little);
                put16(b, p + 4, prec + rec);
                @memset(b[at..][0..8], 0);
            } else put32(b, at, 0);
            return;
        }
        prev = at;
        at += rec;
        if (at >= block_size) return;
    }
}

/// The journal as the guest writes it.
pub const Journal = struct {
    seq: u32 = 1,
    head: u32 = 1,
    /// The first transaction not yet written in place, or 0.
    start: u32 = 0,

    pub fn super(img: []const u8) ?jbd2.Super {
        return jbd2.Super.parse(img[journal_block * block_size ..][0..block_size]);
    }

    fn posBlock(pos: u32) u64 {
        return journal_block + pos;
    }

    /// Logs the blocks `fs_blocks` as `logical` holds them into `disk`'s journal: a descriptor,
    /// the copies and a commit. Returns the disk blocks it wrote in `touched`.
    pub fn commit(self: *Journal, logical: []const u8, disk: []u8, fs_blocks: []const u64, touched: *std.ArrayList(u64), gpa: std.mem.Allocator) (Error || error{OutOfMemory})!void {
        const j = super(disk) orelse return error.JournalFull;
        // csum v3 tags are 16 bytes; without, 8: block, an unused checksum, the flags at byte 6.
        const tag_bytes: usize = if (j.csum_v3) 16 else 8;
        const per_desc = (block_size - 12 - 4) / tag_bytes;
        if (fs_blocks.len == 0 or fs_blocks.len > per_desc) return error.JournalFull;
        const need: u32 = @intCast(fs_blocks.len + 2);
        // The log goes round: what is not yet written in place must not be overwritten.
        const span = j.maxlen - j.first;
        const used = if (self.start == 0) 0 else (self.head + span - self.start) % span;
        if (used + need >= span) return error.JournalFull;
        if (self.start == 0) {
            self.start = self.head;
            const js = block(disk, journal_block);
            putBe32(js, 0x18, self.seq);
            putBe32(js, 0x1C, self.start);
            try touched.append(gpa, journal_block);
        }
        const desc_pos = self.head;
        var pos = desc_pos;
        var desc: [block_size]u8 = @splat(0);
        putBe32(&desc, 0, jbd2.magic);
        putBe32(&desc, 4, jbd2.block_descriptor);
        putBe32(&desc, 8, self.seq);
        for (fs_blocks, 0..) |fb, i| {
            var data: [block_size]u8 = block(@constCast(logical), fb).*;
            var flags: u32 = jbd2.flag_same_uuid;
            if (std.mem.readInt(u32, data[0..4], .big) == jbd2.magic) {
                flags |= jbd2.flag_escape;
                @memset(data[0..4], 0);
            }
            if (i + 1 == fs_blocks.len) flags |= jbd2.flag_last;
            const o = 12 + tag_bytes * i;
            putBe32(&desc, o, @truncate(fb));
            if (j.csum_v3) {
                putBe32(&desc, o + 4, flags);
                putBe32(&desc, o + 8, @truncate(fb >> 32));
                putBe32(&desc, o + 12, j.dataCsum(self.seq, &data));
            } else {
                std.mem.writeInt(u16, desc[o + 6 ..][0..2], @truncate(flags), .big);
            }
            pos = j.next(pos);
            block(disk, posBlock(pos)).* = data;
            try touched.append(gpa, posBlock(pos));
        }
        j.seal(jbd2.block_descriptor, &desc);
        block(disk, posBlock(desc_pos)).* = desc;
        try touched.append(gpa, posBlock(desc_pos));
        const commit_pos = j.next(pos);
        var c: [block_size]u8 = @splat(0);
        putBe32(&c, 0, jbd2.magic);
        putBe32(&c, 4, jbd2.block_commit);
        putBe32(&c, 8, self.seq);
        std.mem.writeInt(u64, c[0x30..0x38], 1_700_000_000 + self.seq, .big);
        j.seal(jbd2.block_commit, &c);
        block(disk, posBlock(commit_pos)).* = c;
        try touched.append(gpa, posBlock(commit_pos));
        self.head = j.next(commit_pos);
        self.seq += 1;
    }

    /// Writes every block of `logical` in `blocks` in place on `disk` and marks the journal
    /// empty.
    pub fn checkpoint(self: *Journal, logical: []const u8, disk: []u8, blocks: []const u64, touched: *std.ArrayList(u64), gpa: std.mem.Allocator) error{OutOfMemory}!void {
        for (blocks) |b| {
            block(disk, b).* = block(@constCast(logical), b).*;
            try touched.append(gpa, b);
        }
        const js = block(disk, journal_block);
        putBe32(js, 0x18, self.seq);
        putBe32(js, 0x1C, 0);
        try touched.append(gpa, journal_block);
        self.start = 0;
    }
};

/// Writes inode `ino` with up to four extents, each `{ physical start, length }` in logical
/// order from block 0.
pub fn writeInodeExtents(img: []u8, ino: u32, mode: u16, size: u64, links: u16, exts: []const [2]u64, gen: u32) void {
    writeInode(img, ino, mode, size, links, 0, 0, gen);
    const off = (ino - 1) * inode_size;
    const h = img[itable_block * block_size + off + 40 ..][0..60];
    put16(h, 2, @intCast(exts.len));
    var lblk: u32 = 0;
    for (exts, 0..) |e, i| {
        const o = 12 + 12 * i;
        put32(h, o, lblk);
        put16(h, o + 4, @intCast(e[1]));
        put16(h, o + 6, @truncate(e[0] >> 32));
        put32(h, o + 8, @truncate(e[0]));
        lblk += @intCast(e[1]);
    }
}

/// Makes directory `ino` in block `b`, named `name` in directory block `parent_block` of
/// inode `parent`, with its "." and "..".
pub fn makeDir(img: []u8, ino: u32, b: u64, parent: u32, parent_block: u64, name: []const u8) Error!void {
    writeInode(img, ino, 0x41ED, block_size, 2, b, 1, 1);
    setInodeUsed(img, ino, true);
    setBlockUsed(img, b, true);
    const d = block(img, b);
    @memset(d, 0);
    put32(d, 0, ino);
    put16(d, 4, 12);
    d[6] = 1;
    d[7] = 2;
    d[8] = '.';
    put32(d, 12, parent);
    put16(d, 16, block_size - 12);
    d[18] = 2;
    d[19] = 2;
    d[20] = '.';
    d[21] = '.';
    try addEntry(img, parent_block, ino, name, 2);
}

/// Makes regular file `ino` named `name` in directory block `dir`, its bytes `content` in
/// block `b`.
pub fn makeFile(img: []u8, ino: u32, b: u64, dir: u64, name: []const u8, content: []const u8) Error!void {
    writeInode(img, ino, 0x8180, content.len, 1, b, 1, 1);
    setInodeUsed(img, ino, true);
    setBlockUsed(img, b, true);
    @memset(block(img, b), 0);
    @memcpy(block(img, b)[0..content.len], content);
    try addEntry(img, dir, ino, name, 1);
}

/// Turns on `metadata_csum` and writes the superblock's and the journal superblock's
/// checksums.
pub fn sealChecksums(img: []u8) void {
    const sb = img[1024..2048];
    put32(sb, 0x64, std.mem.readInt(u32, sb[0x64..0x68], .little) | meta_csum.ro_metadata_csum);
    meta_csum.sealSuper(sb);
    meta_csum.sealJournalSuper(block(img, journal_block)[0..1024]);
}

/// One run of blocks of a file.
pub const Run = struct { start: u64, len: u16 };

/// Writes inode `ino` with an extent tree one level deep: its one leaf at block `leaf` holds
/// `runs`, one after another from logical block 0.
pub fn writeInodeTree(img: []u8, ino: u32, mode: u16, size: u64, links: u16, leaf: u64, runs: []const Run, gen: u32) void {
    writeInode(img, ino, mode, size, links, 0, 0, gen);
    const off = (ino - 1) * inode_size;
    const h = img[itable_block * block_size + off ..][40..100];
    put16(h, 2, 1);
    put16(h, 6, 1);
    put32(h, 12, 0);
    put32(h, 16, @truncate(leaf));
    put16(h, 20, @truncate(leaf >> 32));
    const l = block(img, leaf);
    @memset(l, 0);
    put16(l, 0, 0xF30A);
    put16(l, 2, @intCast(runs.len));
    put16(l, 4, (block_size - 12) / 12);
    put16(l, 6, 0);
    var lblk: u32 = 0;
    for (runs, 0..) |r, i| {
        const e = l[12 + 12 * i ..][0..12];
        put32(e, 0, lblk);
        put16(e, 4, r.len);
        put16(e, 6, @truncate(r.start >> 32));
        put32(e, 8, @truncate(r.start));
        lblk += r.len;
    }
}

/// Moves the journal to `len` blocks at `start`, its superblock saying `maxlen` of them, with
/// checksums when `csum`. `img` must be formatted and hold the blocks.
pub fn placeJournal(img: []u8, csum: bool, start: u64, len: u16, maxlen: u32) Error!void {
    if ((start + len) * block_size > img.len) return error.TooSmall;
    writeInode(img, journal_ino, 0x8180, @as(u64, len) * block_size, 1, start, len, 1);
    for (0..len) |i| setBlockUsed(img, start + i, true);
    const old = block(img, journal_block).*;
    const js = block(img, start);
    js.* = old;
    putBe32(js, 0x10, maxlen);
    putBe32(js, 0x28, if (csum) jbd2.incompat_csum_v3 | jbd2.incompat_revoke else jbd2.incompat_revoke);
}

/// A journal at any place and of any length, whose transactions take any number of blocks over
/// as many descriptors as they need, as the kernel writes a large one.
pub const Log = struct {
    /// The filesystem block of journal position 0.
    base: u64,
    seq: u32 = 1,
    head: u32 = 1,
    /// The first transaction not yet written in place, or 0.
    start: u32 = 0,

    pub fn super(self: *const Log, img: []const u8) ?jbd2.Super {
        return jbd2.Super.parse(img[@intCast(self.base * block_size)..][0..block_size]);
    }

    fn at(self: *const Log, disk: []u8, pos: u32) *[block_size]u8 {
        return block(disk, self.base + pos);
    }

    /// Logs `fs_blocks` as `logical` holds them; the disk blocks written go in `touched`, in the
    /// order the kernel writes them: descriptors and copies, then the commit.
    pub fn commit(self: *Log, logical: []const u8, disk: []u8, fs_blocks: []const u64, touched: *std.ArrayList(u64), gpa: std.mem.Allocator) (Error || error{OutOfMemory})!void {
        const j = self.super(disk) orelse return error.JournalFull;
        const tag_bytes: usize = if (j.csum_v3) 16 else 8;
        const per_desc = (block_size - 12 - 4) / tag_bytes;
        if (fs_blocks.len == 0) return error.JournalFull;
        const descs = (fs_blocks.len + per_desc - 1) / per_desc;
        const need: u64 = fs_blocks.len + descs + 1;
        const span = j.maxlen - j.first;
        const used = if (self.start == 0) 0 else (self.head + span - self.start) % span;
        if (used + need >= span) return error.JournalFull;
        if (self.start == 0) {
            self.start = self.head;
            const js = self.at(disk, 0);
            putBe32(js, 0x18, self.seq);
            putBe32(js, 0x1C, self.start);
            try touched.append(gpa, self.base);
        }
        var pos = self.head;
        var done: usize = 0;
        while (done < fs_blocks.len) {
            const chunk = fs_blocks[done..@min(fs_blocks.len, done + per_desc)];
            const desc_pos = pos;
            var desc: [block_size]u8 = @splat(0);
            putBe32(&desc, 0, jbd2.magic);
            putBe32(&desc, 4, jbd2.block_descriptor);
            putBe32(&desc, 8, self.seq);
            for (chunk, 0..) |fb, i| {
                var data: [block_size]u8 = block(@constCast(logical), fb).*;
                var flags: u32 = jbd2.flag_same_uuid;
                if (std.mem.readInt(u32, data[0..4], .big) == jbd2.magic) {
                    flags |= jbd2.flag_escape;
                    @memset(data[0..4], 0);
                }
                if (i + 1 == chunk.len) flags |= jbd2.flag_last;
                const o = 12 + tag_bytes * i;
                putBe32(&desc, o, @truncate(fb));
                if (j.csum_v3) {
                    putBe32(&desc, o + 4, flags);
                    putBe32(&desc, o + 8, @truncate(fb >> 32));
                    putBe32(&desc, o + 12, j.dataCsum(self.seq, &data));
                } else {
                    std.mem.writeInt(u16, desc[o + 6 ..][0..2], @truncate(flags), .big);
                }
                pos = j.next(pos);
                self.at(disk, pos).* = data;
                try touched.append(gpa, self.base + pos);
            }
            j.seal(jbd2.block_descriptor, &desc);
            self.at(disk, desc_pos).* = desc;
            try touched.append(gpa, self.base + desc_pos);
            pos = j.next(pos);
            done += chunk.len;
        }
        var c: [block_size]u8 = @splat(0);
        putBe32(&c, 0, jbd2.magic);
        putBe32(&c, 4, jbd2.block_commit);
        putBe32(&c, 8, self.seq);
        std.mem.writeInt(u64, c[0x30..0x38], 1_700_000_000 + self.seq, .big);
        j.seal(jbd2.block_commit, &c);
        self.at(disk, pos).* = c;
        try touched.append(gpa, self.base + pos);
        self.head = j.next(pos);
        self.seq += 1;
    }

    /// Writes every block of `logical` in `blocks` in place on `disk` and marks the journal
    /// empty.
    pub fn checkpoint(self: *Log, logical: []const u8, disk: []u8, blocks: []const u64, touched: *std.ArrayList(u64), gpa: std.mem.Allocator) error{OutOfMemory}!void {
        for (blocks) |b| {
            block(disk, b).* = block(@constCast(logical), b).*;
            try touched.append(gpa, b);
        }
        const js = self.at(disk, 0);
        putBe32(js, 0x18, self.seq);
        putBe32(js, 0x1C, 0);
        try touched.append(gpa, self.base);
        self.start = 0;
    }
};

const testing = std.testing;

const MemReader = struct {
    img: []const u8,
    fn read(ctx: *anyopaque, b: u64, out: *ext4.Block) ext4.Error!void {
        const self: *MemReader = @ptrCast(@alignCast(ctx));
        if ((b + 1) * block_size > self.img.len) return error.Unreadable;
        out.* = self.img[@intCast(b * block_size)..][0..block_size].*;
    }
    pub fn reader(self: *MemReader) ext4.Reader {
        return .{ .ctx = self, .read = read };
    }
};

test "the image parses as ext4 with its journal" {
    const img = try testing.allocator.alloc(u8, 64 * block_size);
    defer testing.allocator.free(img);
    try format(img, true);
    var mr: MemReader = .{ .img = img };
    var geo = try ext4.Geo.parse(testing.allocator, img[1024..2048], mr.reader());
    defer geo.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), geo.ngroups);
    const loc = try geo.inodeLoc(journal_ino);
    const ino = try ext4.Inode.parse(img[@intCast(loc.block * block_size + loc.off)..][0..inode_size]);
    var out: [4]ext4.Extent = undefined;
    var tree: [4]u64 = undefined;
    const got = try ext4.extents(&geo, &ino, mr.reader(), &out, &tree);
    try testing.expectEqual(@as(usize, 1), got.extents);
    try testing.expectEqual(@as(u64, journal_block), out[0].pblk);
    try testing.expect(Journal.super(img) != null);
    try addEntry(img, root_block, first_ino, "login.json", 1);
    var it: ext4.Dirents = .{ .block = img[root_block * block_size ..][0..block_size] };
    const e = (try it.next()).?;
    try testing.expectEqualStrings("login.json", e.name);
    removeEntry(img, root_block, "login.json");
    var it2: ext4.Dirents = .{ .block = img[root_block * block_size ..][0..block_size] };
    try testing.expect((try it2.next()) == null);
}

test "a committed transaction reads back from the journal" {
    for ([_]bool{ true, false }) |csum| {
        const disk = try testing.allocator.alloc(u8, 64 * block_size);
        defer testing.allocator.free(disk);
        try format(disk, csum);
        const logical = try testing.allocator.dupe(u8, disk);
        defer testing.allocator.free(logical);
        setBlockUsed(logical, 40, true);
        block(logical, 41)[0..4].* = .{ 0xC0, 0x3B, 0x39, 0x98 };
        var touched: std.ArrayList(u64) = .empty;
        defer touched.deinit(testing.allocator);
        var j: Journal = .{};
        try j.commit(logical, disk, &.{ bbitmap_block, 41 }, &touched, testing.allocator);
        const s = Journal.super(disk).?;
        const Src = struct {
            disk: []const u8,
            fn get(ctx: *anyopaque, pos: u32) ?*const jbd2.Block {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                return self.disk[(journal_block + pos) * block_size ..][0..block_size];
            }
        };
        var src: Src = .{ .disk = disk };
        const t = try testing.allocator.create(jbd2.Txn);
        defer testing.allocator.destroy(t);
        const r = jbd2.parseTxn(&s, .{ .ctx = &src, .get = Src.get }, s.start, s.sequence, t);
        try testing.expect(r == .done);
        try testing.expectEqual(@as(usize, 2), t.tag_count);
        try testing.expect(t.tags[1].escaped);
        var data: jbd2.Block = undefined;
        jbd2.Txn.dataOf(t.tags[1], src.disk[(journal_block + t.tags[1].pos) * block_size ..][0..block_size], &data);
        try testing.expectEqualSlices(u8, block(logical, 41), &data);
        // A torn data block fails its checksum when the journal has one.
        block(disk, journal_block + t.tags[0].pos)[100] ^= 1;
        const torn = jbd2.parseTxn(&s, .{ .ctx = &src, .get = Src.get }, s.start, s.sequence, t);
        try testing.expect((torn == .bad) == csum);
    }
}
