const std = @import("std");
pub fn say() void {
    var buf: [64]u8 = undefined;
    _ = std.debug.lockStderr(&buf);
}
