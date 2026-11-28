//! Planted: a field of a validated input written outside `input.zig`.

const input = @import("input.zig");

pub fn retarget(in: *input.Input) void {
    in.body.clock.awake_ns = 0;
}
