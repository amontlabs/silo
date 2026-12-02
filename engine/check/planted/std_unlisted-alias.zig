//! Planted: the core naming `std.debug` whole under another name, so that what it calls on it
//! is not `assert`.

const std = @import("std");
const say = std.debug;

pub fn note(x: u64) void {
    say.print("x = {d}\n", .{x});
}
