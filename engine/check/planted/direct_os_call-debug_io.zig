const std = @import("std");
pub fn entropy(buf: []u8) void {
    const io = std.Options.debug_io;
    io.random(buf);
}
