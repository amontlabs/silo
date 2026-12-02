const std = @import("std");
const S = enum { running, stopped };
pub fn before(s: S) bool {
    return std.mem.lessThan(u8, @tagName(s), "running");
}
