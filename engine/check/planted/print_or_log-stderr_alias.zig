//! Planted: a write to standard error through a name given to `std.Io.File`.

const std = @import("std");
const Output = std.Io.File;

pub fn note(io: std.Io, text: []const u8) std.Io.File.WritePositionalError!void {
    try Output.stderr().writeStreamingAll(io, text);
}
