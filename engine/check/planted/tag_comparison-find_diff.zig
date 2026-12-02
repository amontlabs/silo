const std = @import("std");
const S = enum { running, stopped };
pub fn running(s: S) bool {
    return std.mem.findDiff(u8, @tagName(s), "running") == null;
}
