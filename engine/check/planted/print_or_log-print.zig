//! Planted: a print in the core.

const std = @import("std");

pub fn step(x: u8) u8 {
    std.debug.print("step {d}\n", .{x});
    return x;
}
