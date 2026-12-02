//! The one file of the core allowed to narrow an integer, to wrap or to take an optional as
//! present. Everything else calls these.

const std = @import("std");

pub const Overflow = error{Overflow};

pub fn add(comptime T: type, a: T, b: T) Overflow!T {
    return std.math.add(T, a, b);
}

pub fn sub(comptime T: type, a: T, b: T) Overflow!T {
    return std.math.sub(T, a, b);
}

/// `a + b`, or the largest `u64` when the sum does not fit: a moment past the end of the clock
/// is its end.
pub fn addClamped(a: u64, b: u64) u64 {
    return a +| b;
}

/// `a - b`, or 0 when `b` is past `a`: the time since a moment still ahead is none.
pub fn subClamped(a: u64, b: u64) u64 {
    return a -| b;
}

/// Narrows `value` to `T`, or fails when it does not fit.
pub fn narrow(comptime T: type, value: anytype) Overflow!T {
    return std.math.cast(T, value) orelse error.Overflow;
}

/// The value `value` holds, which the caller knows is there: a null breaks that assumption and
/// stops, as `std.debug.assert` stops.
pub fn present(value: anytype) @typeInfo(@TypeOf(value)).optional.child {
    std.debug.assert(value != null);
    return value.?;
}

/// The slot of `seq` in a ring of `capacity` slots. The result is always below `capacity`, so it
/// fits in `usize`.
pub fn ringSlot(seq: u64, comptime capacity: u64) usize {
    comptime std.debug.assert(capacity > 0 and capacity <= std.math.maxInt(u32));
    // SAFETY: the remainder is below `capacity`, which fits in u32 and so in usize.
    return @intCast(seq % capacity);
}

test "narrow refuses what does not fit" {
    try std.testing.expectError(error.Overflow, narrow(u8, @as(u64, 256)));
    try std.testing.expectEqual(@as(u8, 255), try narrow(u8, @as(u64, 255)));
    try std.testing.expectError(error.Overflow, add(u64, std.math.maxInt(u64), 1));
    try std.testing.expectEqual(@as(usize, 1), ringSlot(4097, 4096));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), addClamped(std.math.maxInt(u64) - 1, 5));
    try std.testing.expectEqual(@as(u64, 7), addClamped(3, 4));
    try std.testing.expectEqual(@as(u64, 0), subClamped(3, 4));
    try std.testing.expectEqual(@as(u64, 1), subClamped(4, 3));
    try std.testing.expectEqual(@as(u8, 7), present(@as(?u8, 7)));
}
