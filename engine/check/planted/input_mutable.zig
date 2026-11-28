//! Planted: an input held in a variable, and changed after validation.

const input = @import("input.zig");

pub fn retarget(raw: *const input.Raw) input.ValidationError!input.Input {
    var in = try input.validate(raw);
    in.body.request.number = 1;
    return in;
}
