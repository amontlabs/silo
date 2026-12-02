//! Planted: the core shifting with `std.math.shr`, which shifts left, dropping bits, when its
//! count is below 0.

const std = @import("std");

pub fn scale(x: u64, by: i8) u64 {
    return std.math.shr(u64, x, by);
}
