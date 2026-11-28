//! Planted: an input built by `std.mem.zeroes` outside `input.zig`.

const std = @import("std");
const input = @import("input.zig");

pub fn forge() input.Input {
    return std.mem.zeroes(input.Input);
}
