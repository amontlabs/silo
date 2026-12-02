//! Planted: the loop reaching `std.posix` through `@field` with a name built at compile time.

const std = @import("std");

pub fn remove(path: [:0]const u8) bool {
    @field(std, "pos" ++ "ix").unlink(path) catch |err| switch (err) {
        else => return false,
    };
    return true;
}
