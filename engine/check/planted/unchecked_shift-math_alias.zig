//! Planted: the core shifting with `std.math.shl` under a name given to `std.math`.

const std = @import("std");
const m = std.math;

pub fn mask(bits: u64) u64 {
    return m.shl(u64, 1, bits);
}
