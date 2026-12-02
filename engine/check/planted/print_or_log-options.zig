const std = @import("std");
pub fn say() void {
    std.options.logFn(.err, .default, "x", .{});
}
