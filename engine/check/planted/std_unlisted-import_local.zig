//! Planted: the core importing `std` inside a function.

pub fn note(x: u64) void {
    const s = @import("std");
    s.debug.print("x = {d}\n", .{x});
}
