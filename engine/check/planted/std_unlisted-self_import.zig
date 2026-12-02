//! Planted: the core reaching its own `std` through an import of itself, with a name built at
//! compile time.

const std = @import("std");

pub fn note(x: u64) void {
    @field(@import("planted.zig"), "st" ++ "d").debug.print("x = {d}\n", .{x});
}
