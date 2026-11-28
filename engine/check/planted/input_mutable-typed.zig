//! Planted: a variable of type `Input` outside `input.zig`.

const input = @import("input.zig");

pub fn keep(given: input.Input) input.Input {
    var in: input.Input = given;
    in.body = .{ .clock = .{ .awake_ns = 0 } };
    return in;
}
