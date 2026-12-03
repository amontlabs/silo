//! jbd2's log, as the kernel writes it in ext4's journal: its superblock, and one transaction read
//! from consecutive journal positions with every checksum the journal carries checked. The bytes
//! are the guest's: the tag layout, the counts and the positions are bounded before use, one pass
//! round the log is the most a transaction reads, and every break is a `Bad` with its reason.
//! Root inside can forge every checksum (the seed is the filesystem's UUID): they catch torn
//! blocks, not lies.

const std = @import("std");
const crc = @import("crc.zig");
const ext4 = @import("ext4.zig");

const be32 = ext4.be32;
pub const block_size = ext4.block_size;
pub const Block = ext4.Block;

pub const magic: u32 = 0xC03B_3998;
pub const incompat_revoke = 0x1;
pub const incompat_64bit = 0x2;
pub const incompat_async = 0x4;
pub const incompat_csum_v2 = 0x8;
pub const incompat_csum_v3 = 0x10;

pub const block_descriptor = 1;
pub const block_commit = 2;
pub const block_super_v1 = 3;
pub const block_super_v2 = 4;
pub const block_revoke = 5;

pub const flag_escape = 1;
pub const flag_same_uuid = 2;
pub const flag_last = 8;

/// The longest journal read: 1 GiB of 4 KiB blocks, the largest journal `mke2fs` makes.
pub const journal_max = 1 << 18;
/// The most blocks one transaction writes, and revokes, that the reader keeps. A transaction
/// reads at most one pass round the log, so no transaction of a journal the reader follows has
/// more tags than this; revokes past it are a `too_long`.
pub const tags_max = journal_max;
pub const revokes_max = journal_max;

pub const Reason = enum {
    superblock,
    feature,
    descriptor_checksum,
    block_checksum,
    commit_checksum,
    revoke_checksum,
    revoke_count,
    block_type,
    too_long,
    loop,
};

pub const Super = struct {
    maxlen: u32,
    first: u32,
    sequence: u32,
    start: u32,
    is64: bool,
    csum_v2: bool,
    csum_v3: bool,
    seed: u32,

    pub fn parse(b: []const u8) ?Super {
        if (b.len < 1024) return null;
        if (be32(b, 0) != magic) return null;
        const version = be32(b, 4);
        if (version != block_super_v1 and version != block_super_v2) return null;
        if (be32(b, 0xC) != block_size) return null;
        const incompat: u32 = if (version == block_super_v2) be32(b, 0x28) else 0;
        if (incompat & ~@as(u32, incompat_revoke | incompat_64bit | incompat_csum_v2 | incompat_csum_v3) != 0) return null;
        const v2 = incompat & incompat_csum_v2 != 0;
        const v3 = incompat & incompat_csum_v3 != 0;
        if (v2 and v3) return null;
        const s: Super = .{
            .maxlen = be32(b, 0x10),
            .first = be32(b, 0x14),
            .sequence = be32(b, 0x18),
            .start = be32(b, 0x1C),
            .is64 = incompat & incompat_64bit != 0,
            .csum_v2 = v2,
            .csum_v3 = v3,
            .seed = crc.raw(0xFFFF_FFFF, b[0x30..0x40]),
        };
        if (s.first == 0 or s.first >= s.maxlen or s.maxlen > journal_max) return null;
        if (s.start != 0 and (s.start < s.first or s.start >= s.maxlen)) return null;
        return s;
    }

    pub fn checksummed(self: *const Super) bool {
        return self.csum_v2 or self.csum_v3;
    }

    pub fn next(self: *const Super, pos: u32) u32 {
        return if (pos >= self.maxlen - 1) self.first else pos + 1;
    }

    fn tagBytes(self: *const Super) usize {
        if (self.csum_v3) return 16;
        return 8 + @as(usize, if (self.csum_v2) 2 else 0) + @as(usize, if (self.is64) 4 else 0);
    }

    fn tailOk(self: *const Super, b: *const Block) bool {
        if (!self.checksummed()) return true;
        const c = crc.raw(crc.raw(self.seed, b[0 .. block_size - 4]), &[_]u8{ 0, 0, 0, 0 });
        return c == be32(b, block_size - 4);
    }

    fn commitOk(self: *const Super, b: *const Block) bool {
        if (!self.checksummed()) return true;
        const c = crc.raw(crc.raw(crc.raw(self.seed, b[0..16]), &[_]u8{ 0, 0, 0, 0 }), b[20..]);
        return c == be32(b, 16);
    }

    fn dataOk(self: *const Super, seq: u32, data: *const Block, want: u32) bool {
        if (!self.checksummed()) return true;
        var s: [4]u8 = undefined;
        std.mem.writeInt(u32, &s, seq, .big);
        const c = crc.raw(crc.raw(self.seed, &s), data);
        return if (self.csum_v3) c == want else (c & 0xFFFF) == want;
    }

    /// Writes the checksums a journal block of `kind` carries, for the tests and the
    /// simulator's guest.
    pub fn seal(self: *const Super, kind: u32, b: *Block) void {
        if (!self.checksummed()) return;
        switch (kind) {
            block_descriptor, block_revoke => {
                std.mem.writeInt(u32, b[block_size - 4 ..][0..4], 0, .big);
                const c = crc.raw(crc.raw(self.seed, b[0 .. block_size - 4]), &[_]u8{ 0, 0, 0, 0 });
                std.mem.writeInt(u32, b[block_size - 4 ..][0..4], c, .big);
            },
            block_commit => {
                std.mem.writeInt(u32, b[16..20], 0, .big);
                const c = crc.raw(crc.raw(crc.raw(self.seed, b[0..16]), &[_]u8{ 0, 0, 0, 0 }), b[20..]);
                std.mem.writeInt(u32, b[16..20], c, .big);
            },
            else => {},
        }
    }

    /// The tag checksum of a data block.
    pub fn dataCsum(self: *const Super, seq: u32, data: *const Block) u32 {
        var s: [4]u8 = undefined;
        std.mem.writeInt(u32, &s, seq, .big);
        const c = crc.raw(crc.raw(self.seed, &s), data);
        return if (self.csum_v3) c else c & 0xFFFF;
    }
};

/// A block a transaction writes: where it goes in the filesystem, where its copy lies in the
/// journal, and whether its first four bytes were escaped.
pub const Tag = struct { fs_block: u64, pos: u32, escaped: bool };

pub const Txn = struct {
    seq: u32 = 0,
    start: u32 = 0,
    /// The position after its commit block.
    end: u32 = 0,
    tags: [tags_max]Tag = undefined,
    tag_count: usize = 0,
    revoked: [revokes_max]u64 = undefined,
    revoke_count: usize = 0,
    commit_sec: u64 = 0,
    commit_nsec: u32 = 0,
    /// Every block it read: descriptor, data, revoke and commit, in order.
    blocks_read: u32 = 0,

    pub fn tagSlice(self: *const Txn) []const Tag {
        return self.tags[0..self.tag_count];
    }

    pub fn revokeSlice(self: *const Txn) []const u64 {
        return self.revoked[0..self.revoke_count];
    }

    /// The bytes the filesystem block gets: the journal's copy, its magic put back if escaped.
    pub fn dataOf(tag: Tag, copy: *const Block, out: *Block) void {
        out.* = copy.*;
        if (tag.escaped) std.mem.writeInt(u32, out[0..4], magic, .big);
    }
};

pub const Parse = union(enum) {
    /// Committed, every checksum good.
    done,
    /// A block it needs is not there yet.
    missing: u32,
    /// The first block is not one of this transaction.
    not_here,
    bad: Reason,
};

/// What gives the journal's block at a position, or null when it has none.
pub const Source = struct {
    ctx: *anyopaque,
    get: *const fn (*anyopaque, u32) ?*const Block,
};

/// Reads transaction `seq` from position `start` into `t`.
pub fn parseTxn(j: *const Super, src: Source, start: u32, seq: u32, t: *Txn) Parse {
    t.* = .{ .seq = seq, .start = start, .end = start };
    if (start < j.first or start >= j.maxlen) return .{ .bad = .superblock };
    const tag_bytes = j.tagBytes();
    const tail: usize = if (j.checksummed()) 4 else 0;
    var pos = start;
    var budget: u32 = j.maxlen - j.first;
    // Every turn reads one block and spends one of the budget.
    while (true) {
        if (budget == 0) return .{ .bad = .loop };
        budget -= 1;
        const b = src.get(src.ctx, pos) orelse return .{ .missing = pos };
        if (be32(b, 0) != magic or be32(b, 8) != seq) {
            return if (pos == start) .not_here else .{ .missing = pos };
        }
        t.blocks_read += 1;
        switch (be32(b, 4)) {
            block_descriptor => {
                if (!j.tailOk(b)) return .{ .bad = .descriptor_checksum };
                var o: usize = 12;
                while (o + tag_bytes <= block_size - tail) {
                    var blk: u64 = be32(b, o);
                    var flags: u32 = undefined;
                    var want: u32 = 0;
                    if (j.csum_v3) {
                        flags = be32(b, o + 4);
                        if (j.is64) blk |= @as(u64, be32(b, o + 8)) << 32;
                        want = be32(b, o + 12);
                    } else {
                        if (j.csum_v2) want = std.mem.readInt(u16, b[o + 4 ..][0..2], .big);
                        // The flags are at byte 6 with or without a checksum.
                        flags = std.mem.readInt(u16, b[o + 6 ..][0..2], .big);
                        if (j.is64) blk |= @as(u64, be32(b, o + 8)) << 32;
                    }
                    o += tag_bytes;
                    if (flags & flag_same_uuid == 0) o += 16;
                    if (budget == 0) return .{ .bad = .loop };
                    budget -= 1;
                    pos = j.next(pos);
                    const d = src.get(src.ctx, pos) orelse return .{ .missing = pos };
                    t.blocks_read += 1;
                    if (!j.dataOk(seq, d, want)) return .{ .bad = .block_checksum };
                    if (t.tag_count == tags_max) return .{ .bad = .too_long };
                    t.tags[t.tag_count] = .{ .fs_block = blk, .pos = pos, .escaped = flags & flag_escape != 0 };
                    t.tag_count += 1;
                    if (flags & flag_last != 0) break;
                }
            },
            block_commit => {
                if (!j.commitOk(b)) return .{ .bad = .commit_checksum };
                t.commit_sec = std.mem.readInt(u64, b[0x30..0x38], .big);
                t.commit_nsec = be32(b, 0x38);
                t.end = j.next(pos);
                return .done;
            },
            block_revoke => {
                if (!j.tailOk(b)) return .{ .bad = .revoke_checksum };
                const count = be32(b, 12);
                if (count < 16 or count > block_size - tail) return .{ .bad = .revoke_count };
                const w: usize = if (j.is64) 8 else 4;
                var o: usize = 16;
                while (o + w <= count) : (o += w) {
                    const v: u64 = if (j.is64) std.mem.readInt(u64, b[o..][0..8], .big) else be32(b, o);
                    if (t.revoke_count == revokes_max) return .{ .bad = .too_long };
                    t.revoked[t.revoke_count] = v;
                    t.revoke_count += 1;
                }
            },
            else => return .{ .bad = .block_type },
        }
        pos = j.next(pos);
    }
}

const testing = std.testing;

test "a forged superblock is refused" {
    var b: Block = @splat(0);
    std.mem.writeInt(u32, b[0..4], magic, .big);
    std.mem.writeInt(u32, b[4..8], block_super_v2, .big);
    std.mem.writeInt(u32, b[0xC..0x10], block_size, .big);
    std.mem.writeInt(u32, b[0x10..0x14], 64, .big);
    std.mem.writeInt(u32, b[0x14..0x18], 1, .big);
    try testing.expect(Super.parse(&b) != null);
    std.mem.writeInt(u32, b[0x1C..0x20], 64, .big);
    try testing.expect(Super.parse(&b) == null);
    std.mem.writeInt(u32, b[0x1C..0x20], 0, .big);
    std.mem.writeInt(u32, b[0x28..0x2C], incompat_csum_v2 | incompat_csum_v3, .big);
    try testing.expect(Super.parse(&b) == null);
    std.mem.writeInt(u32, b[0x28..0x2C], incompat_async, .big);
    try testing.expect(Super.parse(&b) == null);
}

test "a journal as large as mke2fs makes them is read" {
    var b: Block = @splat(0);
    std.mem.writeInt(u32, b[0..4], magic, .big);
    std.mem.writeInt(u32, b[4..8], block_super_v2, .big);
    std.mem.writeInt(u32, b[0xC..0x10], block_size, .big);
    std.mem.writeInt(u32, b[0x14..0x18], 1, .big);
    // 128 MiB and 1 GiB: what mke2fs gives a disk of tens of GiB, and its largest.
    for ([_]u32{ 32768, 262144 }) |len| {
        std.mem.writeInt(u32, b[0x10..0x14], len, .big);
        try testing.expect(Super.parse(&b) != null);
    }
}
