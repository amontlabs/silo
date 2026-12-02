//! Planted: the core reaching a part of `std` that is not on its list, and reaches no disk,
//! network or clock either.

const std = @import("std");

pub fn read(gpa: std.mem.Allocator, text: []const u8) error{ OutOfMemory, SyntaxError, UnexpectedEndOfInput }!std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, gpa, text, .{});
}
