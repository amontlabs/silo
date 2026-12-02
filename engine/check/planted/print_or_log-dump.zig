const std = @import("std");
pub fn say() void {
    std.debug.dumpCurrentStackTrace(.{});
}
