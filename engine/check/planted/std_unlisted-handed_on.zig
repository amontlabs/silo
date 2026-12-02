//! Planted: the core handing `std` to a function, which reaches its parts where no field access
//! of `std` shows them.

const std = @import("std");

fn part(comptime s: type, comptime name: []const u8) type {
    return @field(s, name);
}

pub fn sleep() void {
    _ = part(std, "Thread");
}
