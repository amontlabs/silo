//! Planted: an input made from bytes, never validated.

const std = @import("std");
const input = @import("input.zig");

pub fn forge(bytes: []const u8) input.Input {
    return std.mem.bytesToValue(input.Input, bytes);
}
