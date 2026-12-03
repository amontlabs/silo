//! A delta's index: one 32-byte entry per block copied, little-endian, appended in the order the
//! copies were made (`checkpoint-per-system-v2`, audit rule 8):
//!
//! | bytes  | field                                                           |
//! |--------|-----------------------------------------------------------------|
//! | 0..4   | magic, `SDX1`                                                   |
//! | 4..8   | the batch the copy was flushed in                               |
//! | 8..16  | the block of `disk.raw`                                         |
//! | 16..24 | the offset of its 4 KiB in the delta's data, or `zero` for none |
//! | 24..28 | CRC32C of the 4 KiB copied                                      |
//! | 28..32 | CRC32C of bytes 0..28                                           |
//!
//! An entry whose own CRC fails is torn, or the zeros a crash leaves at the end of the file:
//! zeros never read as "block 0 at offset 0". A reader skips it, and an entry whose data does not
//! match its CRC. A copy's guest write is let through only once its data and its entry are on
//! the drive, so a copy that did not reach the drive belongs to a write that never landed: the
//! block reads on from the next delta or the disk, which still hold it.

const std = @import("std");
const crc = @import("crc.zig");

pub const block_size = 4096;
pub const entry_size = 32;
pub const magic: u32 = 0x3158_4453; // "SDX1"
/// The data offset of a block that held only zeros: nothing is stored for it.
pub const zero: u64 = std.math.maxInt(u64);

const zero_block: [block_size]u8 = @splat(0);
/// The CRC32C of a block of zeros.
pub const zero_crc: u32 = blk: {
    @setEvalBranchQuota(200_000);
    break :blk crc.of(&zero_block);
};

pub const Entry = struct {
    batch: u32,
    block: u64,
    off: u64,
    data_crc: u32,

    pub fn encode(self: Entry) [entry_size]u8 {
        var out: [entry_size]u8 = undefined;
        std.mem.writeInt(u32, out[0..4], magic, .little);
        std.mem.writeInt(u32, out[4..8], self.batch, .little);
        std.mem.writeInt(u64, out[8..16], self.block, .little);
        std.mem.writeInt(u64, out[16..24], self.off, .little);
        std.mem.writeInt(u32, out[24..28], self.data_crc, .little);
        std.mem.writeInt(u32, out[28..32], crc.of(out[0..28]), .little);
        return out;
    }

    /// The entry, or null when it is torn. With `trust` (the planted `skip_crc`), nothing is
    /// checked: zeros read as block 0.
    pub fn decode(bytes: *const [entry_size]u8, trust: bool) ?Entry {
        if (!trust) {
            if (std.mem.readInt(u32, bytes[0..4], .little) != magic) return null;
            if (std.mem.readInt(u32, bytes[28..32], .little) != crc.of(bytes[0..28])) return null;
        }
        return .{
            .batch = std.mem.readInt(u32, bytes[4..8], .little),
            .block = std.mem.readInt(u64, bytes[8..16], .little),
            .off = std.mem.readInt(u64, bytes[16..24], .little),
            .data_crc = std.mem.readInt(u32, bytes[24..28], .little),
        };
    }

    /// Whether the entry's offset can hold its data in a file of `data_len` bytes.
    pub fn offsetFits(self: Entry, data_len: u64) bool {
        if (self.off == zero) return true;
        if (self.off % block_size != 0) return false;
        return self.off <= data_len and data_len - self.off >= block_size;
    }
};

pub fn isZero(block: []const u8) bool {
    return std.mem.allEqual(u8, block, 0);
}

test "an entry round-trips, and zeros or a torn entry never read" {
    const e: Entry = .{ .batch = 3, .block = 77, .off = 8192, .data_crc = 0xDEAD };
    const bytes = e.encode();
    const back = Entry.decode(&bytes, false).?;
    try std.testing.expectEqual(e, back);
    const zeros: [entry_size]u8 = @splat(0);
    try std.testing.expect(Entry.decode(&zeros, false) == null);
    try std.testing.expect(Entry.decode(&zeros, true) != null);
    for (0..entry_size) |i| {
        var torn = bytes;
        torn[i] ^= 0x40;
        try std.testing.expect(Entry.decode(&torn, false) == null);
    }
    try std.testing.expect(!(Entry{ .batch = 0, .block = 0, .off = 4097, .data_crc = 0 }).offsetFits(1 << 20));
    try std.testing.expect(!(Entry{ .batch = 0, .block = 0, .off = 4096, .data_crc = 0 }).offsetFits(4096));
    try std.testing.expect((Entry{ .batch = 0, .block = 0, .off = zero, .data_crc = 0 }).offsetFits(0));
}
