//! Planted: the loop removing a file through `std.posix`, with `std` under another name.

const zstd = @import("std");

pub fn remove(path: [:0]const u8) bool {
    zstd.posix.unlink(path) catch |err| switch (err) {
        else => return false,
    };
    return true;
}
