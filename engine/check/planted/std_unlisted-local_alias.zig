//! Planted: the core giving `std` another name inside a function.

const std = @import("std");

pub fn read(gpa: std.mem.Allocator, text: []const u8) error{ OutOfMemory, SyntaxError, UnexpectedEndOfInput }!void {
    const s = std;
    _ = try s.json.parseFromSliceLeaky(s.json.Value, gpa, text, .{});
}
