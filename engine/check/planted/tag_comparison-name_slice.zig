const std = @import("std");
const S = enum { running, stopped };
pub fn running(s: S) bool {
    return std.mem.eql(u8, @tagName(s)[0..3], "run");
}
