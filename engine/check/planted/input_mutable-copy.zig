//! Planted: a validated input copied into a variable, which can then be changed.

const input = @import("input.zig");

pub fn retarget(raw: *const input.Raw) input.ValidationError!input.Input {
    const in = try input.validate(raw);
    var copy = in;
    copy.body = .{ .clock = .{ .awake_ns = 0 } };
    return copy;
}
