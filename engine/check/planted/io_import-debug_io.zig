const std = @import("std");
pub fn entropy(buf: []u8) void {
    std.Options.debug_io.random(buf);
}
