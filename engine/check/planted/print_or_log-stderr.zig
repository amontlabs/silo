//! Planted: a write to standard error as a file, `std.Io.File.stderr()`.

const std = @import("std");

pub fn note(io: std.Io, text: []const u8) std.Io.File.WritePositionalError!void {
    try std.Io.File.stderr().writeStreamingAll(io, text);
}
