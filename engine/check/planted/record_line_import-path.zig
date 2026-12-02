//! Planted: the core importing a file of the recorder by its path.

const segment = @import("../recorder/segment.zig");

pub fn note(line: []const u8) void {
    segment.write(line);
}
