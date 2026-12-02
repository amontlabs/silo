//! Planted: a stop with no named failure, through `std.debug.panicExtra`.

const std = @import("std");

pub fn half(x: u8) u8 {
    if (x % 2 != 0) std.debug.panicExtra(null, "odd: {d}", .{x});
    return x / 2;
}
