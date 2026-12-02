//! Planted: the core reaching its own `std` through `@This()`, where no name of `std` is read.

const std = @import("std");

pub fn note(x: u64) void {
    @This().std.debug.print("x = {d}\n", .{x});
}
