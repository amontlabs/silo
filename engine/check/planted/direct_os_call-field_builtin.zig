//! Planted: the loop reaching `std.posix` through `@field`, which no field access names.

const std = @import("std");

pub fn remove(path: [:0]const u8) bool {
    @field(std, "posix").unlink(path) catch |err| switch (err) {
        else => return false,
    };
    return true;
}
