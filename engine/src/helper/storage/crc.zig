//! CRC32C (Castagnoli), as the delta index, ext4 and jbd2 use it. `raw` is the bare update with
//! no inversion before or after, which jbd2 and ext4 chain from their seeds; `of` is the usual
//! CRC32C of a buffer, inverted at both ends.

const std = @import("std");

/// Slicing-by-8 CRC32C tables (Castagnoli, reflected polynomial `0x82F6_3B78`). Kept local here
/// because `storage` intentionally does not import `engine`/`protocol`.
const tables: [8][256]u32 = blk: {
    @setEvalBranchQuota(50_000);
    const poly: u32 = 0x82F6_3B78;
    var t: [8][256]u32 = undefined;
    for (&t[0], 0..) |*e, i| {
        var c: u32 = i;
        for (0..8) |_| c = (c >> 1) ^ ((c & 1) * poly);
        e.* = c;
    }
    for (1..8) |k| {
        for (0..256) |i| {
            const prev = t[k - 1][i];
            t[k][i] = (prev >> 8) ^ t[0][prev & 0xFF];
        }
    }
    break :blk t;
};

/// The bare update of `crc` with `bytes`.
pub fn raw(crc: u32, bytes: []const u8) u32 {
    var c = crc;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        const lo = std.mem.readInt(u32, bytes[i..][0..4], .little) ^ c;
        const hi = std.mem.readInt(u32, bytes[i + 4 ..][0..4], .little);
        c = tables[7][lo & 0xFF] ^
            tables[6][(lo >> 8) & 0xFF] ^
            tables[5][(lo >> 16) & 0xFF] ^
            tables[4][lo >> 24] ^
            tables[3][hi & 0xFF] ^
            tables[2][(hi >> 8) & 0xFF] ^
            tables[1][(hi >> 16) & 0xFF] ^
            tables[0][hi >> 24];
    }
    while (i < bytes.len) : (i += 1) {
        c = tables[0][(c ^ bytes[i]) & 0xFF] ^ (c >> 8);
    }
    return c;
}

/// The CRC32C of `bytes`.
pub fn of(bytes: []const u8) u32 {
    return ~raw(0xFFFF_FFFF, bytes);
}

test "matches the usual CRC32C" {
    try std.testing.expectEqual(@as(u32, 0xE306_9283), of("123456789"));
    try std.testing.expectEqual(of("123456789"), ~raw(raw(0xFFFF_FFFF, "1234"), "56789"));
    // Matches the byte-by-byte table across every tail alignment and arbitrary seeds.
    var buf: [64]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i *% 37 +% 11);
    for (0..buf.len + 1) |len| {
        const seed: u32 = 0x1234_5678 ^ @as(u32, @intCast(len));
        var slow = seed;
        for (buf[0..len]) |b| slow = tables[0][(slow ^ b) & 0xFF] ^ (slow >> 8);
        try std.testing.expectEqual(slow, raw(seed, buf[0..len]));
    }
}
