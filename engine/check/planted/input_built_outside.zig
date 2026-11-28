//! Planted: an input built outside `input.zig`, skipping validation.

const input = @import("input.zig");

pub fn forge(body: input.Body) input.Input {
    return input.Input{ .seal = .validated, .body = body };
}
