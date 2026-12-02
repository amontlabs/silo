//! Planted: a stop through a name given to `std.debug`.

const std = @import("std");
const stop = std.debug;

pub fn check(ok: bool) void {
    if (!ok) stop.panic("not ok", .{});
}
