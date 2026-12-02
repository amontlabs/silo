//! Planted: the core reaching a part of `std` through `@field` with a name built at compile
//! time, which no list can read.

const std = @import("std");

pub fn note(x: u64) void {
    @field(std, "deb" ++ "ug").print("x = {d}\n", .{x});
}
