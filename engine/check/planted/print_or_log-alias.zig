//! Planted: a print through a name given to `std.debug`.

const std = @import("std");
const debug = std.debug;

pub fn step(x: u8) u8 {
    debug.print("step {d}\n", .{x});
    return x;
}
