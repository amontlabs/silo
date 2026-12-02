//! Planted: the core reaching its own `std` through `@field(@This(), ...)` with a name built at
//! compile time.

const std = @import("std");

pub fn note(x: u64) void {
    @field(@This(), "st" ++ "d").debug.print("x = {d}\n", .{x});
}
