//! Planted: the core making its name for `std.testing` `pub`, which another file then names from
//! code that ships.

const std = @import("std");
pub const testing = std.testing;

test "only tests name it here" {
    try testing.expect(true);
}
