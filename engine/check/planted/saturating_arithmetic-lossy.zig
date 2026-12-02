//! Planted: a number narrowed by `std.math.lossyCast`, which saturates, outside `checked.zig`.

const std = @import("std");

pub fn narrow(x: u64) u8 {
    return std.math.lossyCast(u8, x);
}
