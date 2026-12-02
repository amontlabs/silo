//! Planted: the core shifting with `std.math.shl`, which drops the bits shifted out as `<<` does.

const std = @import("std");

pub fn mask(bits: u64) u64 {
    return std.math.shl(u64, 1, bits);
}
