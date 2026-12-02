//! Planted: the core importing `std` inside a container.

const Parts = struct {
    const s = @import("std");
};

pub fn note(x: u64) void {
    Parts.s.debug.print("x = {d}\n", .{x});
}
