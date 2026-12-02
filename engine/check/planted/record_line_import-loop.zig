//! Planted: the core importing the loop's record of what it did.

const recording = @import("../loop/recording.zig");

pub fn note(line: []const u8) void {
    recording.write(line);
}
