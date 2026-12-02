//! Planted: a stop through `std.debug.defaultPanic`, the handler `@panic` calls.

const std = @import("std");

pub fn check(ok: bool) void {
    if (!ok) std.debug.defaultPanic("not ok", null);
}
