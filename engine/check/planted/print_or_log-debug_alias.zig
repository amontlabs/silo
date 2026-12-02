//! Planted: a print through a name given to `std.debug`.

const std = @import("std");
const say = std.debug;

pub fn note(x: u64) void {
    say.print("x = {d}\n", .{x});
}
