//! The CRC32C checksums ext4's `metadata_csum` and jbd2's checksum v2/v3 keep over the metadata
//! the scrub rewrites or reads: the ext4 superblock, an inode, a directory block's tail, a block
//! of the orphan file, and the jbd2 superblock. Each is the bare CRC32C update of `crc.raw`, as the kernel's `ext4_chksum` and
//! `jbd2_chksum` compute it. A block rewritten without its checksum makes the filesystem refuse
//! to mount, or mark it in error.

const std = @import("std");
const crc = @import("crc.zig");

pub const ro_metadata_csum = 0x400;
pub const incompat_csum_seed = 0x2000;

fn le32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}

/// Whether the filesystem of superblock `sb` (its 1024 bytes) keeps metadata checksums.
pub fn metadataCsum(sb: []const u8) bool {
    return le32(sb, 0x64) & ro_metadata_csum != 0;
}

/// The seed every metadata checksum starts from: the superblock's own, or the UUID's.
pub fn seed(sb: []const u8) u32 {
    if (le32(sb, 0x60) & incompat_csum_seed != 0) return le32(sb, 0x270);
    return crc.raw(0xFFFF_FFFF, sb[0x68..0x78]);
}

/// Writes the superblock's checksum, at 0x3FC, over the bytes before it.
pub fn sealSuper(sb: []u8) void {
    std.mem.writeInt(u32, sb[0x3FC..0x400], crc.raw(0xFFFF_FFFF, sb[0..0x3FC]), .little);
}

pub fn superOk(sb: []const u8) bool {
    return le32(sb, 0x3FC) == crc.raw(0xFFFF_FFFF, sb[0..0x3FC]);
}

/// The seed of one inode's checksums: the filesystem's, its number and its generation.
pub fn inodeSeed(fs_seed: u32, ino: u32, gen: u32) u32 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, ino, .little);
    var c = crc.raw(fs_seed, &b);
    std.mem.writeInt(u32, &b, gen, .little);
    c = crc.raw(c, &b);
    return c;
}

/// The checksum of an inode's `bytes`, its own two checksum fields read as zeros.
fn inodeSum(fs_seed: u32, ino: u32, bytes: []const u8) struct { sum: u32, hi: bool } {
    const gen = le32(bytes, 100);
    const zero: [2]u8 = .{ 0, 0 };
    var c = crc.raw(inodeSeed(fs_seed, ino, gen), bytes[0..0x7C]);
    c = crc.raw(c, &zero);
    c = crc.raw(c, bytes[0x7E..128]);
    var hi = false;
    if (bytes.len > 128) {
        const extra = std.mem.readInt(u16, bytes[128..130], .little);
        c = crc.raw(c, bytes[128..0x82]);
        var at: usize = 0x82;
        if (128 + @as(usize, extra) >= 0x84) {
            c = crc.raw(c, &zero);
            at = 0x84;
            hi = true;
        }
        c = crc.raw(c, bytes[at..]);
    }
    return .{ .sum = c, .hi = hi };
}

/// Writes an inode's checksum: the low half at 0x7C, the high half at 0x82 when the inode
/// has room for it.
pub fn sealInode(fs_seed: u32, ino: u32, bytes: []u8) void {
    const r = inodeSum(fs_seed, ino, bytes);
    std.mem.writeInt(u16, bytes[0x7C..0x7E], @truncate(r.sum), .little);
    if (r.hi) std.mem.writeInt(u16, bytes[0x82..0x84], @truncate(r.sum >> 16), .little);
}

pub fn inodeOk(fs_seed: u32, ino: u32, bytes: []const u8) bool {
    const r = inodeSum(fs_seed, ino, bytes);
    if (std.mem.readInt(u16, bytes[0x7C..0x7E], .little) != @as(u16, @truncate(r.sum))) return false;
    if (!r.hi) return true;
    return std.mem.readInt(u16, bytes[0x82..0x84], .little) == @as(u16, @truncate(r.sum >> 16));
}

/// Whether a directory block ends with the 12-byte tail that holds its checksum.
pub fn hasDirTail(block: []const u8) bool {
    const t = block[block.len - 12 ..];
    return le32(t, 0) == 0 and std.mem.readInt(u16, t[4..6], .little) == 12 and t[6] == 0 and t[7] == 0xDE;
}

/// Writes a directory block's tail checksum, seeded by its directory's inode.
pub fn sealDirBlock(dir_seed: u32, block: []u8) void {
    const n = block.len - 12;
    std.mem.writeInt(u32, block[n + 8 ..][0..4], crc.raw(dir_seed, block[0..n]), .little);
}

pub fn dirBlockOk(dir_seed: u32, block: []const u8) bool {
    const n = block.len - 12;
    return le32(block, n + 8) == crc.raw(dir_seed, block[0..n]);
}

/// The checksum of one block of the orphan file, at `pblk` on the disk: over the block's number
/// and its inode numbers, seeded by the orphan file's inode, as the kernel's
/// `ext4_orphan_file_block_csum` computes it. It sits in the block's last 4 bytes, after the
/// magic.
fn orphanBlockSum(fs_seed: u32, ino: u32, gen: u32, pblk: u64, block: []const u8) u32 {
    var nr: [8]u8 = undefined;
    std.mem.writeInt(u64, &nr, pblk, .little);
    const c = crc.raw(inodeSeed(fs_seed, ino, gen), &nr);
    return crc.raw(c, block[0 .. block.len - 8]);
}

pub fn sealOrphanBlock(fs_seed: u32, ino: u32, gen: u32, pblk: u64, block: []u8) void {
    std.mem.writeInt(u32, block[block.len - 4 ..][0..4], orphanBlockSum(fs_seed, ino, gen, pblk, block), .little);
}

pub fn orphanBlockOk(fs_seed: u32, ino: u32, gen: u32, pblk: u64, block: []const u8) bool {
    return le32(block, block.len - 4) == orphanBlockSum(fs_seed, ino, gen, pblk, block);
}

/// Writes the jbd2 superblock's checksum, at 0xFC, over its 1024 bytes with the field zero.
pub fn sealJournalSuper(jsb: []u8) void {
    std.mem.writeInt(u32, jsb[0xFC..0x100], 0, .big);
    std.mem.writeInt(u32, jsb[0xFC..0x100], crc.raw(0xFFFF_FFFF, jsb[0..1024]), .big);
}

pub fn journalSuperOk(jsb: []const u8) bool {
    var copy: [1024]u8 = jsb[0..1024].*;
    std.mem.writeInt(u32, copy[0xFC..0x100], 0, .big);
    return std.mem.readInt(u32, jsb[0xFC..0x100], .big) == crc.raw(0xFFFF_FFFF, &copy);
}

test "a sealed block reads as sealed, and any change breaks it" {
    var sb: [1024]u8 = @splat(0x11);
    sealSuper(&sb);
    try std.testing.expect(superOk(&sb));
    sb[3] ^= 1;
    try std.testing.expect(!superOk(&sb));
    var ino: [256]u8 = @splat(0);
    std.mem.writeInt(u16, ino[128..130], 32, .little);
    sealInode(7, 12, &ino);
    try std.testing.expect(inodeOk(7, 12, &ino));
    try std.testing.expect(!inodeOk(7, 13, &ino));
    var jsb: [1024]u8 = @splat(0x22);
    sealJournalSuper(&jsb);
    try std.testing.expect(journalSuperOk(&jsb));
    jsb[0x1C] ^= 1;
    try std.testing.expect(!journalSuperOk(&jsb));
    var ob: [4096]u8 = @splat(0);
    std.mem.writeInt(u32, ob[0..4], 27, .little);
    sealOrphanBlock(7, 12, 3, 57, &ob);
    try std.testing.expect(orphanBlockOk(7, 12, 3, 57, &ob));
    try std.testing.expect(!orphanBlockOk(7, 12, 3, 58, &ob));
    try std.testing.expect(!orphanBlockOk(7, 12, 4, 57, &ob));
}
