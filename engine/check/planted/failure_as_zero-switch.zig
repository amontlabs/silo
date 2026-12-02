//! Planted: a number that does not read taken for 0, its failures named in a `switch`; the caller
//! still cannot tell it from a real 0.

const std = @import("std");

pub fn port(text: []const u8) u16 {
    return std.fmt.parseInt(u16, text, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => 0,
    };
}
