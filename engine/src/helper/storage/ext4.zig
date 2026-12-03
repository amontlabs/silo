//! The parts of ext4 the storage reads: the superblock, the group descriptors, inodes, extent
//! trees and directory blocks. Every byte comes from the guest, which may forge any of them: each
//! rule the reader relies on is checked, every loop is bounded by a limit of this file, and a
//! break is an error the observer turns into a gap and the scrub into a refusal
//! (`file-changes-from-outside-v2`; the hardening of `research/2026-12-01-storage-parsers-
//! wave3-hardening`, O1 to O19).

const std = @import("std");

pub const block_size = 4096;
pub const Block = [block_size]u8;

/// The most block groups a filesystem may have: 512 GiB of 128 MiB groups.
pub const groups_max = 4096;
/// The most extents read of one inode.
pub const extents_max = 512;
/// The deepest extent tree: ext4 builds at most 5 levels below the inode.
pub const depth_max = 5;

pub const Error = error{
    NotExt4,
    BlockSize,
    /// A feature the reader does not follow: inline data, meta_bg, fast commits, sparse_super2.
    Feature,
    Superblock,
    Descriptor,
    Inode,
    Extent,
    Dirent,
    /// A block past the filesystem, or one the reader could not get.
    Unreadable,
};

pub fn le16(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}
pub fn le32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}
pub fn be32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .big);
}

pub const incompat_filetype = 0x2;
pub const incompat_recover = 0x4;
pub const incompat_meta_bg = 0x10;
pub const incompat_extents = 0x40;
pub const incompat_64bit = 0x80;
pub const incompat_inline = 0x8000;
pub const compat_has_journal = 0x4;
pub const compat_sparse_super2 = 0x200;
pub const compat_fast_commit = 0x400;
/// The orphan file: an inode whose blocks list the orphans, beside or in place of the superblock's
/// list.
pub const compat_orphan_file = 0x1000;
/// The orphan file may hold entries; the kernel sets it while mounted read-write.
pub const ro_orphan_present = 0x10000;
/// The magic at byte `orphan_block_magic_at` of each block of the orphan file.
pub const orphan_block_magic = 0x0b10ca04;
/// The inode numbers in one block of the orphan file: all of it but its 8-byte tail, the magic
/// and the block's checksum.
pub const orphan_block_slots = (block_size - 8) / 4;
pub const orphan_block_magic_at = orphan_block_slots * 4;
pub const ro_sparse_super = 0x1;
pub const incompat_flex_bg = 0x200;
pub const incompat_csum_seed = 0x2000;

/// The incompatible features the reader follows; any other bit could move what it reads.
pub const incompat_read: u32 = incompat_filetype | incompat_recover | incompat_extents | incompat_64bit | incompat_flex_bg | incompat_csum_seed;
/// The read-only features it follows: sparse_super, large_file, huge_file, gdt_csum, dir_nlink,
/// extra_isize, metadata_csum, and orphan_present on a filesystem with an orphan file, whose
/// entries the scrub reads. bigalloc (0x200) counts extents in clusters and is refused, as is
/// orphan_present without an orphan file: a fork's scrub must reach every orphan. Any bit not
/// named here is refused.
pub const ro_read: u32 = 0x1 | 0x2 | 0x8 | 0x10 | 0x20 | 0x40 | 0x400 | ro_orphan_present;

/// Group flags.
pub const bg_inode_uninit = 0x1;
pub const bg_block_uninit = 0x2;

/// What reads a block of the filesystem, by number, into `out`.
pub const Reader = struct {
    ctx: *anyopaque,
    read: *const fn (*anyopaque, u64, *Block) Error!void,

    pub fn get(self: Reader, b: u64, out: *Block) Error!void {
        return self.read(self.ctx, b, out);
    }
};

pub const Group = struct { bbitmap: u64, ibitmap: u64, itable: u64, flags: u16 };

/// Where everything of one filesystem lies.
pub const Geo = struct {
    blocks_count: u64,
    inodes_count: u32,
    ipg: u32,
    bpg: u32,
    inode_size: u32,
    ngroups: u32,
    desc_size: u32,
    first_data: u64,
    journal_ino: u32,
    feature_compat: u32,
    feature_incompat: u32,
    feature_ro: u32,
    /// The orphan file's inode, from `s_orphan_file_inum`, or 0 when there is none.
    orphan_ino: u32,
    /// The orphan file may hold entries.
    orphan_present: bool,
    gdt_blocks: u64,
    reserved_gdt: u64,
    sparse_super: bool,
    itable_blocks: u64,
    groups: []Group,

    pub fn deinit(self: *Geo, gpa: std.mem.Allocator) void {
        gpa.free(self.groups);
    }

    /// `sb` is the 1024 bytes at byte 1024 of the filesystem.
    pub fn parse(gpa: std.mem.Allocator, sb: []const u8, reader: Reader) (Error || error{OutOfMemory})!Geo {
        if (sb.len < 1024) return error.Superblock;
        if (le16(sb, 56) != 0xEF53) return error.NotExt4;
        // Compared before any shift: a forged log never shifts out of range.
        if (le32(sb, 24) != 2) return error.BlockSize;
        const incompat = le32(sb, 0x60);
        const compat = le32(sb, 0x5C);
        const ro = le32(sb, 0x64);
        if (incompat & ~incompat_read != 0) return error.Feature;
        if (ro & ~ro_read != 0) return error.Feature;
        if (compat & (compat_fast_commit | compat_sparse_super2) != 0) return error.Feature;
        if (ro & ro_orphan_present != 0 and compat & compat_orphan_file == 0) return error.Feature;
        const is64 = incompat & incompat_64bit != 0;
        const blocks_count = @as(u64, le32(sb, 4)) | if (is64) @as(u64, le32(sb, 0x150)) << 32 else 0;
        const ipg = le32(sb, 40);
        const bpg = le32(sb, 32);
        const inodes_count = le32(sb, 0);
        const inode_size: u32 = if (le32(sb, 76) >= 1) le16(sb, 88) else 128;
        const first_data: u64 = le32(sb, 20);
        const desc_size: u32 = if (is64) le16(sb, 0xFE) else 32;
        if (inode_size < 128 or inode_size > block_size or !std.math.isPowerOfTwo(inode_size)) return error.Superblock;
        const per = block_size / inode_size;
        if (bpg < 8 or bpg > 32768 or ipg < per or ipg > 32768 or ipg % per != 0) return error.Superblock;
        if (is64 and (desc_size < 64 or desc_size > 1024 or !std.math.isPowerOfTwo(desc_size))) return error.Descriptor;
        if (first_data >= blocks_count) return error.Superblock;
        const ngroups64 = std.math.divCeil(u64, blocks_count - first_data, bpg) catch return error.Superblock;
        if (ngroups64 == 0 or ngroups64 > groups_max) return error.Superblock;
        const ngroups: u32 = @intCast(ngroups64);
        if (@as(u64, inodes_count) != @as(u64, ipg) * ngroups) return error.Superblock;
        const gdt_blocks = std.math.divCeil(u64, ngroups64 * desc_size, block_size) catch return error.Superblock;
        const itable_blocks = std.math.divCeil(u64, @as(u64, ipg) * inode_size, block_size) catch return error.Superblock;
        const orphan_ino: u32 = if (compat & compat_orphan_file != 0) le32(sb, 0x280) else 0;
        if (compat & compat_orphan_file != 0 and (orphan_ino == 0 or orphan_ino > inodes_count)) return error.Superblock;
        var geo: Geo = .{
            .blocks_count = blocks_count,
            .inodes_count = inodes_count,
            .ipg = ipg,
            .bpg = bpg,
            .inode_size = inode_size,
            .ngroups = ngroups,
            .desc_size = desc_size,
            .first_data = first_data,
            .journal_ino = if (compat & compat_has_journal != 0) le32(sb, 0xE0) else 0,
            .feature_compat = compat,
            .feature_incompat = incompat,
            .feature_ro = ro,
            .orphan_ino = orphan_ino,
            .orphan_present = ro & ro_orphan_present != 0,
            .gdt_blocks = gdt_blocks,
            .reserved_gdt = le16(sb, 0xCE),
            .sparse_super = ro & ro_sparse_super != 0,
            .itable_blocks = itable_blocks,
            .groups = try gpa.alloc(Group, ngroups),
        };
        errdefer gpa.free(geo.groups);
        var block: Block = undefined;
        var loaded: ?u64 = null;
        for (geo.groups, 0..) |*g, gi| {
            const off = @as(u64, gi) * desc_size;
            const at = first_data + 1 + off / block_size;
            if (at >= blocks_count) return error.Descriptor;
            if (loaded != at) {
                try reader.get(at, &block);
                loaded = at;
            }
            const d = block[@intCast(off % block_size)..][0..desc_size];
            const big = desc_size >= 64;
            g.* = .{
                .bbitmap = @as(u64, le32(d, 0)) | if (big) @as(u64, le32(d, 0x20)) << 32 else 0,
                .ibitmap = @as(u64, le32(d, 4)) | if (big) @as(u64, le32(d, 0x24)) << 32 else 0,
                .itable = @as(u64, le32(d, 8)) | if (big) @as(u64, le32(d, 0x28)) << 32 else 0,
                .flags = le16(d, 0x12),
            };
            if (!geo.within(g.bbitmap, 1) or !geo.within(g.ibitmap, 1) or !geo.within(g.itable, itable_blocks)) return error.Descriptor;
        }
        return geo;
    }

    /// Whether blocks `start..start+n` lie in the filesystem's data area.
    pub fn within(self: *const Geo, start: u64, n: u64) bool {
        if (start < self.first_data) return false;
        const end = std.math.add(u64, start, n) catch return false;
        return end <= self.blocks_count;
    }

    /// The block and the byte in it of inode `ino`.
    pub fn inodeLoc(self: *const Geo, ino: u32) Error!struct { block: u64, off: usize } {
        if (ino == 0 or ino > self.inodes_count) return error.Inode;
        const g = (ino - 1) / self.ipg;
        if (g >= self.ngroups) return error.Inode;
        const i = (ino - 1) % self.ipg;
        const off = @as(u64, i) * self.inode_size;
        return .{ .block = self.groups[g].itable + off / block_size, .off = @intCast(off % block_size) };
    }

    /// The first inode held in block `b`, when `b` is a block of an inode table. The tables lie
    /// one after another (flex_bg) or each at the start of its group: both are found by a
    /// division and checked, and any other layout by a walk of the groups.
    pub fn itableInode(self: *const Geo, b: u64) ?u32 {
        const per: u64 = block_size / self.inode_size;
        var guess: [2]?u64 = .{ null, null };
        if (self.groups.len > 0 and b >= self.groups[0].itable) guess[0] = (b - self.groups[0].itable) / self.itable_blocks;
        if (b >= self.first_data) guess[1] = (b - self.first_data) / self.bpg;
        for (0..guess.len + self.groups.len) |k| {
            const gi: u64 = if (k < guess.len) guess[k] orelse continue else k - guess.len;
            if (gi >= self.groups.len) continue;
            const g = self.groups[@intCast(gi)];
            if (b >= g.itable and b - g.itable < self.itable_blocks) return @intCast(gi * self.ipg + (b - g.itable) * per + 1);
        }
        return null;
    }

    fn hasSuper(self: *const Geo, g: u32) bool {
        if (!self.sparse_super or g <= 1) return true;
        for ([_]u32{ 3, 5, 7 }) |base| {
            var p: u64 = base;
            while (p < g) p *= base;
            if (p == g) return true;
        }
        return false;
    }

    /// Whether `b` is the filesystem's own: a superblock or a copy, descriptors and the blocks
    /// kept for them, a bitmap, an inode table.
    pub fn isStaticMeta(self: *const Geo, b: u64) bool {
        if (b < self.first_data) return true;
        for (self.groups, 0..) |g, gi| {
            const gn: u32 = @intCast(gi);
            if (self.hasSuper(gn)) {
                const start = self.first_data + @as(u64, gn) * self.bpg;
                if (b >= start and b < start + 1 + self.gdt_blocks + self.reserved_gdt) return true;
            }
            if (b == g.bbitmap or b == g.ibitmap) return true;
            if (b >= g.itable and b < g.itable + self.itable_blocks) return true;
        }
        return false;
    }
};

pub const extents_flag = 0x80000;
pub const inline_flag = 0x1000_0000;

pub const Kind = enum { dir, file, link, other };

pub const Inode = struct {
    mode: u16,
    size: u64,
    mtime: u32,
    links: u16,
    flags: u32,
    iblock: [60]u8,
    generation: u32,
    dtime: u32,

    pub fn parse(b: []const u8) Error!Inode {
        if (b.len < 128) return error.Inode;
        return .{
            .mode = le16(b, 0),
            .size = @as(u64, le32(b, 4)) | @as(u64, le32(b, 108)) << 32,
            .mtime = le32(b, 16),
            .dtime = le32(b, 20),
            .links = le16(b, 26),
            .flags = le32(b, 32),
            .iblock = b[40..100].*,
            .generation = le32(b, 100),
        };
    }

    pub fn kind(self: *const Inode) Kind {
        return switch (self.mode & 0xF000) {
            0x4000 => .dir,
            0x8000 => .file,
            0xA000 => .link,
            else => .other,
        };
    }

    /// In use: a mode, and a name or an open file keeping it.
    pub fn inUse(self: *const Inode) bool {
        return self.mode != 0 and (self.links > 0 or self.dtime == 0);
    }
};

pub const Extent = struct { lblk: u32, pblk: u64, len: u32 };

/// The extents of an inode, in `out`, and the blocks of its tree in `tree`; returns how many of
/// each. Fast symlinks, devices and inline data have none.
pub fn extents(geo: *const Geo, ino: *const Inode, reader: Reader, out: []Extent, tree: []u64) Error!struct { extents: usize, tree: usize } {
    var w: Walk = .{ .geo = geo, .reader = reader, .out = out, .tree = tree };
    if (ino.flags & inline_flag != 0) return .{ .extents = 0, .tree = 0 };
    if (ino.flags & extents_flag == 0) {
        if (std.mem.allEqual(u8, &ino.iblock, 0)) return .{ .extents = 0, .tree = 0 };
        switch (ino.kind()) {
            .link, .other => return .{ .extents = 0, .tree = 0 },
            .dir, .file => return error.Extent,
        }
    }
    try w.node(&ino.iblock, null, depth_max + 1);
    return .{ .extents = w.n, .tree = w.t };
}

const Walk = struct {
    geo: *const Geo,
    reader: Reader,
    out: []Extent,
    tree: []u64,
    n: usize = 0,
    t: usize = 0,
    next_lblk: u64 = 0,

    fn node(self: *Walk, bytes: []const u8, want: ?u16, budget: u32) Error!void {
        if (budget == 0 or bytes.len < 12) return error.Extent;
        if (le16(bytes, 0) != 0xF30A) return error.Extent;
        const n = le16(bytes, 2);
        const max = le16(bytes, 4);
        const depth = le16(bytes, 6);
        if (n > max or 12 + 12 * @as(usize, max) > bytes.len or depth > depth_max) return error.Extent;
        if (want) |d| {
            if (d != depth) return error.Extent;
        }
        for (0..n) |i| {
            const e = bytes[12 + 12 * i ..][0..12];
            if (depth == 0) {
                const raw = le16(e, 4);
                const len: u32 = if (raw > 32768) raw - 32768 else raw;
                const lblk = le32(e, 0);
                const pblk = @as(u64, le32(e, 8)) | @as(u64, le16(e, 6)) << 32;
                if (len == 0 or lblk < self.next_lblk) return error.Extent;
                if (!self.geo.within(pblk, len)) return error.Extent;
                if (self.n == self.out.len) return error.Extent;
                self.out[self.n] = .{ .lblk = lblk, .pblk = pblk, .len = len };
                self.n += 1;
                self.next_lblk = @as(u64, lblk) + len;
            } else {
                const leaf = @as(u64, le32(e, 4)) | @as(u64, le16(e, 8)) << 32;
                if (!self.geo.within(leaf, 1)) return error.Extent;
                // A tree block reached twice is a loop or a forged tree.
                for (self.tree[0..self.t]) |seen| if (seen == leaf) return error.Extent;
                if (self.t == self.tree.len) return error.Extent;
                self.tree[self.t] = leaf;
                self.t += 1;
                var child: Block = undefined;
                try self.reader.get(leaf, &child);
                try self.node(&child, depth - 1, budget - 1);
            }
        }
    }
};

pub const Dirent = struct { ino: u32, file_type: u8, name: []const u8 };

/// The live entries of a directory block, "." and ".." left out, one at a time.
pub const Dirents = struct {
    block: []const u8,
    at: usize = 0,

    pub fn next(self: *Dirents) Error!?Dirent {
        // Each entry is at least 8 bytes: at most 512 in a block.
        for (0..block_size / 8 + 1) |_| {
            if (self.at + 8 > self.block.len) return null;
            const o = self.at;
            const ino = le32(self.block, o);
            const rec = le16(self.block, o + 4);
            const nl = self.block[o + 6];
            if (rec < 8 or rec % 4 != 0 or o + rec > self.block.len) return error.Dirent;
            if (ino != 0 and 8 + @as(usize, nl) > rec) return error.Dirent;
            self.at += rec;
            if (ino == 0 or nl == 0) continue;
            const name = self.block[o + 8 ..][0..nl];
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (std.mem.indexOfScalar(u8, name, '/') != null or std.mem.indexOfScalar(u8, name, 0) != null) return error.Dirent;
            return .{ .ino = ino, .file_type = self.block[o + 7], .name = name };
        }
        return error.Dirent;
    }
};

/// A run of blocks.
pub const Range = struct { start: u64, len: u64 };

/// The blocks `Geo.isStaticMeta` names, as ranges in `out`, which holds `4 * ngroups + 1`:
/// returns how many it wrote. They are in group order, neither sorted nor merged.
pub fn staticRanges(geo: *const Geo, out: []Range) usize {
    var n: usize = 0;
    if (out.len == 0) return 0;
    if (geo.first_data > 0) {
        out[n] = .{ .start = 0, .len = geo.first_data };
        n += 1;
    }
    for (geo.groups, 0..) |g, gi| {
        if (n + 4 > out.len) break;
        const gn: u32 = @intCast(gi);
        if (geo.hasSuper(gn)) {
            out[n] = .{ .start = geo.first_data + @as(u64, gn) * geo.bpg, .len = 1 + geo.gdt_blocks + geo.reserved_gdt };
            n += 1;
        }
        out[n] = .{ .start = g.bbitmap, .len = 1 };
        out[n + 1] = .{ .start = g.ibitmap, .len = 1 };
        out[n + 2] = .{ .start = g.itable, .len = geo.itable_blocks };
        n += 3;
    }
    return n;
}

const testing = std.testing;

test "directory entries refuse a record that leaves the block" {
    var b: Block = @splat(0);
    std.mem.writeInt(u32, b[0..4], 12, .little);
    std.mem.writeInt(u16, b[4..6], 16, .little);
    b[6] = 3;
    @memcpy(b[8..11], "abc");
    std.mem.writeInt(u16, b[16 + 4 ..][0..2], block_size - 16, .little);
    var it: Dirents = .{ .block = &b };
    const e = (try it.next()).?;
    try testing.expectEqualStrings("abc", e.name);
    try testing.expect((try it.next()) == null);
    std.mem.writeInt(u16, b[4..6], 3, .little);
    var bad: Dirents = .{ .block = &b };
    try testing.expectError(error.Dirent, bad.next());
}

test "a filesystem with a feature the reader does not follow is refused" {
    const image = @import("image.zig");
    const gpa = testing.allocator;
    const img = try gpa.alloc(u8, 64 * block_size);
    defer gpa.free(img);
    const R = struct {
        img: []const u8,
        fn read(ctx: *anyopaque, b: u64, out: *Block) Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if ((b + 1) * block_size > self.img.len) return error.Unreadable;
            out.* = self.img[@intCast(b * block_size)..][0..block_size].*;
        }
    };
    var r: R = .{ .img = img };
    const reader: Reader = .{ .ctx = &r, .read = R.read };
    // bigalloc counts blocks in clusters; an unknown incompat bit could change any layout.
    for ([_]struct { at: usize, bit: u32 }{ .{ .at = 0x64, .bit = 0x200 }, .{ .at = 0x64, .bit = 0x1000 }, .{ .at = 0x64, .bit = 0x10000 }, .{ .at = 0x60, .bit = 0x10000 }, .{ .at = 0x60, .bit = 0x1 } }) |c| {
        try image.format(img, true);
        const sb = img[1024..2048];
        std.mem.writeInt(u32, sb[c.at..][0..4], le32(sb, c.at) | c.bit, .little);
        try testing.expectError(error.Feature, Geo.parse(gpa, sb, reader));
    }
    // What mke2fs sets by default is read.
    try image.format(img, true);
    const sb = img[1024..2048];
    std.mem.writeInt(u32, sb[0x60..0x64], le32(sb, 0x60) | 0x200 | 0x2000 | 0x4, .little);
    std.mem.writeInt(u32, sb[0x64..0x68], le32(sb, 0x64) | 0x2 | 0x8 | 0x10 | 0x20 | 0x40 | 0x400, .little);
    std.mem.writeInt(u32, sb[0x5C..0x60], le32(sb, 0x5C) | 0x38, .little);
    var geo = try Geo.parse(gpa, sb, reader);
    geo.deinit(gpa);
    // An orphan file, as Ubuntu 26.04's mke2fs makes it, with entries while mounted: read.
    std.mem.writeInt(u32, sb[0x5C..0x60], le32(sb, 0x5C) | compat_orphan_file, .little);
    std.mem.writeInt(u32, sb[0x64..0x68], le32(sb, 0x64) | ro_orphan_present, .little);
    std.mem.writeInt(u32, sb[0x280..0x284], 12, .little);
    var with = try Geo.parse(gpa, sb, reader);
    defer with.deinit(gpa);
    try testing.expect(with.orphan_present);
    try testing.expectEqual(@as(u32, 12), with.orphan_ino);
    // An orphan file that names no inode is refused.
    std.mem.writeInt(u32, sb[0x280..0x284], 0, .little);
    try testing.expectError(error.Superblock, Geo.parse(gpa, sb, reader));
}
