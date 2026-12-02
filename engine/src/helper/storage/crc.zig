//! CRC32C (Castagnoli), as the delta index, ext4 and jbd2 use it. `raw` is the bare update with
//! no inversion before or after, which jbd2 and ext4 chain from their seeds; `of` is the usual
//! CRC32C of a buffer, inverted at both ends.

const table: [256]u32 = blk: {
    @setEvalBranchQuota(5000);
    const poly: u32 = 0x82F6_3B78;
    var t: [256]u32 = undefined;
    for (&t, 0..) |*e, i| {
        var crc: u32 = i;
        for (0..8) |_| crc = (crc >> 1) ^ ((crc & 1) * poly);
        e.* = crc;
    }
    break :blk t;
};

/// The bare update of `crc` with `bytes`.
pub fn raw(crc: u32, bytes: []const u8) u32 {
    var c = crc;
    for (bytes) |b| c = table[(c ^ b) & 0xFF] ^ (c >> 8);
    return c;
}

/// The CRC32C of `bytes`.
pub fn of(bytes: []const u8) u32 {
    return ~raw(0xFFFF_FFFF, bytes);
}

const std = @import("std");

test "matches the usual CRC32C" {
    try std.testing.expectEqual(@as(u32, 0xE306_9283), of("123456789"));
    try std.testing.expectEqual(of("123456789"), ~raw(raw(0xFFFF_FFFF, "1234"), "56789"));
}
