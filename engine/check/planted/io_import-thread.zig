//! Planted: the core starting a thread.

const std = @import("std");

pub fn spawn(f: fn () void) !std.Thread {
    return std.Thread.spawn(.{}, f, .{});
}
