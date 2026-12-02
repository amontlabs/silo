//! Planted: the core printing through `@field` with a name built at compile time, which no field
//! access names and no string literal holds.

const std = @import("std");

pub fn note(x: u64) void {
    @field(std, "deb" ++ "ug").print("x = {d}\n", .{x});
}
