//! Planted: the core making its `std` `pub`, so that another file reaches it where this file's
//! list does not hold.

pub const std = @import("std");

pub fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
