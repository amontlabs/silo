//! Planted: the loop calling libc's `unlink` through a library it opens itself.

const std = @import("std");

pub fn remove(path: [:0]const u8) bool {
    var lib = std.DynLib.open("/usr/lib/libSystem.B.dylib") catch |err| switch (err) {
        else => return false,
    };
    defer lib.close();
    const unlink = lib.lookup(*const fn ([*:0]const u8) callconv(.c) c_int, "unlink") orelse return false;
    return unlink(path.ptr) == 0;
}
