//! Planted: a pointer through which an input can be changed.

const input = @import("input.zig");

pub fn change(in: *input.Input) void {
    in.body = .{ .clock = .{ .awake_ns = 0 } };
}
