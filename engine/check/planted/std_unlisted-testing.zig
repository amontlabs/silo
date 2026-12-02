//! Planted: the core naming `std.testing` from code that ships, through a constant tests also
//! use.

const std = @import("std");
const testing = std.testing;

pub fn check(ok: bool) error{TestUnexpectedResult}!void {
    return testing.expect(ok);
}

test "check" {
    try testing.expect(true);
}
