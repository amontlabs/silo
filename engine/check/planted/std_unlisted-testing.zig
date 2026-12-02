//! Planted: the core naming `std.testing` from code that ships, through a constant tests also
//! use.

const std = @import("std");
const testing = std.testing;

pub fn scratch() std.mem.Allocator {
    return testing.allocator;
}

test "scratch" {
    _ = testing.allocator;
}
