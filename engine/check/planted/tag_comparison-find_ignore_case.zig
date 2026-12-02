const std = @import("std");
const S = enum { running, stopped };
pub fn running(s: S) bool {
    return std.ascii.findIgnoreCase(@tagName(s), "RUN") != null;
}
