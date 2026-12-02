const std = @import("std");
pub fn count(s: []const u8) u32 {
    return std.fmt.parseInt(u32, s, 10) catch blk: {
        break :blk 0;
    };
}
